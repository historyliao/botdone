import Foundation
import Darwin

@MainActor
public protocol Transport: AnyObject {
    var onData: ((Data) -> Void)? { get set }
    var onDiagnostic: ((String) -> Void)? { get set }
    var onExit: ((String) -> Void)? { get set }
    func start() throws
    func write(_ data: Data) throws
    func close()
}

@MainActor
public final class ProcessTransport: Transport {
    public var onData: ((Data) -> Void)?
    public var onDiagnostic: ((String) -> Void)?
    public var onExit: ((String) -> Void)?
    private let executable: String
    private let arguments: [String]
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let diagnostic = Pipe()
    private let writer = DispatchQueue(label: "remote-codex.stdin")
    private var closed = false
    private var started = false

    public init(executable: String = "/usr/bin/ssh", arguments: [String]) {
        self.executable = executable
        self.arguments = arguments
    }

    public func start() throws {
        guard !started else { throw ClientError("连接已经启动。") }
        started = true
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw ClientError("无法配置 SSH 输入管道。")
        }
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostic
        let readers = DispatchGroup()
        readers.enter()
        readers.enter()
        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            readers.notify(queue: .main) { @Sendable [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.closed else { return }
                    self.closed = true
                    self.onExit?("远端连接已结束（退出码 \(status)）。")
                }
            }
        }
        do { try process.run() }
        catch {
            readers.leave()
            readers.leave()
            closed = true
            throw error
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? diagnostic.fileHandleForWriting.close()
        read(output.fileHandleForReading, group: readers, isDiagnostic: false)
        read(diagnostic.fileHandleForReading, group: readers, isDiagnostic: true)
    }

    private func read(_ handle: FileHandle, group: DispatchGroup, isDiagnostic: Bool) {
        DispatchQueue(label: isDiagnostic ? "remote-codex.stderr" : "remote-codex.stdout").async { [weak self] in
            defer { try? handle.close(); group.leave() }
            var bytes = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = bytes.withUnsafeMutableBytes { buffer in
                    Darwin.read(handle.fileDescriptor, buffer.baseAddress, buffer.count)
                }
                if count == -1 && errno == EINTR { continue }
                guard count > 0 else { break }
                let data = Data(bytes.prefix(count))
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.closed else { return }
                    if isDiagnostic { self.onDiagnostic?(String(decoding: data, as: UTF8.self)) }
                    else { self.onData?(data) }
                }
            }
        }
    }

    public func write(_ data: Data) throws {
        guard started, !closed, process.isRunning else { throw ClientError("SSH 连接已关闭。") }
        let handle = input.fileHandleForWriting
        writer.async { [weak self] in
            do { try handle.write(contentsOf: data) }
            catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.closed else { return }
                    self.onExit?("SSH 写入失败：\(message)")
                    self.close()
                }
            }
        }
    }

    public func close() {
        guard !closed else { return }
        closed = true
        let handle = input.fileHandleForWriting
        writer.async { try? handle.close() }
        if process.isRunning {
            process.terminate()
            let process = process
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }
}
