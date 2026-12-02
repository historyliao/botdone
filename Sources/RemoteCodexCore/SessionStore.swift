import Foundation
import Combine

@MainActor
public final class SessionStore: ObservableObject {
    @Published public private(set) var profiles: [ServerProfile] = []
    @Published public private(set) var selectedID: UUID?
    @Published public private(set) var connected = false
    @Published public private(set) var busy = false
    @Published public private(set) var running = false
    @Published public private(set) var status = "未连接"
    @Published public var errorMessage: String?
    @Published public private(set) var diagnostics = ""
    @Published public private(set) var threads: [ThreadSummary] = []
    @Published public private(set) var nextCursor: String?
    @Published public private(set) var threadID: String?
    @Published public private(set) var model = ""
    @Published public private(set) var timeline = Timeline()
    @Published public private(set) var prompts: [ServerPrompt] = []
    private var turnID: String?
    private var completedTurns: Set<String> = []
    private var hydratingHistory = false
    private var historyEvents: [(String, JSON)] = []
    private var generation = UUID()
    private var rpc: RPCClient?
    private let storage: ProfileStorage
    private let makeTransport: (ServerProfile) throws -> any Transport
    public var selectedProfile: ServerProfile? { profiles.first { $0.id == selectedID } }
    public var locked: Bool { busy || running }

    public init(storage: ProfileStorage = ProfileStorage(), makeTransport: ((ServerProfile) throws -> any Transport)? = nil) {
        self.storage = storage
        self.makeTransport = makeTransport ?? { try ProcessTransport(arguments: $0.sshArguments()) }
        do { profiles = try storage.load(); selectedID = profiles.first?.id }
        catch { errorMessage = "配置读取失败：\(error.localizedDescription)" }
    }

    public func saveProfile(_ profile: ServerProfile) throws {
        guard !connected, !busy else { throw ClientError("请先断开连接再编辑服务器。") }
        try profile.validate()
        var updated = profiles
        var profile = profile
        if let i = updated.firstIndex(where: { $0.id == profile.id }) {
            if updated[i].host != profile.host || updated[i].user != profile.user || updated[i].port != profile.port || updated[i].directory != profile.directory || updated[i].codexPath != profile.codexPath {
                profile.lastThreadID = nil
            }
            updated[i] = profile
        } else { updated.append(profile) }
        try storage.save(updated)
        profiles = updated
        select(profile.id)
    }

    public func removeProfile() {
        guard !connected, !busy, let selectedID else { return }
        do {
            let updated = profiles.filter { $0.id != selectedID }
            try storage.save(updated)
            profiles = updated
            select(updated.first?.id)
        } catch { errorMessage = error.localizedDescription }
    }

    public func select(_ id: UUID?) {
        guard !connected, !busy else { return }
        selectedID = id
        threadID = nil
        threads = []
        nextCursor = nil
        model = ""
        timeline.clear()
    }

    public func connect() async {
        guard !locked, !connected, let profile = selectedProfile else { return }
        disconnect()
        threadID = nil
        model = ""
        timeline.clear()
        let token = generation
        busy = true
        status = "正在连接…"
        diagnostics = ""
        errorMessage = nil
        defer { if generation == token { busy = false } }
        do {
            try profile.validate()
            let client = RPCClient(transport: try makeTransport(profile))
            rpc = client
            client.onNotification = { [weak self] method, params in
                guard self?.generation == token else { return }
                self?.receive(method, params)
            }
            client.onServerRequest = { [weak self] id, method, params in
                guard self?.generation == token else { return }
                self?.serverRequest(id: id, method: method, params: params)
            }
            client.onDiagnostic = { [weak self] text in
                guard let self, self.generation == token else { return }
                self.diagnostics = String((self.diagnostics + text).suffix(32768))
            }
            client.onDisconnect = { [weak self] message in
                guard let self, self.generation == token else { return }
                self.disconnect()
                self.status = "连接已断开"
                let detail = self.diagnostics.trimmingCharacters(in: .whitespacesAndNewlines)
                self.errorMessage = detail.isEmpty ? message : message + "\n" + String(detail.suffix(2000))
            }
            try client.start()
            let initialized = try await client.request("initialize", .object([
                "clientInfo": .object(["name": .string("remote_codex_macos"), "title": .string("Remote Codex"), "version": .string("0.1.0")])
            ]))
            try check(token)
            try client.notify("initialized")
            if let agent = initialized["userAgent"].string { diagnostics += "后端：" + agent + "\n" }
            connected = true
            status = "已连接"
            try await fetchThreads(client, token: token, append: false)
            if let saved = profile.lastThreadID {
                do { try await resume(saved, client: client, token: token) }
                catch {
                    try check(token)
                    errorMessage = "最近会话恢复失败，请从列表选择或新建：\(error.localizedDescription)"
                }
            }
        } catch {
            guard generation == token else { return }
            disconnect()
            errorMessage = error.localizedDescription
            status = "连接失败"
        }
    }

