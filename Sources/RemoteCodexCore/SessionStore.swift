import Foundation
import Combine

@MainActor
public final class SessionStore: ObservableObject {
    public var executionGate: (() -> String?)?
    @Published public var draft = ""
    @Published public private(set) var profiles: [ServerProfile] = []
    @Published public private(set) var selectedID: UUID?
    @Published public private(set) var connected = false
    @Published public private(set) var busy = false
    @Published public private(set) var switching = false
    @Published public private(set) var running = false
    @Published public private(set) var stopping = false
    @Published public private(set) var historyNotice: String?
    @Published public private(set) var status = "未连接"
    @Published public var errorMessage: String?
    @Published public private(set) var diagnostics = ""
    @Published public private(set) var threads: [ThreadSummary] = []
    @Published public private(set) var nextCursor: String?
    @Published public private(set) var threadID: String?
    @Published public private(set) var model = ""
    @Published public private(set) var timeline = Timeline()
    @Published public private(set) var prompts: [ServerPrompt] = []
    @Published public private(set) var taskUncertain = false
    private var turnID: String?
    private var completedTurns: Set<String> = []
    private var hydratingHistory = false
    private var historyEvents: [(String, JSON)] = []
    private var generation = UUID()
    private var remoteStopped = false
    public var requiresRemoteStop: Bool { selectedProfile?.persistent == true && !remoteStopped && (supervisorRunID != nil || supervisor != nil) }
    private var supervisor: SupervisorTransport?
    private var supervisorRunID: String?
    private var supervisorSequence = 0
    private var reconnectTask: Task<Void, Never>?
    private var desiredOnline = false
    private var retryDelay: Double = 1
    private var rpc: RPCClient?
    private var dsh: DshACPClient?
    private var dshPrompt: Task<Void, Never>?
    private var sessionViews: [String: Timeline] = [:]
    private let storage: ProfileStorage
    private let makeTransport: (ServerProfile) throws -> any Transport
    public var selectedProfile: ServerProfile? { profiles.first { $0.id == selectedID } }
    public var locked: Bool { busy || running || switching }
    public var backend: AgentKind { selectedProfile?.backend ?? .codex }
    public var canListSessions: Bool { backend == .codex || dsh?.canList == true }
    public var canResumeSessions: Bool { backend == .codex || dsh?.canResume == true }

    public init(storage: ProfileStorage = ProfileStorage(), makeTransport: ((ServerProfile) throws -> any Transport)? = nil) {
        self.storage = storage
        self.makeTransport = makeTransport ?? { profile in
            if profile.persistent { return try SupervisorTransport(profile: profile) }
            return try ProcessTransport(arguments: profile.sshArguments())
        }
        do { profiles = try storage.load(); selectedID = profiles.first?.id }
        catch { errorMessage = "配置读取失败：\(error.localizedDescription)" }
    }

    public init(profile: ServerProfile, storage: ProfileStorage, makeTransport: ((ServerProfile) throws -> any Transport)? = nil) {
        self.storage = storage
        self.makeTransport = makeTransport ?? { profile in
            if profile.persistent { return try SupervisorTransport(profile: profile) }
            return try ProcessTransport(arguments: profile.sshArguments())
        }
        profiles = [profile]
        selectedID = profile.id
    }

    public func confirmTaskOutcome() {
        guard !running, !busy else { return }
        taskUncertain = false
        historyNotice = nil
        status = connected ? "已连接" : "未连接"
    }

    public func snapshot() -> RuntimeSnapshot {
        var sessions = sessionViews
        if let threadID { sessions[threadID] = timeline }
        var result = RuntimeSnapshot(activeSessionID: threadID, sessions: sessions, wasConnected: desiredOnline || connected || busy,
                                     taskUncertain: running || taskUncertain, draft: draft, model: model)
        result.remoteStopped = remoteStopped
        result.threads = threads
        result.configurationRevision = selectedProfile?.configurationRevision
        result.supervisorRunID = supervisor?.runID ?? supervisorRunID
        result.supervisorSequence = supervisor?.sequence ?? supervisorSequence
        return result
    }

