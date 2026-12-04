import Foundation

@MainActor
public final class DaemonTransport: Transport {
    public var onStage: ((String) -> Void)?
    public var onData: ((Data) -> Void)?
    public var onDiagnostic: ((String) -> Void)?
    public var onExit: ((String) -> Void)?
    public private(set) var snapshot: JSON = .null
    public private(set) var runID: String?
    public private(set) var sequence = 0
    private let profile: ServerProfile
    private let channel: any Transport
    private let rpc: RPCClient
    private var attachment: Task<JSON, Error>?
    private var parser = JSONLines()
    private var lease: String?
    private var closed = false
    private var previousTaskUncertain = false
    private var requestedRun: String?
    private var requestedSequence = 0
    private var attachmentSequence = 0

    public init(profile: ServerProfile, transport: (any Transport)? = nil) throws {
        self.profile = profile
        let channel = transport ?? DaemonWebSocketTransport(profile: profile)
        self.channel = channel
        self.rpc = RPCClient(transport: channel, jsonRPC2: true)
    }

    public func restoreCursor(runID: String?, sequence: Int, taskUncertain: Bool = false) {
        previousTaskUncertain = taskUncertain
        requestedRun = runID
        requestedSequence = sequence
    }

    public func start() throws {
        if let connection = channel as? DaemonWebSocketTransport { connection.onStage = { [weak self] stage in self?.onStage?(stage) } }
        rpc.onDiagnostic = { [weak self] in self?.onDiagnostic?($0) }
        rpc.onDisconnect = { [weak self] message in
            self?.onExit?("botdoned 连接已断开：" + message + "\n安装或启动失败时请检查 SSH 管理诊断。")
        }
        rpc.onNotification = { [weak self] method, params in self?.receive(method, params) }
        try rpc.start()
        attachment = Task {
            let result = try await rpc.request("bots/attach", .object([
                "version": .number(1), "botId": .string(profile.id.uuidString),
                "resumeSessionId": profile.recentSessionID.map(JSON.string) ?? .null,
                "taskUncertain": .bool(previousTaskUncertain),
                "spec": .object(["backend": .string(profile.backend.rawValue), "executable": .string(profile.executablePath),
                                 "cwd": .string(profile.directory), "profile": .string(profile.dshProfile)])
            ]), timeout: 180)
            guard let lease = result["lease"].string else { throw ClientError("此 Bot 已由其他客户端控制，请先断开另一客户端。") }
            self.lease = lease
            snapshot = result["snapshot"]
            runID = snapshot["runId"].string
            if case .number(let value) = snapshot["seq"] { attachmentSequence = Int(value) }
            if requestedRun == runID { sequence = requestedSequence }
            return result["initialization"]
        }
    }

    public func subscribe() async throws {
        _ = try await rpc.request("bots/subscribe", .object([
            "runId": runID.map(JSON.string) ?? .null, "after": .number(Double(sequence))
        ]))
    }

    public func stopBot() async throws {
        _ = try await rpc.request("bots/stop", .object(["lease": lease.map(JSON.string) ?? .null]))
    }

    public func write(_ data: Data) throws {
        guard !closed else { throw ClientError("botdoned 连接已关闭。") }
        for message in try parser.append(data) {
            let id = message["id"]
            Task { [weak self] in
                guard let self else { return }
                do {
                    let initialization = try await attachment?.value
                    guard !closed else { return }
                    if message["method"].string == "initialize" {
                        emit(.object(["id": id, "result": initialization ?? .object([:])]))
                    } else if message["method"].string != "initialized" {
                        let response = try await rpc.request("bots/backend", .object([
                            "lease": lease.map(JSON.string) ?? .null,
                            "requestId": .string(UUID().uuidString), "message": message
                        ]), timeout: message["method"].string == "session/prompt" ? nil : 30)
                        if !id.isNull, message["method"].string != nil {
                            if !response["error"].isNull { emit(.object(["id": id, "error": response["error"]])) }
                            else { emit(.object(["id": id, "result": response["result"]])) }
                        } else if !response["error"].isNull {
                            onExit?("审批或通知未被远端接受：" + response["error"].pretty)
                        }
                    }
                } catch {
                    if !id.isNull, message["method"].string != nil {
                        emit(.object(["id": id, "error": .object(["code": .number(-32000), "message": .string(error.localizedDescription)])]))
                    } else { onExit?(error.localizedDescription) }
                }
            }
        }
    }

    private func receive(_ method: String, _ params: JSON) {
        if method == "bots/event" {
            guard params["runId"].string == runID, case .number(let number) = params["seq"] else { return }
            let next = Int(number)
            guard next > sequence else { return }
            guard next == sequence + 1 else { onExit?("远端事件序号不连续，请重连恢复。"); return }
            let message = params["message"]
            if message["id"].isNull || next > attachmentSequence { emit(message) }
            sequence = next
        } else if method == "bots/permission" {
            emit(params["message"])
        } else if method == "bots/snapshot" {
            snapshot = params
            emit(.object(["method": .string("bots/state"), "params": params]))
        }
    }

    private func emit(_ message: JSON) {
        guard !closed, var data = try? JSONEncoder().encode(message) else { return }
        data.append(10)
        onData?(data)
    }

    public func close() {
        closed = true
        attachment?.cancel()
        rpc.close()
    }
}