    public func disconnect() {
        generation = UUID()
        rpc?.close()
        rpc = nil
        connected = false
        busy = false
        running = false
        turnID = nil
        prompts = []
        hydratingHistory = false
        historyEvents = []
        status = "未连接"
    }

    public func refreshThreads(more: Bool = false) async {
        await operation { client, token in try await self.fetchThreads(client, token: token, append: more) }
    }
    private func fetchThreads(_ client: RPCClient, token: UUID, append: Bool) async throws {
        guard let profile = selectedProfile else { return }
        if append && nextCursor == nil { return }
        var params: [String: JSON] = ["limit": .number(50), "cwd": .string(profile.directory), "modelProviders": .array([]), "sortKey": .string("updated_at")]
        if append, let nextCursor { params["cursor"] = .string(nextCursor) }
        let response = try await client.request("thread/list", .object(params))
        try check(token)
        let incoming = response["data"].array.compactMap(ThreadSummary.init)
        if append {
            let ids = Set(threads.map(\.id))
            threads += incoming.filter { !ids.contains($0.id) }
        } else { threads = incoming }
        nextCursor = response["nextCursor"].string
    }

    public func newThread() async {
        await operation { client, token in
            let result = try await client.request("thread/start", self.threadParameters())
            try self.check(token)
            try self.installThread(result)
            self.rememberThread()
            try await self.fetchThreads(client, token: token, append: false)
        }
    }

    public func openThread(_ id: String) async {
        await operation { client, token in try await self.resume(id, client: client, token: token) }
    }
    private func resume(_ id: String, client: RPCClient, token: UUID) async throws {
        var parameters = threadParameters()
        if case .object(var fields) = parameters {
            fields["threadId"] = .string(id)
            parameters = .object(fields)
        }
        let result = try await client.request("thread/resume", parameters)
        try check(token)
        let paginated = result["thread"]["historyMode"].string == "paginated" || !result["turnsBackwardsCursor"].isNull
        try installThread(result, includeTurns: !paginated)
        if paginated {
            hydratingHistory = true
            defer {
                if generation == token {
                    hydratingHistory = false
                    let events = historyEvents
                    historyEvents = []
                    for (method, params) in events { receive(method, params) }
                }
            }
            var cursor: String?
            var seen: Set<String> = []
            var turns: [JSON] = []
            repeat {
                var params: [String: JSON] = ["threadId": .string(id), "itemsView": .string("full"), "sortDirection": .string("asc"), "limit": .number(50)]
                if let cursor { params["cursor"] = .string(cursor) }
                let page = try await client.request("thread/turns/list", .object(params))
                try check(token)
                turns += page["data"].array
                cursor = page["nextCursor"].string
                if let cursor, !seen.insert(cursor).inserted { throw ClientError("远端返回重复的历史游标。") }
            } while cursor != nil
            let active = result["thread"]["status"]["type"].string == "active"
            for turn in turns { hydrateTurn(turn, canBeActive: active) }
            for turn in result["thread"]["turns"].array { hydrateTurn(turn, canBeActive: active, onlyMissingItems: true) }
            status = running ? "执行中" : "已连接"
        }
        rememberThread()
    }

