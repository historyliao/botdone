import Foundation

@MainActor
public final class RPCClient {
    public var onNotification: ((String, JSON) -> Void)?
    public var onServerRequest: ((JSON, String, JSON) -> Void)?
    public var onDiagnostic: ((String) -> Void)?
    public var onDisconnect: ((String) -> Void)?
    private let transport: any Transport
    private var parser = JSONLines()
    private var sequence = 0
    private var closed = false
    private let jsonRPC2: Bool
    private struct Pending {
        let continuation: CheckedContinuation<JSON, Error>
        let timeout: Task<Void, Never>?
        let method: String
    }
    private var pending: [String: Pending] = [:]

    public init(transport: any Transport, jsonRPC2: Bool = false) { self.transport = transport; self.jsonRPC2 = jsonRPC2 }

    public func start() throws {
        transport.onData = { [weak self] data in self?.receive(data) }
        transport.onDiagnostic = { [weak self] text in self?.onDiagnostic?(text) }
        transport.onExit = { [weak self] message in self?.disconnect(message) }
        try transport.start()
    }

    public func request(_ method: String, _ params: JSON = .object([:]), timeout: Double? = 30) async throws -> JSON {
        guard !closed else { throw ClientError("连接已断开。") }
        sequence += 1
        let id = String(sequence)
        return try await withCheckedThrowingContinuation { continuation in
            let timer = timeout.map { seconds in Task { [weak self] in
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                guard let self, let item = self.pending.removeValue(forKey: id) else { return }
                item.continuation.resume(throwing: ClientError("\(method) 请求超时。执行结果可能尚未确定，请重新连接读取会话，勿重复发送任务。"))
                self.disconnect("\(method) 请求超时，连接已关闭；可重新连接恢复历史。")
            } }
            pending[id] = Pending(continuation: continuation, timeout: timer, method: method)
            do { try send(.object(["id": .string(id), "method": .string(method), "params": params])) }
            catch {
                pending.removeValue(forKey: id)?.timeout?.cancel()
                continuation.resume(throwing: error)
                disconnect(error.localizedDescription)
            }
        }
    }

    public func notify(_ method: String, _ params: JSON = .object([:])) throws {
        try send(.object(["method": .string(method), "params": params]))
    }
    public func respond(id: JSON, result: JSON) throws {
        try send(.object(["id": id, "result": result]))
    }
    public func reject(id: JSON, message: String) throws {
        try send(.object(["id": id, "error": .object(["code": .number(-32601), "message": .string(message)])]))
    }
    private func send(_ message: JSON) throws {
        guard !closed else { throw ClientError("连接已断开。") }
        var message = message
        if jsonRPC2, case .object(var fields) = message {
            fields["jsonrpc"] = .string("2.0")
            message = .object(fields)
        }
        var data = try JSONEncoder().encode(message)
        data.append(10)
        try transport.write(data)
    }
    private func receive(_ data: Data) {
        guard !closed else { return }
        do {
            for message in try parser.append(data) {
                let id = message["id"]
                if let method = message["method"].string {
                    if id.isNull { onNotification?(method, message["params"]) }
                    else if let onServerRequest { onServerRequest(id, method, message["params"]) }
                    else { try reject(id: id, message: "Unsupported client request: \(method)") }
                } else if let key = id.string, let item = pending.removeValue(forKey: key) {
                    item.timeout?.cancel()
                    if !message["error"].isNull {
                        item.continuation.resume(throwing: ClientError("\(item.method)：\(message["error"]["message"].string ?? message["error"].pretty)"))
                    } else { item.continuation.resume(returning: message["result"]) }
                }
            }
        } catch { disconnect(error.localizedDescription) }
    }
    public func close() { disconnect("连接已关闭。", notify: false) }
    private func disconnect(_ message: String, notify: Bool = true) {
        guard !closed else { return }
        closed = true
        transport.close()
        let items = pending.values
        pending.removeAll()
        for item in items {
            item.timeout?.cancel()
            item.continuation.resume(throwing: ClientError(message))
        }
        if notify { onDisconnect?(message) }
    }
}