    public func restore(_ snapshot: RuntimeSnapshot) {
        remoteStopped = snapshot.remoteStopped ?? false
        supervisorRunID = snapshot.supervisorRunID
        supervisorSequence = snapshot.supervisorSequence ?? 0
        threads = snapshot.threads ?? []
        sessionViews = snapshot.sessions
        threadID = snapshot.activeSessionID
        timeline = threadID.flatMap { sessionViews[$0] } ?? Timeline()
        draft = snapshot.draft
        model = snapshot.model
        taskUncertain = snapshot.taskUncertain
        status = taskUncertain ? "任务结果待确认" : (snapshot.wasConnected ? "待恢复" : "未连接")
        if taskUncertain { historyNotice = "上次任务的结果尚未确认，不会自动重新发送。" }
    }

    public func newBotDraft() -> ServerProfile {
        var profile = selectedProfile ?? ServerProfile()
        profile.id = UUID()
        profile.name = "新 Bot"
        profile.lastThreadID = nil
        profile.lastDshSessionID = nil
        return profile
    }

    public func saveProfile(_ profile: ServerProfile) throws {
        if profiles.contains(where: { $0.id == profile.id }) && (connected || locked) {
            throw ClientError("请先断开 Bot 再编辑运行配置。")
        }
        try profile.validate()
        var updated = profiles
        var profile = profile
        if let i = updated.firstIndex(where: { $0.id == profile.id }) {
            if updated[i].host != profile.host || updated[i].user != profile.user || updated[i].port != profile.port || updated[i].directory != profile.directory || updated[i].codexPath != profile.codexPath || updated[i].backend != profile.backend || updated[i].dshPath != profile.dshPath || updated[i].dshProfile != profile.dshProfile || updated[i].identityFile != profile.identityFile {
                profile.lastDshSessionID = nil
                profile.lastThreadID = nil
            }
            updated[i] = profile
        } else {
            profile.lastThreadID = nil
            profile.lastDshSessionID = nil
            updated.append(profile)
        }
        try storage.save(updated)
        profiles = updated
        if !connected && !locked { select(profile.id) }
    }

    public func removeProfile() {
        guard !connected, !busy, !switching, let selectedID else { return }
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
        historyNotice = nil
    }

    public func switchConnection(to id: UUID) async {
        guard !busy, !switching, profiles.contains(where: { $0.id == id }) else { return }
        if selectedID == id && connected { return }
        guard !running, prompts.isEmpty else {
            errorMessage = "当前任务尚未结束，请先停止任务再切换 Bot。"
            return
        }
        switching = true
        defer { switching = false }
        if connected {
            guard await disconnectGracefully() else { return }
        }
        select(id)
        guard selectedID == id else { return }
        await connect(allowSwitching: true)
    }

    public func connect() async { desiredOnline = true; await connect(allowSwitching: false) }