    private func threadParameters() -> JSON {
        .object(["cwd": .string(selectedProfile?.directory ?? "/"), "approvalPolicy": .string("on-request"), "sandbox": .string("workspace-write")])
    }

    private func installThread(_ result: JSON, includeTurns: Bool = true) throws {
        let thread = result["thread"]
        guard let id = thread["id"].string else { throw ClientError("远端没有返回会话 ID。") }
        threadID = id
        model = result["model"].string ?? thread["model"].string ?? "远端默认模型"
        timeline.clear()
        completedTurns = []
        turnID = nil
        running = false
        prompts = []
        if includeTurns {
            let active = thread["status"]["type"].string == "active"
            for turn in thread["turns"].array { hydrateTurn(turn, canBeActive: active) }
        }
        status = running ? "执行中" : "已连接"
    }

    private func hydrateTurn(_ turn: JSON, canBeActive: Bool, onlyMissingItems: Bool = false) {
        for item in turn["items"].array {
            if !onlyMissingItems || !timeline.entries.contains(where: { $0.id == item["id"].string }) { timeline.upsert(item) }
        }
        guard let id = turn["id"].string else { return }
        if turn["status"].string == "inProgress" {
            if canBeActive, !completedTurns.contains(id) { turnID = id; running = true }
        } else { completedTurns.insert(id) }
    }

    @discardableResult
    public func send(_ text: String) async -> Bool {
        guard connected, !locked else { return false }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        guard text.utf8.count <= 256 * 1024 else { errorMessage = "单条输入请控制在 256 KB 以内。"; return false }
        var accepted = false
        await operation { client, token in
            if self.threadID == nil {
                let response = try await client.request("thread/start", self.threadParameters())
                try self.check(token)
                try self.installThread(response)
                self.rememberThread()
            }
            guard let id = self.threadID else { throw ClientError("请先新建会话。") }
            self.running = true
            self.status = "正在提交…"
            do {
                let result = try await client.request("turn/start", .object([
                    "threadId": .string(id), "input": .array([.object(["type": .string("text"), "text": .string(text)])])
                ]))
                try self.check(token)
                guard let turn = result["turn"]["id"].string else { throw ClientError("远端没有返回任务 ID，请重连确认状态。") }
                accepted = true
                if !self.completedTurns.contains(turn) {
                    self.turnID = turn
                    self.running = true
                    self.status = self.prompts.isEmpty ? "执行中" : "等待确认"
                }
            } catch {
                if self.generation == token {
                    self.running = false
                    self.status = "提交失败"
                }
                throw error
            }
        }
        return accepted
    }

    public func stop() async {
        guard connected, running, let rpc, let threadID, let turnID, !busy else { return }
        let token = generation
        busy = true
        status = "正在停止…"
        defer { if token == generation { busy = false } }
        do { _ = try await rpc.request("turn/interrupt", .object(["threadId": .string(threadID), "turnId": .string(turnID)])) }
        catch { if generation == token { errorMessage = error.localizedDescription; status = "停止失败" } }
    }

    private func operation(_ action: (RPCClient, UUID) async throws -> Void) async {
        guard connected, !locked, let rpc else { return }
        let token = generation
        busy = true
        errorMessage = nil
        defer { if generation == token { busy = false } }
        do { try await action(rpc, token) }
        catch { if generation == token { errorMessage = error.localizedDescription } }
    }

    private func check(_ token: UUID) throws {
        guard generation == token else { throw CancellationError() }
    }
    private func rememberThread() {
        guard let index = profiles.firstIndex(where: { $0.id == selectedID }) else { return }
        profiles[index].lastThreadID = threadID
        do { try storage.save(profiles) }
        catch { errorMessage = "最近会话保存失败：\(error.localizedDescription)" }
    }

