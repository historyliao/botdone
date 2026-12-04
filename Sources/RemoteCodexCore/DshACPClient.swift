import Foundation

@MainActor
public final class DshACPClient {
    private let rpc: RPCClient
    public private(set) var capabilities: JSON = .null
    public private(set) var activeSessionID: String?
    public private(set) var configOptions: [JSON] = []
    public var canList: Bool { supports("list") }
    public var canResume: Bool { supports("resume") }
    public var canClose: Bool { supports("close") }
    private func supports(_ name: String) -> Bool {
        if case .object = capabilities["sessionCapabilities"][name] { return true }
        return false
    }
    public var model: String {
        guard let option = configOptions.first(where: { $0["id"].string == "model" }), let value = option["currentValue"].string else { return "远端 profile 默认模型" }
        func name(in options: [JSON]) -> String? {
            for item in options {
                if item["value"].string == value { return item["name"].string ?? value }
                if let found = name(in: item["options"].array) { return found }
            }
            return nil
        }
        return name(in: option["options"].array) ?? value
    }
    public init(rpc: RPCClient) { self.rpc = rpc }

    public func initialize() async throws -> String {
        let result = try await rpc.request("initialize", .object([
            "protocolVersion": .number(1),
            "clientCapabilities": .object(["fs": .object(["readTextFile": .bool(false), "writeTextFile": .bool(false)]), "terminal": .bool(false)]),
            "clientInfo": .object(["name": .string("bots"), "version": .string("0.6.0")])
        ]), timeout: 180)
        guard result["protocolVersion"] == .number(1) else { throw ClientError("DSH 返回了不支持的 ACP 版本。") }
        capabilities = result["agentCapabilities"]
        return result["agentInfo"]["name"].string ?? "DeepSeek Harness"
    }
    public func attach(sessionID: String, configOptions: [JSON]) {
        activeSessionID = sessionID
        self.configOptions = configOptions
    }
    public func list(cwd: String, cursor: String?) async throws -> JSON {
        guard canList else { return .object(["sessions": .array([])]) }
        var params: [String: JSON] = ["cwd": .string(cwd)]
        if let cursor { params["cursor"] = .string(cursor) }
        return try await rpc.request("session/list", .object(params))
    }
    public func create(cwd: String) async throws -> String {
        let result = try await rpc.request("session/new", .object(["cwd": .string(cwd), "mcpServers": .array([])]))
        guard let id = result["sessionId"].string else { throw ClientError("DSH 未返回 sessionId。") }
        activeSessionID = id
        configOptions = result["configOptions"].array
        return id
    }
    public func resume(id: String, cwd: String) async throws {
        guard canResume else { throw ClientError("该 DSH 不支持恢复会话。") }
        let result = try await rpc.request("session/resume", .object(["sessionId": .string(id), "cwd": .string(cwd), "mcpServers": .array([])]))
        activeSessionID = id
        configOptions = result["configOptions"].array
    }
    public func prompt(sessionID: String, text: String) async throws -> String {
        let result = try await rpc.request("session/prompt", .object([
            "sessionId": .string(sessionID), "prompt": .array([.object(["type": .string("text"), "text": .string(text)])])
        ]), timeout: nil)
        guard let reason = result["stopReason"].string else { throw ClientError("DSH 未返回 stopReason，任务结果未确认。") }
        return reason
    }
    public func cancel(sessionID: String) throws {
        try rpc.notify("session/cancel", .object(["sessionId": .string(sessionID)]))
    }
    public func closeSession() async throws {
        guard let id = activeSessionID else { return }
        guard canClose else { throw ClientError("该 DSH 不支持关闭会话，请断开连接后重新选择。") }
        _ = try await rpc.request("session/close", .object(["sessionId": .string(id)]))
        activeSessionID = nil
    }
    public func updateConfiguration(_ options: [JSON]) { configOptions = options }
}
