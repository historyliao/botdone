import Foundation
import Security
import Darwin

private final class PinnedSessionDelegate: NSObject, URLSessionDelegate, Sendable {
    let certificate: Data
    init(_ certificate: Data) { self.certificate = certificate }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first, SecCertificateCopyData(leaf) as Data == certificate else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
        SecTrustSetAnchorCertificates(trust, [leaf] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        guard SecTrustEvaluateWithError(trust, nil) else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

@MainActor
public final class DaemonWebSocketTransport: Transport {
    public var onStage: ((String) -> Void)?
    public var onData: ((Data) -> Void)?
    public var onDiagnostic: ((String) -> Void)?
    public var onExit: ((String) -> Void)?
    private let profile: ServerProfile?
    private let prepared: BotdonedEndpoint?
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var tunnel: Process?
    private var startup: Task<Void, Never>?
    private var closed = false
    private var queued: [Data] = []
    private var writer: Task<Void, Never>?

    public init(profile: ServerProfile) { self.profile = profile; self.prepared = nil }
    public init(endpoint: BotdonedEndpoint) { self.prepared = endpoint; self.profile = nil }

    public func start() throws {
        startup = Task {
            do {
                let endpoint: BotdonedEndpoint
                if let prepared { endpoint = prepared }
                else if let profile {
                    onDiagnostic?("正在通过 SSH 检查、安装和启动 botdoned…\n")
                    let result = try await BotdonedDeployment.shared.prepare(profile) { [weak self] stage in self?.onStage?(stage) }
                    onDiagnostic?(result.diagnostic)
                    endpoint = try JSONDecoder().decode(BotdonedEndpoint.self, from: result.output)
                } else { throw ClientError("缺少远端连接信息。") }
                guard !closed else { return }
                guard endpoint.protocol == 1, let original = URL(string: endpoint.url), original.scheme == "wss",
                      let cert = Data(base64Encoded: endpoint.certificate), !endpoint.token.isEmpty else { throw ClientError("botdoned 返回了无效的协议或加密连接信息。") }
                var address = original
                if let profile {
                    if !profile.daemonURL.isEmpty {
                        guard let direct = URL(string: profile.daemonURL), direct.scheme == "wss", direct.host != nil else { throw ClientError("直连地址必须是有效的 wss:// 地址。") }
                        address = direct
                    } else {
                        guard let port = original.port else { throw ClientError("botdoned 未返回服务端口。") }
                        onStage?("建立 SSH 数据隧道")
                        let localPort = try reservePort()
                        let host = original.host ?? "127.0.0.1"
                        let target = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
                        let process = Process()
                        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                        process.arguments = profile.sshOptions() + ["-N", "-o", "ExitOnForwardFailure=yes", "-L", "127.0.0.1:\(localPort):\(target):\(port)", "--", profile.host]
                        process.standardOutput = FileHandle.nullDevice
                        let stderr = Pipe(); process.standardError = stderr
                        process.terminationHandler = { [weak self] process in
                            let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                            Task { @MainActor [weak self] in self?.fail(ClientError("SSH 隧道结束（\(process.terminationStatus)）：" + message)) }
                        }
                        try process.run(); tunnel = process
                        try await waitForPort(localPort, process: process)
                        address = URL(string: "wss://127.0.0.1:\(localPort)/ws")!
                    }
                }
                guard !closed else { return }
                onStage?("验证服务身份并建立 WSS 连接")
                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 30
                let session = URLSession(configuration: configuration, delegate: PinnedSessionDelegate(cert), delegateQueue: nil)
                self.session = session
                var request = URLRequest(url: address)
                request.setValue("Bearer " + endpoint.token, forHTTPHeaderField: "Authorization")
                let socket = session.webSocketTask(with: request)
                socket.maximumMessageSize = JSONLines.maximumLineBytes
                self.socket = socket; socket.resume()
                onDiagnostic?("botdoned \(endpoint.version) · WSS 加密连接\n")
                drain()
                while !closed {
                    let message = try await socket.receive()
                    var bytes: Data
                    switch message { case .data(let data): bytes = data; case .string(let value): bytes = Data(value.utf8); @unknown default: continue }
                    if bytes.last != 10 { bytes.append(10) }
                    onData?(bytes)
                }
            } catch { fail(error) }
        }
    }

    public func write(_ data: Data) throws {
        guard !closed else { throw ClientError("botdoned 数据通道已关闭。") }
        guard queued.count < 128 else { throw ClientError("botdoned 发送队列已满。") }
        queued.append(data); drain()
    }
    private func drain() {
        guard writer == nil, let socket, !queued.isEmpty else { return }
        writer = Task {
            defer { writer = nil }
            do {
                while !queued.isEmpty && !closed {
                    let data = queued.removeFirst()
                    guard let value = String(data: data, encoding: .utf8) else { throw ClientError("无效的协议编码。") }
                    try await socket.send(.string(value))
                }
            } catch { fail(error) }
        }
    }
    private func fail(_ error: Error) {
        guard !closed else { return }
        close(); onExit?(error.localizedDescription)
    }
    public func close() {
        guard !closed else { return }
        closed = true; queued = []
        startup?.cancel(); writer?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        if let tunnel, tunnel.isRunning { tunnel.terminate() }
    }
    private func reservePort() throws -> UInt16 {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw ClientError("无法分配隧道端口。") }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard result == 0 else { throw ClientError("无法绑定隧道端口。") }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &size) } }
        guard status == 0 else { throw ClientError("无法读取隧道端口。") }
        return UInt16(bigEndian: address.sin_port)
    }
    private func waitForPort(_ port: UInt16, process: Process) async throws {
        for _ in 0..<100 {
            guard !closed && process.isRunning else { throw ClientError("SSH 端口转发未启动。") }
            let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            if descriptor >= 0 {
                var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
                let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
                Darwin.close(descriptor)
                if result == 0 { return }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ClientError("SSH 隧道启动超时。")
    }
}