    private func receive(_ method: String, _ params: JSON) {
        if hydratingHistory {
            historyEvents.append((method, params))
            return
        }
        if method == "serverRequest/resolved" {
            prompts.removeAll { $0.requestID == params["requestId"] }
            if running { status = prompts.isEmpty ? "执行中" : "等待确认" }
            return
        }
        if method == "warning" || method == "configWarning" {
            diagnostics = String((diagnostics + "\n" + (params["message"].string ?? params["summary"].string ?? params.pretty)).suffix(32768))
            return
        }
        guard params["threadId"].string == threadID, threadID != nil else { return }
        switch method {
        case "turn/started":
            if let id = params["turn"]["id"].string, !completedTurns.contains(id) {
                turnID = id; running = true; status = "执行中"
            }
        case "turn/completed":
            let turn = params["turn"]
            guard let id = turn["id"].string else { return }
            completedTurns.insert(id)
            for item in turn["items"].array { timeline.upsert(item) }
            if turnID == id || turnID == nil {
                running = false
                turnID = nil
                prompts.removeAll { $0.params["turnId"].string == id }
                switch turn["status"].string {
                case "failed": status = "任务失败"; errorMessage = turn["error"]["message"].string ?? "远端任务失败。"
                case "interrupted": status = "已停止"
                default: status = "已完成"
                }
            }
        case "item/started", "item/completed": timeline.upsert(params["item"])
        case "item/agentMessage/delta", "item/commandExecution/outputDelta":
            guard let id = params["itemId"].string, let text = params["delta"].string else { return }
            timeline.delta(id: id, kind: method == "item/agentMessage/delta" ? "agentMessage" : "commandExecution", text: text)
        case "turn/diff/updated":
            if let id = params["turnId"].string, let diff = params["diff"].string { timeline.diff(turnID: id, text: diff) }
        case "error":
            if params["willRetry"] != .bool(true) { errorMessage = params["error"]["message"].string ?? params.pretty }
        default: break
        }
    }

    private func serverRequest(id: JSON, method: String, params: JSON) {
        guard let rpc else { return }
        do {
            guard params["threadId"].string == threadID, threadID != nil else {
                try rpc.reject(id: id, message: "Request is not for the active thread")
                return
            }
            switch method {
            case "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/tool/requestUserInput":
                guard !prompts.contains(where: { $0.requestID == id }) else { return }
                prompts.append(ServerPrompt(requestID: id, method: method, params: params))
                status = "等待确认"
            case "item/permissions/requestApproval":
                try rpc.respond(id: id, result: .object(["permissions": .object([:]), "scope": .string("turn")]))
                diagnostics += "\n已拒绝当前版本不支持的额外权限申请。"
            case "mcpServer/elicitation/request":
                try rpc.respond(id: id, result: .object(["action": .string("decline"), "content": .null]))
                diagnostics += "\n当前版本不支持 MCP 表单，已回传拒绝。"
            default:
                try rpc.reject(id: id, message: "Unsupported client request: \(method)")
                diagnostics += "\n未支持的后端请求：\(method)"
            }
        } catch { errorMessage = error.localizedDescription }
    }

    public func answer(_ prompt: ServerPrompt, accept: Bool, answers: [String: String] = [:]) {
        guard let rpc, prompts.contains(where: { $0.id == prompt.id }) else { return }
        do {
            let result: JSON
            if prompt.isQuestion {
                var fields: [String: JSON] = [:]
                for question in prompt.params["questions"].array {
                    guard let id = question["id"].string else { continue }
                    fields[id] = .object(["answers": .array(accept ? [.string(answers[id] ?? "")] : [])])
                }
                result = .object(["answers": .object(fields)])
            } else {
                guard !accept || prompt.canAccept else { return }
                result = .object(["decision": .string(accept ? "accept" : prompt.declineDecision)])
            }
            try rpc.respond(id: prompt.requestID, result: result)
            prompts.removeAll { $0.id == prompt.id }
            status = prompts.isEmpty ? "执行中" : "等待确认"
        } catch { errorMessage = error.localizedDescription }
    }
}