    private func connect(allowSwitching: Bool) async {
        guard !busy, !running, (!switching || allowSwitching), !connected, let profile = selectedProfile else { return }
        disconnect(preserveIntent: true)
        threadID = nil
        model = ""
        let token = generation
        busy = true
        status = "正在连接…"
        diagnostics = ""
        errorMessage = nil
        defer { if generation == token { busy = false } }
        do {
            try profile.validate()
            let transport = try makeTransport(profile)
            supervisor = transport as? SupervisorTransport
            supervisor?.restoreCursor(runID: supervisorRunID, sequence: supervisorSequence)
            let client = RPCClient(transport: transport, jsonRPC2: profile.backend == .dsh)
            if profile.backend == .dsh { dsh = DshACPClient(rpc: client) }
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
                self.disconnect(preserveIntent: true)
                self.status = "连接已断开"
                let detail = self.diagnostics.trimmingCharacters(in: .whitespacesAndNewlines)
                self.errorMessage = detail.isEmpty ? message : message + "\n" + String(detail.suffix(2000))
                self.scheduleReconnect(detail + message)
            }
            try client.start()
            if let dsh {
                let agent = try await dsh.initialize()
                try check(token)
                diagnostics += "后端：" + agent + "\n"
            } else {
                let initialized = try await client.request("initialize", .object([
                    "clientInfo": .object(["name": .string("bots_macos"), "title": .string("bots"), "version": .string("0.5.0")])
                ]))
                try check(token)
                try client.notify("initialized")
                if let agent = initialized["userAgent"].string { diagnostics += "后端：" + agent + "\n" }
            }
            connected = true
            retryDelay = 1
            status = "已连接"
            if let supervisor {
                remoteStopped = false
                applySupervisorState(supervisor.snapshot)
                try await supervisor.subscribe()
                try check(token)
                return
            }
            try await fetchThreads(client, token: token, append: false)
            if let saved = profile.recentSessionID, canResumeSessions {
                do { try await resume(saved, client: client, token: token) }
                catch {
                    try check(token)
                    errorMessage = "最近会话恢复失败，请从列表选择或新建：\(error.localizedDescription)"
                }
            }
        } catch {
            guard generation == token else { return }
            disconnect(preserveIntent: true)
            errorMessage = error.localizedDescription
            status = "连接失败"
            if profile.persistent { scheduleReconnect(error.localizedDescription) }
        }
    }

    public func disconnect(preserveIntent: Bool = false) {
        if !preserveIntent { desiredOnline = false; reconnectTask?.cancel(); reconnectTask = nil }
        if let supervisor { supervisorRunID = supervisor.runID; supervisorSequence = supervisor.sequence }
        supervisor = nil
        if let threadID { sessionViews[threadID] = timeline }
        if running { taskUncertain = true }
        generation = UUID()
        rpc?.close()
        rpc = nil
        dshPrompt?.cancel()
        dshPrompt = nil
        dsh = nil
        historyNotice = nil
        stopping = false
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
        if let dsh {
            let page = try await dsh.list(cwd: profile.directory, cursor: append ? nextCursor : nil)
            try check(token)
            let incoming = page["sessions"].array.compactMap { item -> ThreadSummary? in
                guard let id = item["sessionId"].string else { return nil }
                return ThreadSummary(id: id, title: "会话 " + id.prefix(8) + (id.count > 12 ? "…" + id.suffix(4) : ""), directory: item["cwd"].string ?? profile.directory)
            }
            let current = threads.filter { $0.id == threadID }
            let existing = append ? threads : current
            let ids = Set(existing.map(\.id))
            threads = existing + incoming.filter { !ids.contains($0.id) }
            nextCursor = page["nextCursor"].string
            return
        }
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
            if let dsh = self.dsh {
                try await self.closeCurrentDSH(dsh, token: token)
                let id = try await dsh.create(cwd: self.selectedProfile?.directory ?? "/")
                try self.check(token)
                self.installDSHSession(id, restored: false)
                self.rememberThread()
                try await self.fetchThreads(client, token: token, append: false)
                return
            }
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
        if let dsh {
            if dsh.activeSessionID == id { return }
            try await closeCurrentDSH(dsh, token: token)
            try await dsh.resume(id: id, cwd: selectedProfile?.directory ?? "/")
            try check(token)
            installDSHSession(id, restored: true)
            rememberThread()
            return
        }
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
        if let reason = executionGate?() { errorMessage = reason; return false }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        guard text.utf8.count <= 256 * 1024 else { errorMessage = "单条输入请控制在 256 KB 以内。"; return false }
        let identity = selectedProfile?.identity ?? MemberIdentity()
        let context = identity.instructions.isEmpty ? "你的组织角色：\(identity.role.title)。专业职责：\(identity.specialty)。" : identity.instructions
        let requestText = "[成员职责与项目约束]\n" + context + "\n[用户请求]\n" + text
        if let dsh { return await sendDSH(text, requestText: requestText, client: dsh) }
        var accepted = false
        await operation { client, token in
            if self.threadID == nil {
                let response = try await client.request("thread/start", self.threadParameters())
                try self.check(token)
                try self.installThread(response)
                self.rememberThread()
            }
            guard let id = self.threadID else { throw ClientError("请先新建会话。") }
            self.taskUncertain = false
            self.running = true
            self.status = "正在提交…"
            do {
                let result = try await client.request("turn/start", .object([
                    "threadId": .string(id), "input": .array([.object(["type": .string("text"), "text": .string(requestText)])])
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
        guard connected, running, !stopping else { return }
        if let dsh, let threadID, let rpc {
            do {
                try dsh.cancel(sessionID: threadID)
                for prompt in prompts {
                    try rpc.respond(id: prompt.requestID, result: .object(["outcome": .object(["outcome": .string("cancelled")])]))
                }
                prompts = []
                stopping = true
                status = "正在停止…"
            } catch { errorMessage = error.localizedDescription }
            return
        }
        guard let rpc, let threadID, let turnID, !busy else { return }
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
        profiles[index].recentSessionID = threadID
        do { try storage.updateRecentSession(profiles[index]) }
        catch { errorMessage = "最近会话保存失败：\(error.localizedDescription)" }
    }

    private func receive(_ method: String, _ params: JSON) {
        if method == "bots/state" { applySupervisorState(params); return }
        if method == "bots/permission_resolved" {
            prompts.removeAll { $0.requestID.string == params["contextId"].string }; return
        }
        if method == "bots/user", params["sessionId"].string == threadID {
            timeline.upsert(.object(["id": params["id"], "type": .string("userMessage"), "content": .array([.object(["type": .string("text"), "text": params["text"]])])]))
            return
        }
        if method == "bots/task_result", params["sessionId"].string == threadID {
            taskUncertain = false; finishDSH(); status = params["stopReason"].string == "cancelled" ? "已停止" : "本轮结束"; return
        }
        if dsh != nil { receiveDSH(method, params); return }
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
                taskUncertain = false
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
            if dsh != nil {
                guard method == "session/request_permission", params["sessionId"].string == threadID, running, !stopping else {
                    if method == "session/request_permission" {
                        try rpc.respond(id: id, result: .object(["outcome": .object(["outcome": .string("cancelled")])]))
                    } else { try rpc.reject(id: id, message: "Unsupported client request: " + method) }
                    return
                }
                if !prompts.contains(where: { $0.requestID == id }) { prompts.append(ServerPrompt(requestID: id, method: method, params: params)) }
                status = "等待确认"
                return
            }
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
            if prompt.isACP {
                let option = accept ? prompt.allowOptionID : prompt.rejectOptionID
                if accept && option == nil { return }
                result = .object(["outcome": option.map { .object(["outcome": .string("selected"), "optionId": .string($0)]) } ?? .object(["outcome": .string("cancelled")])])
            } else if prompt.isQuestion {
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

    private func closeCurrentDSH(_ client: DshACPClient, token: UUID) async throws {
        if let id = client.activeSessionID { sessionViews[id] = timeline }
        try await client.closeSession()
        try check(token)
        threadID = nil
        timeline.clear()
        historyNotice = nil
        model = ""
    }
    private func installDSHSession(_ id: String, restored: Bool) {
        threadID = id
        model = dsh?.model ?? "远端默认模型"
        timeline = sessionViews[id] ?? Timeline()
        running = false
        stopping = false
        prompts = []
        historyNotice = restored ? (taskUncertain ? "上下文已恢复；上次任务结果待确认，不会自动重发。" : "上下文已恢复。显示本地已保存记录，DSH 不回放历史消息。") : nil
        if !threads.contains(where: { $0.id == id }) {
            threads.insert(ThreadSummary(id: id, title: "会话 " + id.prefix(8) + (id.count > 12 ? "…" + id.suffix(4) : ""), directory: selectedProfile?.directory ?? ""), at: 0)
        }
        status = "已连接"
    }
    private func sendDSH(_ text: String, requestText: String, client: DshACPClient) async -> Bool {
        let token = generation
        busy = true
        errorMessage = nil
        do {
            if threadID == nil {
                let id = try await client.create(cwd: selectedProfile?.directory ?? "/")
                try check(token)
                installDSHSession(id, restored: false)
                rememberThread()
            }
            guard let id = threadID else { throw ClientError("DSH 会话尚未建立。") }
            taskUncertain = false
            running = true
            busy = false
            stopping = false
            status = "执行中"
            let localID = "local-" + UUID().uuidString
            if supervisor == nil {
                timeline.upsert(.object(["id": .string(localID), "type": .string("userMessage"), "content": .array([.object(["type": .string("text"), "text": .string(text)])])]))
            }
            if let index = threads.firstIndex(where: { $0.id == id }), threads[index].title.hasPrefix("会话 ") {
                threads[index] = ThreadSummary(id: id, title: String(text.prefix(40)), directory: selectedProfile?.directory ?? "")
            }
            dshPrompt = Task { [weak self] in
                do {
                    let reason = try await client.prompt(sessionID: id, text: requestText)
                    guard let self, self.generation == token else { return }
                    self.status = reason == "cancelled" ? "已停止" : (reason == "end_turn" ? "本轮结束" : "本轮结束 · " + reason)
                    self.finishDSH()
                } catch {
                    guard let self, self.generation == token else { return }
                    self.errorMessage = error.localizedDescription
                    self.status = "任务失败"
                    self.finishDSH()
                }
            }
            return true
        } catch {
            if generation == token { busy = false; errorMessage = error.localizedDescription }
            return false
        }
    }
    private func finishDSH() {
        if connected && supervisor == nil { taskUncertain = false }
        running = false
        stopping = false
        prompts = []
        dshPrompt = nil
    }
    private func receiveDSH(_ method: String, _ params: JSON) {
        guard method == "session/update", params["sessionId"].string == threadID else { return }
        let update = params["update"]
        switch update["sessionUpdate"].string {
        case "agent_message_chunk":
            if let text = update["content"]["text"].string {
                let id = update["messageId"].string ?? "dsh-message-" + (threadID ?? "") + "-" + String(timeline.entries.filter { $0.kind == "userMessage" }.count)
                timeline.delta(id: id, kind: "agentMessage", text: text, title: "DeepSeek Harness")
            }
        case "tool_call", "tool_call_update": timeline.applyACPTool(update)
        case "config_option_update":
            dsh?.updateConfiguration(update["configOptions"].array)
            model = dsh?.model ?? model
        case "agent_thought_chunk", "usage_update": break
        default:
            diagnostics = String((diagnostics + "\n未展示的 ACP 更新：" + (update["sessionUpdate"].string ?? "unknown")).suffix(32768))
        }
    }
    private func applySupervisorState(_ state: JSON) {
        let id = state["sessionId"].string
        if let old = threadID, old != id { sessionViews[old] = timeline }
        if threadID != id { timeline = id.flatMap { sessionViews[$0] } ?? Timeline() }
        threadID = id
        if let id {
            dsh?.attach(sessionID: id, configOptions: state["configOptions"].array)
            if !threads.contains(where: { $0.id == id }) {
                threads.insert(ThreadSummary(id: id, title: "会话 " + id.prefix(8), directory: selectedProfile?.directory ?? ""), at: 0)
            }
            rememberThread()
        }
        turnID = state["turnId"].string
        running = state["running"] == .bool(true)
        taskUncertain = state["uncertain"] == .bool(true)
        model = dsh?.model ?? state["model"].string ?? model
        status = taskUncertain ? "任务结果待确认" : (running ? (prompts.isEmpty ? "执行中" : "等待确认") : "已连接")
        if state["dead"] == .bool(true) { status = "远端进程已结束"; taskUncertain = true }
        historyNotice = taskUncertain ? "远端任务结果待确认，不会自动重发。" : nil
    }

    private func scheduleReconnect(_ diagnostic: String) {
        guard desiredOnline, reconnectTask == nil else { return }
        let lower = diagnostic.lowercased()
        if ["permission denied", "host key", "not found", "no such file", "incompatible", "another client", "其他客户端"].contains(where: lower.contains) { return }
        let delay = retryDelay + Double.random(in: 0...0.3)
        retryDelay = min(retryDelay * 2, 30)
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, self.desiredOnline else { return }
            self.reconnectTask = nil
            await self.connect(allowSwitching: false)
        }
    }

    public func stopBot() async {
        guard let supervisor, !running, !busy else { errorMessage = "请先停止任务并等待确认，再停止 Bot。"; return }
        do { try await supervisor.stopBot(); remoteStopped = true; disconnect() }
        catch { errorMessage = error.localizedDescription }
    }

    @discardableResult
    public func disconnectGracefully(force: Bool = false) async -> Bool {
        guard !busy || force else { return false }
        let token = generation
        if supervisor != nil { disconnect(); return true }
        if dsh != nil {
            if running {
                await stop()
                let deadline = Date().addingTimeInterval(10)
                while running && generation == token && Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
                guard generation == token else { return false }
                if running && !force { errorMessage = "任务取消尚未确认，请稍后重试断开。"; return false }
            }
            if let dsh, dsh.canClose {
                busy = true
                status = "正在关闭会话…"
                do { try await dsh.closeSession() }
                catch {
                    guard generation == token else { return false }
                    if !force { busy = false; status = "关闭失败"; errorMessage = error.localizedDescription; return false }
                }
                guard generation == token else { return false }
            }
        }
        disconnect()
        return true
    }

}
