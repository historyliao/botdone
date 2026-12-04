import Foundation
import RemoteCodexCore
import CSQLite

@MainActor
final class FakeTransport: Transport {
    var onData: ((Data) -> Void)?
    var onDiagnostic: ((String) -> Void)?
    var onExit: ((String) -> Void)?
    var sent: [JSON] = []
    var closed = false
    var handler: ((JSON) -> Void)?
    func start() throws {}
    func write(_ data: Data) throws {
        let message = try JSONDecoder().decode(JSON.self, from: data)
        sent.append(message)
        handler?(message)
    }
    func close() { closed = true }
    func emit(_ message: JSON) {
        var data = try! JSONEncoder().encode(message)
        data.append(10)
        onData?(data)
    }
    func reply(_ request: JSON, _ result: JSON = .object([:])) {
        emit(.object(["id": request["id"], "result": result]))
    }
}

@MainActor
struct FramingTests {
    func testUTF8FragmentationAndMultipleLines() throws {
        var parser = JSONLines()
        let bytes = Data("{\"text\":\"你好\"}\n\r\n{\"n\":2}\n".utf8)
        var decoded: [JSON] = []
        for byte in bytes { decoded += try parser.append(Data([byte])) }
        expectEqual(decoded, [.object(["text": .string("你好")]), .object(["n": .number(2)])])
    }
    func testInvalidAndOversizedInput() {
        var parser = JSONLines()
        expectThrows(try parser.append(Data("welcome to server\n".utf8)))
        parser = JSONLines()
        expectThrows(try parser.append(Data(repeating: 65, count: JSONLines.maximumLineBytes + 1)))
    }
    func testSSHArgumentBoundariesAndShellQuoting() throws {
        var profile = ServerProfile()
        profile.host = "test-server"
        profile.directory = "/tmp/a' ; touch injected; echo 'b"
        profile.codexPath = "/opt/My Codex/codex"
        profile.port = "2222"
        let args = try profile.sshArguments()
        expectEqual(Array(args.suffix(3).prefix(2)), ["--", "test-server"])
        expectTrue(args.contains("StrictHostKeyChecking=yes"))
        expectTrue(args.contains("BatchMode=yes"))
        let command = try requireValue(args.last)
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "printf '%s' " + ServerProfile.quote(profile.directory)]
        let pipe = Pipe()
        shell.standardOutput = pipe
        try shell.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()
        expectEqual(String(decoding: data, as: UTF8.self), profile.directory)
        expectEqual(command, "true")
        expectFalse(command.contains("app-server"))
        profile.host = "-oProxyCommand=touch /tmp/injected"
        expectThrows(try profile.sshArguments())
        profile.host = "server"
        profile.port = "65536"
        expectThrows(try profile.validate())
        profile.port = ""
        profile.directory = "~/project"
        expectThrows(try profile.validate())
    }
    func testManagementCommandAndDirectURLValidation() throws {
        var profile = ServerProfile()
        profile.host = "server"; profile.directory = "/project"
        let args = try profile.sshArguments(command: "uname -s; uname -m")
        expectEqual(args.last, "uname -s; uname -m")
        expectTrue(args.contains("StrictHostKeyChecking=yes"))
        profile.daemonURL = "http://unsafe/ws"
        expectThrows(try profile.validate())
        profile.daemonURL = "wss://private-host:9443/ws"
        try profile.validate()
        profile.daemonURL = "wss://user:password@private-host/ws"
        expectThrows(try profile.validate())
    }

    func testTimelineFinalItemsReplaceDeltasWithoutDuplicates() {
        var timeline = Timeline()
        timeline.delta(id: "a", kind: "agentMessage", text: "部")
        timeline.delta(id: "a", kind: "agentMessage", text: "分")
        timeline.upsert(.object(["id": .string("a"), "type": .string("agentMessage"), "text": .string("最终结果")]))
        timeline.upsert(.object(["id": .string("a"), "type": .string("agentMessage"), "text": .string("最终结果")]))
        expectEqual(timeline.entries.count, 1)
        expectEqual(timeline.entries.first?.text, "最终结果")
        timeline.diff(turnID: "t", text: "old")
        timeline.diff(turnID: "t", text: "new")
        expectEqual(timeline.entries.count, 2)
        expectEqual(timeline.entries.last?.text, "new")
    }
}

@MainActor
struct RPCClientTests {
    func testResponseNotificationAndServerRequestRouting() async throws {
        let transport = FakeTransport()
        let client = RPCClient(transport: transport)
        var events: [String] = []
        client.onNotification = { method, _ in events.append(method) }
        client.onServerRequest = { id, _, _ in try! client.respond(id: id, result: .object(["decision": .string("decline")])) }
        transport.handler = { request in
            guard request["method"].string == "initialize" else { return }
            transport.emit(.object(["method": .string("warning"), "params": .object([:])]))
            transport.emit(.object(["id": .number(42), "method": .string("item/commandExecution/requestApproval"), "params": .object([:])]))
            transport.reply(request, .object(["ok": .bool(true)]))
        }
        try client.start()
        let response = try await client.request("initialize")
        expectEqual(response["ok"], .bool(true))
        expectEqual(events, ["warning"])
        expectEqual(transport.sent.last?["result"]["decision"], .string("decline"))
        client.close()
    }
    func testTimeoutClosesConnectionAndRejectsFurtherWrites() async throws {
        let transport = FakeTransport()
        let client = RPCClient(transport: transport)
        try client.start()
        do { _ = try await client.request("turn/start", timeout: 0.01); fail("Expected timeout") }
        catch { expectTrue(error.localizedDescription.contains("超时")) }
        expectTrue(transport.closed)
        expectThrows(try client.notify("initialized"))
    }
    func testDisconnectResolvesPendingRequests() async throws {
        let transport = FakeTransport()
        let client = RPCClient(transport: transport)
        transport.handler = { _ in transport.onExit?("lost connection") }
        try client.start()
        do { _ = try await client.request("thread/list"); fail("Expected failure") }
        catch { expectEqual(error.localizedDescription, "lost connection") }
        expectTrue(transport.closed)
    }
    func testUnknownServerRequestsAreRejected() throws {
        let transport = FakeTransport()
        let client = RPCClient(transport: transport)
        try client.start()
        transport.emit(.object(["id": .string("server-1"), "method": .string("unknown/request")]))
        expectEqual(transport.sent.last?["error"]["code"], .number(-32601))
        client.close()
    }
    func testProcessDeliversResponseBeforeServerExits() async throws {
        let transport = ProcessTransport(executable: "/bin/sh", arguments: ["-c", "read line; printf '%s\\n' '{\"id\":\"1\",\"result\":{\"ok\":true}}'; read line"])
        let client = RPCClient(transport: transport)
        defer { client.close() }
        try client.start()
        let result = try await client.request("initialize", timeout: 1)
        expectEqual(result["ok"], .bool(true))
    }

    func testClosedProcessInputFailsWithoutSIGPIPE() async throws {
        let transport = ProcessTransport(executable: "/bin/sh", arguments: ["-c", "exec 0<&-; sleep 1"])
        let client = RPCClient(transport: transport)
        try client.start()
        try await Task.sleep(for: .milliseconds(150))
        do { _ = try await client.request("initialize", timeout: 3); fail("Expected closed pipe error") }
        catch { expectTrue(error.localizedDescription.contains("写入失败")) }
        client.close()
    }

    func testProcessTransportSeparatesDiagnosticsAndDrainsBeforeExit() async throws {
        let transport = ProcessTransport(executable: "/bin/sh", arguments: ["-c", "read line; printf '%s\\n' '{\"id\":\"1\",\"result\":{\"ok\":true}}'; printf 'diagnostic' >&2"])
        let client = RPCClient(transport: transport)
        var diagnostic = ""
        client.onDiagnostic = { diagnostic += $0 }
        try client.start()
        let result = try await client.request("initialize")
        expectEqual(result["ok"], .bool(true))
        try await Task.sleep(for: .milliseconds(100))
        expectEqual(diagnostic, "diagnostic")
        client.close()
    }
}

@MainActor
struct ProfileStorageTests {
    private func profile(_ backend: AgentKind) -> ServerProfile {
        var profile = ServerProfile()
        profile.name = "审查 'Bot' 🐱"
        profile.host = "dev-server"
        profile.user = "developer"
        profile.port = "2222"
        profile.identityFile = "/keys/my key"
        profile.codexPath = "/tools/codex"
        profile.directory = "/project/中文"
        profile.backend = backend
        profile.dshPath = "/tools/dsh"
        profile.dshProfile = "custom"
        profile.lastThreadID = "codex-context"
        profile.lastDshSessionID = "dsh-context"
        return profile
    }
    func testRoundTripOrderAndAtomicRollback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bots.sqlite")
        let storage = ProfileStorage(url: url)
        let codex = profile(.codex)
        var dsh = profile(.dsh)
        dsh.lastThreadID = nil
        try storage.save([dsh, codex])
        expectEqual(try ProfileStorage(url: url).load(), [dsh, codex])
        let header = try Data(contentsOf: url).prefix(16)
        expectEqual(header, Data("SQLite format 3\0".utf8))
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        expectEqual(permissions?.intValue, 0o600)
        expectThrows(try storage.save([codex, codex]))
        expectEqual(try storage.load(), [dsh, codex])
        try storage.save([codex])
        expectEqual(try storage.load(), [codex])
    }
    func testLegacyMigrationAndEmptyDatabaseDoesNotReimport() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let legacy = root.appendingPathComponent("servers.json")
        let original = [profile(.codex), profile(.dsh)]
        let data = try JSONEncoder().encode(original)
        try data.write(to: legacy)
        let storage = ProfileStorage(url: root.appendingPathComponent("bots.sqlite"))
        expectEqual(try storage.load(), original)
        expectEqual(try Data(contentsOf: legacy), data)
        try storage.save([])
        expectEqual(try storage.load(), [])
        try Data("invalid backup".utf8).write(to: legacy)
        expectEqual(try storage.load(), [])
    }
    func testMalformedMigrationCanRetryWithoutPartialCommit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let legacy = root.appendingPathComponent("servers.json")
        try Data("invalid JSON".utf8).write(to: legacy)
        let storage = ProfileStorage(url: root.appendingPathComponent("bots.sqlite"))
        expectThrows(try storage.load())
        expectThrows(try storage.save([]))
        let original = [profile(.codex)]
        var json = try requireValue(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [[String: Any]])
        for key in ["backend", "dshPath", "dshProfile", "lastDshSessionID"] { json[0].removeValue(forKey: key) }
        try JSONSerialization.data(withJSONObject: json).write(to: legacy)
        let migrated = try storage.load()
        expectEqual(migrated.first?.backend, .codex)
        expectEqual(migrated.first?.id, original.first?.id)
        expectEqual(migrated.first?.lastThreadID, original.first?.lastThreadID)
        expectEqual(migrated.first?.dshProfile, "acp")
    }
}

@MainActor
struct SessionStoreTests {
    private func fixture() throws -> (SessionStore, FakeTransport, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let transport = FakeTransport()
        let store = SessionStore(storage: ProfileStorage(url: directory.appendingPathComponent("bots.sqlite")), makeTransport: { _ in transport })
        var profile = ServerProfile()
        profile.host = "server"
        profile.directory = "/project"
        try store.saveProfile(profile)
        transport.handler = { message in
            switch message["method"].string {
            case "initialize": transport.reply(message)
            case "thread/list": transport.reply(message, .object(["data": .array([])]))
            case "thread/start", "thread/resume":
                transport.reply(message, .object([
                    "model": .string("configured-model"),
                    "thread": .object(["id": .string("thread-1"), "turns": .array([])])
                ]))
            default: break
            }
        }
        return (store, transport, directory)
    }
    func testConnectionOrderingAndSafeThreadPolicy() async throws {
        let (store, transport, directory) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: directory) }
        await store.connect()
        await store.newThread()
        expectTrue(store.connected)
        expectEqual(transport.sent.prefix(3).compactMap { $0["method"].string }, ["initialize", "initialized", "thread/list"])
        let start = try requireValue(transport.sent.first { $0["method"].string == "thread/start" })
        expectEqual(start["params"]["approvalPolicy"], .string("on-request"))
        expectEqual(start["params"]["sandbox"], .string("workspace-write"))
        expectEqual(store.threadID, "thread-1")
    }
    func testCompletionBeforeStartResponseDoesNotReviveTurnAndApprovalIsAnswered() async throws {
        let (store, transport, directory) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: directory) }
        await store.connect()
        await store.newThread()
        let old = transport.handler
        transport.handler = { message in
            guard message["method"].string == "turn/start" else { old?(message); return }
            let params: JSON = .object(["threadId": .string("thread-1"), "turn": .object(["id": .string("turn-1"), "status": .string("inProgress")])])
            transport.emit(.object(["method": .string("turn/started"), "params": params]))
            transport.emit(.object(["id": .number(17), "method": .string("item/commandExecution/requestApproval"), "params": .object([
                "threadId": .string("thread-1"), "turnId": .string("turn-1"), "itemId": .string("cmd-1"), "command": .string("ls")
            ])]))
            expectEqual(store.prompts.count, 1)
            store.answer(store.prompts[0], accept: false)
            transport.emit(.object(["method": .string("turn/completed"), "params": .object([
                "threadId": .string("thread-1"), "turn": .object(["id": .string("turn-1"), "status": .string("completed"), "items": .array([])])
            ])]))
            transport.reply(message, .object(["turn": .object(["id": .string("turn-1")])]))
        }
        await store.send("hello")
        expectFalse(store.running)
        expectTrue(store.prompts.isEmpty)
        expectEqual(store.status, "已完成")
        expectEqual(transport.sent.first { $0["id"] == .number(17) }?["result"]["decision"], .string("decline"))
    }
    func testPaginationAndRestoredProviderIsNotOverridden() async throws {
        let (store, transport, directory) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: directory) }
        await store.connect()
        let old = transport.handler
        transport.handler = { message in
            switch message["method"].string {
            case "thread/list":
                let second = message["params"]["cursor"].string == "page2"
                transport.reply(message, .object([
                    "data": .array([.object(["id": .string(second ? "b" : "a"), "preview": .string("title"), "cwd": .string("/project")])]),
                    "nextCursor": second ? .null : .string("page2")
                ]))
            case "thread/resume":
                expectEqual(message["params"]["modelProvider"], .null)
                expectEqual(message["params"]["sandbox"], .string("workspace-write"))
                transport.reply(message, .object(["thread": .object(["id": .string("a"), "historyMode": .string("paginated"), "turns": .array([])])]))
            case "thread/turns/list":
                transport.reply(message, .object(["data": .array([.object([
                    "id": .string("old-turn"), "status": .string("completed"), "items": .array([.object(["id": .string("old-message"), "type": .string("agentMessage"), "text": .string("恢复内容")])])
                ])])]))
            default: old?(message)
            }
        }
        await store.refreshThreads()
        await store.refreshThreads(more: true)
        expectEqual(store.threads.map(\.id), ["a", "b"])
        await store.openThread("a")
        expectEqual(store.timeline.entries.first?.text, "恢复内容")
        expectFalse(store.running)
    }
    func testIdleHistoryAndLiveEventsDuringPagination() async throws {
        let (store, transport, directory) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: directory) }
        await store.connect()
        let old = transport.handler
        func item(_ id: String, _ text: String) -> JSON {
            .object(["id": .string(id), "type": .string("agentMessage"), "text": .string(text)])
        }
        transport.handler = { message in
            switch message["method"].string {
            case "thread/resume":
                transport.reply(message, .object(["thread": .object([
                    "id": .string("a"), "historyMode": .string("paginated"), "status": .object(["type": .string("idle")]),
                    "turns": .array([.object(["id": .string("recent"), "status": .string("inProgress"), "items": .array([item("b", "过期快照")])])])
                ])]))
            case "thread/turns/list":
                transport.emit(.object(["method": .string("item/completed"), "params": .object([
                    "threadId": .string("a"), "item": item("c", "实时更新")
                ])]))
                transport.reply(message, .object(["data": .array([
                    .object(["id": .string("older"), "status": .string("completed"), "items": .array([item("a", "较早内容")])]),
                    .object(["id": .string("recent"), "status": .string("inProgress"), "items": .array([item("b", "最新历史")])])
                ])]))
            default: old?(message)
            }
        }
        await store.openThread("a")
        expectEqual(store.timeline.entries.map(\.id), ["a", "b", "c"])
        expectEqual(store.timeline.entries.map(\.text), ["较早内容", "最新历史", "实时更新"])
        expectFalse(store.running)
        expectFalse(store.locked)
    }

    func testInputRequestsAndExtraPermissionsHaveExplicitResponses() async throws {
        let (store, transport, directory) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: directory) }
        await store.connect()
        await store.newThread()
        transport.emit(.object(["id": .number(31), "method": .string("item/tool/requestUserInput"), "params": .object([
            "threadId": .string("thread-1"), "questions": .array([.object(["id": .string("q"), "question": .string("选哪个？")])])
        ])]))
        let prompt = try requireValue(store.prompts.first)
        store.answer(prompt, accept: true, answers: ["q": "第一个"])
        expectEqual(transport.sent.last?["result"]["answers"]["q"]["answers"], .array([.string("第一个")]))
        transport.emit(.object(["id": .number(32), "method": .string("item/permissions/requestApproval"), "params": .object([
            "threadId": .string("thread-1"), "permissions": .object(["network": .object(["enabled": .bool(true)])])
        ])]))
        expectEqual(transport.sent.last?["result"]["permissions"], .object([:]))
        expectTrue(store.prompts.isEmpty)
    }

    func testStartupFailureShowsRemoteDiagnostic() async throws {
        let (store, transport, directory) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: directory) }
        transport.handler = { message in
            if message["method"].string == "initialize" {
                transport.onDiagnostic?("/usr/bin/env: node: No such file or directory\n")
                transport.onExit?("远端连接已结束（退出码 127）。")
            }
        }
        await store.connect()
        expectFalse(store.connected)
        expectFalse(store.busy)
        expectTrue(store.errorMessage?.contains("node: No such file or directory") == true)
    }

    func testLateEventsAfterDisconnectCannotAffectStore() async throws {
        let (store, transport, directory) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        await store.connect()
        await store.newThread()
        let oldNotification = transport.onData
        store.disconnect()
        let event: JSON = .object(["method": .string("turn/started"), "params": .object(["threadId": .string("thread-1"), "turn": .object(["id": .string("late")])])])
        var data = try JSONEncoder().encode(event); data.append(10)
        oldNotification?(data)
        expectFalse(store.running)
        expectFalse(store.connected)
    }
}

@MainActor
struct DshTests {
    private func fixture(capabilities: Bool = true) throws -> (SessionStore, FakeTransport, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let transport = FakeTransport()
        let store = SessionStore(storage: ProfileStorage(url: root.appendingPathComponent("bots.sqlite")), makeTransport: { _ in transport })
        var profile = ServerProfile()
        profile.backend = .dsh
        profile.host = "server"
        profile.directory = "/project"
        profile.dshPath = "/opt/node/bin/dsh"
        try store.saveProfile(profile)
        transport.handler = { message in
            guard let method = message["method"].string else { return }
            expectEqual(message["jsonrpc"], .string("2.0"))
            switch method {
            case "initialize":
                expectEqual(message["params"]["protocolVersion"], .number(1))
                expectEqual(message["params"]["clientCapabilities"]["terminal"], .bool(false))
                transport.reply(message, .object(["protocolVersion": .number(1), "agentCapabilities": .object([
                    "sessionCapabilities": capabilities ? .object(["list": .object([:]), "resume": .object([:]), "close": .object([:])]) : .object([:])
                ])]))
            case "session/list": transport.reply(message, .object(["sessions": .array([])]))
            case "session/new": transport.reply(message, .object(["sessionId": .string("session-1"), "configOptions": .array([])]))
            case "session/close", "session/resume": transport.reply(message)
            default: break
            }
        }
        return (store, transport, root)
    }
    private func drain() async { for _ in 0..<8 { await Task.yield() } }

    func testLegacyProfileAndDSHSSHIsolation() throws {
        var profile = ServerProfile()
        profile.host = "server"
        profile.directory = "/project"
        profile.lastThreadID = "codex-thread"
        var json = try JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(profile))
        if case .object(var values) = json {
            for key in ["backend", "dshPath", "dshProfile", "lastDshSessionID"] { values.removeValue(forKey: key) }
            json = .object(values)
        }
        let migrated = try JSONDecoder().decode(ServerProfile.self, from: JSONEncoder().encode(json))
        expectEqual(migrated.backend, .codex)
        expectEqual(migrated.lastThreadID, "codex-thread")
        profile.backend = .dsh
        profile.dshPath = "/opt/My Node/dsh"
        profile.lastDshSessionID = "dsh-session"
        expectEqual(profile.recentSessionID, "dsh-session")
        let command = try requireValue(profile.sshArguments().last)
        expectEqual(command, "true")
        expectFalse(command.contains("/opt/My Node/dsh"))
        expectFalse(command.contains("app-server"))
        profile.dshProfile = "acp; touch /tmp/injected"
        expectThrows(try profile.sshArguments())
    }
    func testACPEnvelopeOnEveryMessageType() async throws {
        let transport = FakeTransport()
        let rpc = RPCClient(transport: transport, jsonRPC2: true)
        transport.handler = { message in if message["method"].string == "initialize" { transport.reply(message) } }
        try rpc.start()
        _ = try await rpc.request("initialize")
        try rpc.notify("session/cancel")
        try rpc.respond(id: .number(0), result: .object([:]))
        try rpc.reject(id: .string("bad"), message: "unsupported")
        expectTrue(transport.sent.allSatisfy { $0["jsonrpc"] == .string("2.0") })
        expectEqual(transport.sent[2]["id"], .number(0))
        rpc.close()
    }
    func testLongPromptCanStopAndDoesNotBlockApproval() async throws {
        let (store, transport, root) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: root) }
        await store.connect()
        expectFalse(transport.sent.contains { $0["method"].string == "initialized" })
        let old = transport.handler
        var pending: JSON?
        transport.handler = { message in
            switch message["method"].string {
            case "session/prompt": pending = message
            case "session/cancel":
                expectEqual(message["id"], .null)
                if let pending { transport.reply(pending, .object(["stopReason": .string("cancelled")])) }
            default: old?(message)
            }
        }
        expectTrue(await store.send("hello"))
        await drain()
        expectTrue(store.running)
        expectFalse(store.busy)
        transport.emit(.object(["id": .number(0), "method": .string("session/request_permission"), "params": .object([
            "sessionId": .string("session-1"), "toolCall": .object(["toolCallId": .string("tool")]), "options": .array([
                .object(["optionId": .string("one"), "kind": .string("allow_once")]),
                .object(["optionId": .string("no"), "kind": .string("reject_once")])
            ])
        ])]))
        let prompt = try requireValue(store.prompts.first)
        store.answer(prompt, accept: true)
        expectEqual(transport.sent.last?["id"], .number(0))
        expectEqual(transport.sent.last?["result"]["outcome"]["optionId"], .string("one"))
        await store.stop()
        await drain()
        expectFalse(store.running)
        expectFalse(store.stopping)
        expectEqual(store.status, "已停止")
    }
    func testChunksPartialToolsAndCompletion() async throws {
        let (store, transport, root) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: root) }
        await store.connect()
        let old = transport.handler
        transport.handler = { message in
            guard message["method"].string == "session/prompt" else { old?(message); return }
            @MainActor func update(_ body: JSON, session: String = "session-1") {
                transport.emit(.object(["method": .string("session/update"), "params": .object(["sessionId": .string(session), "update": body])]))
            }
            update(.object(["sessionUpdate": .string("agent_message_chunk"), "messageId": .string("a"), "content": .object(["type": .string("text"), "text": .string("第一块")])]))
            update(.object(["sessionUpdate": .string("agent_message_chunk"), "messageId": .string("a"), "content": .object(["type": .string("text"), "text": .string("第二块")])]))
            update(.object(["sessionUpdate": .string("agent_message_chunk"), "messageId": .string("wrong"), "content": .object(["text": .string("wrong")])]), session: "other")
            update(.object(["sessionUpdate": .string("tool_call"), "toolCallId": .string("tool"), "title": .string("bash"), "rawInput": .object(["command": .string("pwd"), "sandbox_permissions": .string("danger-full-access")]), "status": .string("in_progress")]))
            update(.object(["sessionUpdate": .string("tool_call_update"), "toolCallId": .string("tool"), "status": .string("completed"), "content": .array([.object(["type": .string("content"), "content": .object(["type": .string("text"), "text": .string("/project")])])])]))
            transport.reply(message, .object(["stopReason": .string("end_turn")]))
        }
        expectTrue(await store.send("test"))
        await drain()
        expectEqual(store.timeline.entries.first { $0.id == "a" }?.text, "第一块第二块")
        expectFalse(store.timeline.entries.contains { $0.id == "wrong" })
        let tool = try requireValue(store.timeline.entries.first { $0.id == "tool" })
        expectEqual(tool.title, "bash")
        expectTrue(tool.text.contains("danger-full-access"))
        expectTrue(tool.text.contains("/project"))
        expectEqual(tool.status, "completed")
        expectFalse(store.running)
        expectEqual(store.status, "本轮结束")
    }
    func testCloseResumeAndHistoryBoundary() async throws {
        let (store, transport, root) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: root) }
        await store.connect()
        await store.newThread()
        await store.openThread("session-2")
        let methods = transport.sent.compactMap { $0["method"].string }
        expectTrue(methods.firstIndex(of: "session/close")! < methods.firstIndex(of: "session/resume")!)
        expectFalse(methods.contains("session/load"))
        expectEqual(store.threadID, "session-2")
        expectTrue(store.historyNotice?.contains("不回放") == true)
        expectTrue(await store.disconnectGracefully())
        expectTrue(transport.closed)
    }
    func testCapabilitiesAndStaleApproval() async throws {
        let (store, transport, root) = try fixture(capabilities: false)
        defer { store.disconnect(); try? FileManager.default.removeItem(at: root) }
        await store.connect()
        expectTrue(store.connected)
        expectFalse(store.canListSessions)
        expectFalse(store.canResumeSessions)
        expectFalse(transport.sent.contains { $0["method"].string == "session/list" })
        expectTrue(await store.disconnectGracefully())
        let first = ServerPrompt(requestID: .number(0), method: "session/request_permission", params: .object([:]))
        let second = ServerPrompt(requestID: .number(0), method: "session/request_permission", params: .object([:]))
        expectFalse(first.id == second.id)
        expectFalse(first.canAccept)
    }
    func testStaleApprovalCannotAuthorizeNewRequestWithSameWireID() async throws {
        let (store, transport, root) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: root) }
        await store.connect()
        let old = transport.handler
        var pending: JSON?
        transport.handler = { message in
            if message["method"].string == "session/prompt" { pending = message } else { old?(message) }
        }
        func permission() -> JSON {
            .object(["id": .number(0), "method": .string("session/request_permission"), "params": .object([
                "sessionId": .string("session-1"), "options": .array([.object(["kind": .string("allow_once"), "optionId": .string("allow")])])
            ])])
        }
        expectTrue(await store.send("first"))
        await drain()
        transport.emit(permission())
        let first = try requireValue(store.prompts.first)
        store.answer(first, accept: false)
        transport.reply(try requireValue(pending), .object(["stopReason": .string("end_turn")]))
        await drain()
        expectTrue(await store.send("second"))
        await drain()
        transport.emit(permission())
        let count = transport.sent.count
        store.answer(first, accept: true)
        expectEqual(transport.sent.count, count)
        expectEqual(store.prompts.count, 1)
    }
    func testPromptRemainsPendingPastControlTimeout() async throws {
        let transport = FakeTransport()
        let rpc = RPCClient(transport: transport, jsonRPC2: true)
        let dsh = DshACPClient(rpc: rpc)
        var pending: JSON?
        transport.handler = { message in pending = message }
        try rpc.start()
        let task = Task { try await dsh.prompt(sessionID: "session", text: "long") }
        try await Task.sleep(for: .seconds(31))
        expectFalse(transport.closed)
        transport.reply(try requireValue(pending), .object(["stopReason": .string("end_turn")]))
        expectEqual(try await task.value, "end_turn")
        rpc.close()
    }

    func testDisconnectReleasesLongRequestAndIgnoresLateResponse() async throws {
        let (store, transport, root) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await store.connect()
        expectTrue(await store.send("pending"))
        await drain()
        let request = try requireValue(transport.sent.last { $0["method"].string == "session/prompt" })
        store.disconnect()
        transport.reply(request, .object(["stopReason": .string("end_turn")]))
        await drain()
        expectFalse(store.running)
        expectFalse(store.connected)
        expectEqual(store.status, "未连接")
    }
}

@MainActor
private final class ConnectionProbes {
    var transports: [FakeTransport] = []
    var events: [String] = []
    var failClose = false
}

@MainActor
struct ConnectionSwitchTests {
    private func fixture() throws -> (SessionStore, ConnectionProbes, UUID, UUID, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let probes = ConnectionProbes()
        let store = SessionStore(storage: ProfileStorage(url: root.appendingPathComponent("bots.sqlite")), makeTransport: { profile in
            let transport = FakeTransport()
            probes.transports.append(transport)
            transport.handler = { message in
                guard let method = message["method"].string else { return }
                probes.events.append(profile.backend.rawValue + ":" + method)
                switch method {
                case "initialize":
                    transport.reply(message, profile.backend == .dsh ? .object([
                        "protocolVersion": .number(1), "agentCapabilities": .object(["sessionCapabilities": .object([
                            "list": .object([:]), "resume": .object([:]), "close": .object([:])
                        ])])
                    ]) : .object([:]))
                case "session/list": transport.reply(message, .object(["sessions": .array([])]))
                case "thread/list": transport.reply(message, .object(["data": .array([])]))
                case "session/new": transport.reply(message, .object(["sessionId": .string("saved-dsh")]))
                case "session/resume": transport.reply(message)
                case "session/close":
                    if probes.failClose {
                        transport.emit(.object(["id": message["id"], "error": .object(["code": .number(-32603), "message": .string("close failed")])]))
                    } else { transport.reply(message) }
                default: break
                }
            }
            return transport
        })
        var dsh = ServerProfile()
        dsh.name = "DSH"
        dsh.host = "server-a"
        dsh.directory = "/project"
        dsh.backend = .dsh
        var codex = ServerProfile()
        codex.name = "Codex"
        codex.host = "server-b"
        codex.directory = "/project"
        try store.saveProfile(dsh)
        try store.saveProfile(codex)
        return (store, probes, dsh.id, codex.id, root)
    }
    func testCreateBotDuringTaskPreservesConnectionAndSession() async throws {
        let (store, probes, dsh, _, root) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: root) }
        await store.switchConnection(to: dsh)
        expectTrue(await store.send("pending"))
        for _ in 0..<8 { await Task.yield() }
        let session = store.threadID
        let timeline = store.timeline.entries
        let events = probes.events
        let source = try requireValue(store.selectedProfile)
        var draft = store.newBotDraft()
        expectTrue(draft.id != source.id)
        expectEqual(draft.host, source.host)
        expectEqual(draft.backend, source.backend)
        expectEqual(draft.directory, source.directory)
        expectTrue(draft.lastThreadID == nil && draft.lastDshSessionID == nil)
        draft.lastThreadID = "must-not-inherit"
        draft.lastDshSessionID = "must-not-inherit"
        try store.saveProfile(draft)
        expectEqual(store.profiles.count, 3)
        expectEqual(store.selectedID, dsh)
        expectEqual(store.threadID, session)
        expectEqual(store.timeline.entries, timeline)
        expectTrue(store.connected && store.running)
        expectEqual(probes.events, events)
        expectFalse(probes.transports[0].closed)
        let saved = try requireValue(ProfileStorage(url: root.appendingPathComponent("bots.sqlite")).load().last)
        expectEqual(saved.id, draft.id)
        expectTrue(saved.lastThreadID == nil && saved.lastDshSessionID == nil)
        var edited = source
        edited.host = "changed-host"
        expectThrows(try store.saveProfile(edited))
        expectEqual(store.selectedProfile, source)
        expectEqual(probes.events, events)
    }
    func testCreateBotOfflineSelectsNewBot() throws {
        let (store, _, _, _, root) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: root) }
        let draft = store.newBotDraft()
        try store.saveProfile(draft)
        expectEqual(store.selectedID, draft.id)
        expectFalse(store.connected)
    }
    func testIdleSwitchClosesOldBackendAndConnectsTarget() async throws {
        let (store, probes, dsh, codex, root) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: root) }
        await store.switchConnection(to: dsh)
        await store.newThread()
        expectEqual(store.threadID, "saved-dsh")
        await store.switchConnection(to: codex)
        expectTrue(store.connected)
        expectEqual(store.selectedID, codex)
        expectTrue(probes.transports[0].closed)
        expectEqual(probes.transports.count, 2)
        expectFalse(probes.events.contains("dsh:session/close"))
        await store.switchConnection(to: dsh)
        expectTrue(probes.transports[1].closed)
        expectTrue(store.connected)
        expectEqual(store.threadID, "saved-dsh")
        expectTrue(probes.events.contains("dsh:session/resume"))
        expectFalse(store.switching)
        let count = probes.transports.count
        await store.switchConnection(to: dsh)
        expectEqual(probes.transports.count, count)
    }
    func testRunningSwitchReportsReasonWithoutCancellingTask() async throws {
        let (store, probes, dsh, codex, root) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: root) }
        await store.switchConnection(to: dsh)
        expectTrue(await store.send("pending"))
        for _ in 0..<8 { await Task.yield() }
        await store.switchConnection(to: codex)
        expectEqual(store.selectedID, dsh)
        expectTrue(store.running)
        expectTrue(store.connected)
        expectEqual(probes.transports.count, 1)
        expectTrue(store.errorMessage?.contains("先停止") == true)
        expectFalse(probes.events.contains("dsh:session/cancel"))
        expectFalse(probes.events.contains("dsh:session/close"))
    }
    func testDetachDuringTaskDoesNotCancelOrCloseSession() async throws {
        let (store, probes, dsh, _, root) = try fixture()
        defer { store.disconnect(); try? FileManager.default.removeItem(at: root) }
        await store.switchConnection(to: dsh)
        expectTrue(await store.send("pending"))
        for _ in 0..<8 { await Task.yield() }
        expectTrue(await store.disconnectGracefully())
        expectFalse(store.connected)
        expectTrue(store.taskUncertain)
        expectTrue(probes.transports[0].closed)
        expectFalse(probes.events.contains("dsh:session/cancel"))
        expectFalse(probes.events.contains("dsh:session/close"))
    }

}

@MainActor
struct MultiBotTests {
    func testIndependentConnectionsTasksAndApprovals() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var transports: [UUID: FakeTransport] = [:]
        let storage = ProfileStorage(url: root.appendingPathComponent("bots.sqlite"))
        let bots = BotsStore(storage: storage, makeTransport: { profile in
            let transport = FakeTransport()
            transports[profile.id] = transport
            transport.handler = { message in
                switch message["method"].string {
                case "initialize": transport.reply(message, .object(["protocolVersion": .number(1), "agentCapabilities": .object([:])]))
                case "session/new": transport.reply(message, .object(["sessionId": .string("same-session")]))
                default: break
                }
            }
            return transport
        })
        var a = ServerProfile()
        a.backend = .dsh; a.host = "server"; a.directory = "/project"; a.name = "A"
        var b = a
        b.id = UUID(); b.name = "B"
        try bots.saveProfile(a); try bots.saveProfile(b)
        await bots.activate(a.id)
        let first = try requireValue(bots.runtime(a.id))
        expectTrue(await first.send("A task"))
        first.draft = "A draft"
        await bots.activate(b.id)
        let second = try requireValue(bots.runtime(b.id))
        expectTrue(await second.send("B task"))
        for _ in 0..<8 { await Task.yield() }
        let ta = try requireValue(transports[a.id])
        let tb = try requireValue(transports[b.id])
        let permission: JSON = .object(["id": .number(0), "method": .string("session/request_permission"), "params": .object([
            "sessionId": .string("same-session"), "options": .array([.object(["optionId": .string("once"), "kind": .string("allow_once"), "name": .string("Allow")])])
        ])])
        ta.emit(permission); tb.emit(permission)
        expectEqual(bots.pendingApprovals, 2)
        let prompt = try requireValue(first.prompts.first)
        second.answer(prompt, accept: true)
        expectEqual(second.prompts.count, 1)
        first.answer(prompt, accept: true)
        expectTrue(first.prompts.isEmpty)
        expectEqual(second.prompts.count, 1)
        await bots.activate(a.id)
        expectTrue(bots.active === first)
        expectTrue(first.running && second.running)
        expectFalse(ta.closed || tb.closed)
        expectEqual(first.draft, "A draft")
        expectEqual(transports.count, 2)
        await second.stop()
        expectFalse(first.stopping)
        expectTrue(second.stopping)
        let saved = try storage.load()
        expectEqual(saved.first { $0.id == a.id }?.lastDshSessionID, "same-session")
        expectEqual(saved.first { $0.id == b.id }?.lastDshSessionID, "same-session")
        first.disconnect(); second.disconnect()
    }
}

@MainActor
struct RecoveryTests {
    func testSnapshotsSurviveProfileUpdatesAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = ProfileStorage(url: root.appendingPathComponent("bots.sqlite"))
        var profile = ServerProfile()
        profile.host = "server"; profile.directory = "/project"; profile.backend = .dsh
        try storage.save([profile])
        let runtime = SessionStore(profile: profile, storage: storage)
        var timeline = Timeline()
        timeline.delta(id: "message", kind: "agentMessage", text: "持久消息")
        let snapshot = RuntimeSnapshot(activeSessionID: "saved", sessions: ["saved": timeline], wasConnected: true, taskUncertain: true, draft: "未发送草稿", model: "model")
        try storage.saveSnapshot(snapshot, botID: profile.id)
        try storage.saveSelection(profile.id)
        profile.lastDshSessionID = "saved"
        try storage.updateRecentSession(profile)
        try storage.save([profile])
        let saved = try requireValue(storage.loadSnapshot(profile.id))
        runtime.restore(saved)
        expectEqual(runtime.timeline.entries, timeline.entries)
        expectTrue(runtime.taskUncertain)
        expectFalse(runtime.running || runtime.connected)
        expectEqual(runtime.draft, "未发送草稿")
        let bots = BotsStore(storage: storage)
        expectEqual(bots.selectedID, profile.id)
        expectEqual(bots.active.timeline.entries, timeline.entries)
        expectEqual(bots.active.draft, "未发送草稿")
        await bots.flush()
        expectEqual(try storage.loadSelection(), profile.id)
        try storage.save([])
        expectTrue(try storage.loadSnapshot(profile.id) == nil)
    }
    func testConfigurationRevisionRejectsStaleSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = ProfileStorage(url: root.appendingPathComponent("bots.sqlite"))
        var profile = ServerProfile()
        profile.host = "server"; profile.directory = "/project"; profile.lastThreadID = "history"
        try storage.save([profile])
        let runtime = SessionStore(profile: profile, storage: storage)
        runtime.draft = "old configuration draft"
        let stale = runtime.snapshot()
        try storage.saveSnapshot(stale, botID: profile.id)
        let bots = BotsStore(storage: storage)
        profile.name = "renamed"
        try bots.saveProfile(profile)
        expectEqual(try storage.load().first?.lastThreadID, "history")
        expectEqual(try storage.loadSnapshot(profile.id)?.draft, stale.draft)
        profile.host = "different-server"
        try bots.saveProfile(profile)
        expectEqual(try storage.load().first?.configurationRevision, 2)
        expectTrue(try storage.loadSnapshot(profile.id) == nil)
        try storage.saveSnapshot(stale, botID: profile.id)
        expectTrue(try storage.loadSnapshot(profile.id) == nil)
        expectTrue(try storage.load().first?.lastThreadID == nil)
    }
    func testV2UpgradePreservesHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bots.sqlite")
        let storage = ProfileStorage(url: url)
        var profile = ServerProfile()
        profile.host = "server"; profile.directory = "/project"
        try storage.save([profile])
        let runtime = SessionStore(profile: profile, storage: storage)
        runtime.draft = "v2 cached draft"
        try storage.saveSnapshot(runtime.snapshot(), botID: profile.id)
        var db: OpaquePointer?
        expectEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        expectEqual(sqlite3_exec(db, "ALTER TABLE bots DROP COLUMN persistent; ALTER TABLE bots DROP COLUMN supervisor_path; ALTER TABLE bots DROP COLUMN configuration_revision; ALTER TABLE bots DROP COLUMN metadata; ALTER TABLE bots DROP COLUMN daemon_url; DROP TABLE project_records; PRAGMA user_version=2", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        expectEqual(try storage.load(), [profile])
        expectEqual(try storage.loadSnapshot(profile.id)?.draft, "v2 cached draft")
        expectTrue(FileManager.default.fileExists(atPath: url.path + ".v2-backup"))
    }
    func testV1UpgradeBacksUpAndPreservesIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bots.sqlite")
        let storage = ProfileStorage(url: url)
        var profile = ServerProfile()
        profile.host = "server"; profile.directory = "/project"
        try storage.save([profile])
        var db: OpaquePointer?
        expectEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        expectEqual(sqlite3_exec(db, "DROP TABLE runtime_cache; DROP TABLE app_state; ALTER TABLE bots DROP COLUMN persistent; ALTER TABLE bots DROP COLUMN supervisor_path; ALTER TABLE bots DROP COLUMN configuration_revision; ALTER TABLE bots DROP COLUMN metadata; ALTER TABLE bots DROP COLUMN daemon_url; DROP TABLE project_records; PRAGMA user_version=1", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        expectEqual(try storage.load(), [profile])
        expectTrue(FileManager.default.fileExists(atPath: url.path + ".v1-backup"))
        try storage.saveSelection(profile.id)
        expectEqual(try storage.loadSelection(), profile.id)
        var backup: OpaquePointer?
        expectEqual(sqlite3_open(url.path + ".v1-backup", &backup), SQLITE_OK)
        var statement: OpaquePointer?
        expectEqual(sqlite3_prepare_v2(backup, "PRAGMA user_version", -1, &statement, nil), SQLITE_OK)
        expectEqual(sqlite3_step(statement), SQLITE_ROW)
        expectEqual(sqlite3_column_int(statement, 0), 1)
        sqlite3_finalize(statement); sqlite3_close(backup)
    }
}

@MainActor
struct SupervisorIntegrationTests {
    func testSwiftClientDetachesAndResumesLiveTask() async throws {
        try await verify(.dsh)
        try await verify(.codex)
    }
    private func verify(_ kind: AgentKind) async throws {
        let root = URL(fileURLWithPath: "/tmp/bots-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let binary = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/daemon/botdoned-host").path
        let fixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("internal/botdoned/testdata/acp_backend.py")
        let executable = root.appendingPathComponent("backend")
        try FileManager.default.copyItem(at: fixture, to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let state = root.appendingPathComponent("state")
        let service = Process()
        service.executableURL = URL(fileURLWithPath: binary)
        service.arguments = ["--root", state.path, "serve"]
        let diagnostics = Pipe()
        service.standardError = diagnostics
        try service.run()
        defer {
            if service.isRunning { service.terminate(); service.waitUntilExit() }
            try? FileManager.default.removeItem(at: root)
        }
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: state.appendingPathComponent("run/endpoint.json").path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        expectTrue(service.isRunning)
        let storage = ProfileStorage(url: root.appendingPathComponent("bots.sqlite"))
        var profile = ServerProfile()
        profile.host = "server"; profile.directory = root.path; profile.backend = kind
        profile.dshPath = executable.path; profile.codexPath = executable.path
        try storage.save([profile])
        let inspect = Process()
        inspect.executableURL = URL(fileURLWithPath: binary); inspect.arguments = ["--root", state.path, "inspect"]
        let output = Pipe(); inspect.standardOutput = output
        try inspect.run()
        let endpointData = output.fileHandleForReading.readDataToEndOfFile(); inspect.waitUntilExit()
        expectEqual(inspect.terminationStatus, 0)
        let endpoint = try JSONDecoder().decode(BotdonedEndpoint.self, from: endpointData)
        if kind == .dsh {
            let untrustedEndpoint = BotdonedEndpoint(url: endpoint.url, token: endpoint.token, certificate: Data("wrong certificate".utf8).base64EncodedString())
            let untrusted = RPCClient(transport: DaemonWebSocketTransport(endpoint: untrustedEndpoint), jsonRPC2: true)
            try untrusted.start()
            do {
                _ = try await untrusted.request("bots/attach", .object([
                    "version": .number(1), "botId": .string(UUID().uuidString),
                    "spec": .object(["backend": .string("dsh"), "cwd": .string(root.path), "executable": .string(executable.path), "profile": .string("acp")])
                ]), timeout: 3)
                fail("An untrusted botdoned certificate was accepted")
            } catch {}
            untrusted.close()
        }
        let factory: (ServerProfile) throws -> any Transport = { profile in
            try DaemonTransport(profile: profile, transport: DaemonWebSocketTransport(endpoint: endpoint))
        }
        let first = SessionStore(profile: profile, storage: storage, makeTransport: factory)
        await first.connect()
        expectTrue(first.connected)
        expectTrue(await first.send("complete this task"))
        for _ in 0..<200 {
            if !first.prompts.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let oldPrompt = try requireValue(first.prompts.first)
        let saved = first.snapshot()
        expectTrue(saved.supervisorRunID != nil)
        expectTrue(await first.disconnectGracefully())
        expectTrue(first.requiresRemoteStop)
        try await Task.sleep(for: .milliseconds(50))
        let second = SessionStore(profile: try requireValue(storage.load().first), storage: storage, makeTransport: factory)
        defer { second.disconnect() }
        second.restore(saved)
        await second.connect()
        expectTrue(second.connected)
        expectTrue(second.running)
        expectEqual(second.snapshot().supervisorRunID, saved.supervisorRunID)
        let currentPrompt = try requireValue(second.prompts.first)
        second.answer(oldPrompt, accept: true)
        expectEqual(second.prompts.count, 1)
        second.answer(currentPrompt, accept: true)
        for _ in 0..<200 {
            if !second.running { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        expectFalse(second.running)
        expectTrue(second.timeline.entries.contains { $0.text == "done" })
        expectEqual(second.timeline.entries.filter { $0.kind == "userMessage" }.count, 1)
        expectEqual(try String(contentsOf: root.appendingPathComponent("executions"), encoding: .utf8), "executed\n")
        await second.stopBot()
        expectFalse(second.connected)
        expectFalse(second.requiresRemoteStop)
    }
}

@MainActor
struct ProjectTests {
    private func member(_ name: String, role: MemberRole) -> ServerProfile {
        var p = ServerProfile()
        p.name = name; p.host = "same-server"; p.directory = "/personal"; p.backend = .dsh
        p.identity.role = role; p.identity.specialty = "测试职责"
        return p
    }
    func testProjectIdentityScopeAndPersistence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = ProfileStorage(url: root.appendingPathComponent("bots.sqlite"))
        let team = TeamStore(storage: storage)
        let manager = member("Alice", role: .manager)
        let worker = member("Bob", role: .worker)
        try team.members.saveProfile(manager); try team.members.saveProfile(worker)
        expectThrows(try team.createProject(name: "Wrong", goal: "goal", acceptance: "test", directory: "/one", managerID: worker.id, workers: []))
        expectThrows(try team.createProject(name: "Wrong", goal: "goal", acceptance: "test", directory: "relative", managerID: manager.id, workers: [worker.id]))
        expectEqual(try storage.loadProjects().count, 0)
        expectEqual(try storage.load().count, 2)
        var incomplete = Project(name: "Rollback", goal: "x", acceptance: "x", directory: "/x", managerID: manager.id)
        incomplete.activity.append(ProjectActivity("must roll back"))
        var newProfile = worker; newProfile.id = UUID()
        expectThrows(try storage.saveProject(incomplete, adding: [newProfile, newProfile]))
        expectEqual(try storage.load().count, 2)
        expectEqual(try storage.loadProjects().count, 0)
        let one = try team.createProject(name: "One", goal: "goal", acceptance: "tests", directory: "/one", managerID: manager.id, workers: [worker.id])
        let two = try team.createProject(name: "Two", goal: "goal", acceptance: "tests", directory: "/two", managerID: manager.id, workers: [])
        try team.addMembers([worker.id], to: two)
        let first = try requireValue(team.project(one))
        let second = try requireValue(team.project(two))
        let firstBob = try requireValue(first.members.first { $0.id == worker.id })
        let secondBob = try requireValue(second.members.first { $0.id == worker.id })
        expectTrue(firstBob.runtimeID != secondBob.runtimeID && firstBob.runtimeID != worker.id)
        expectEqual(team.store(one)?.runtime(firstBob.runtimeID)?.selectedProfile?.directory, "/one")
        expectEqual(team.store(two)?.runtime(secondBob.runtimeID)?.selectedProfile?.directory, "/two")
        expectEqual(team.members.profiles.count, 2)
        try storage.saveSelection(worker.id)
        try storage.saveSelection(firstBob.runtimeID, scope: one)
        try storage.saveSelection(secondBob.runtimeID, scope: two)
        expectEqual(try storage.loadSelection(), worker.id)
        expectEqual(try storage.loadSelection(scope: one), firstBob.runtimeID)
        expectEqual(try storage.loadSelection(scope: two), secondBob.runtimeID)
        var promoted = worker; promoted.identity.role = .manager
        expectThrows(try team.members.saveProfile(promoted))
        var renamed = worker; renamed.name = "Bob renamed"
        try team.members.saveProfile(renamed)
        expectEqual(try storage.load().count, 6)
        team.members.select(worker.id); team.members.removeSelected()
        expectTrue(team.member(worker.id) != nil)
        expectTrue(team.members.errorMessage?.contains("项目") == true)
        let loaded = TeamStore(storage: storage)
        expectEqual(loaded.projects.count, 2)
        expectEqual(loaded.members.profiles.count, 2)
        expectEqual(loaded.store(one)?.profiles.count, 2)
        expectThrows(try loaded.changeStatus(one, to: .completed))
        try loaded.changeStatus(one, to: .archived)
        expectThrows(try loaded.addWork(projectID: one, title: "No", detail: "test", assigneeID: worker.id))
        var cross = member("Elsewhere", role: .worker); cross.host = "other-server"
        try team.members.saveProfile(cross)
        expectThrows(try team.addMembers([cross.id], to: two))
        expectEqual(try storage.loadProjects().first { $0.id == two }?.members.count, 2)
    }
    func testWorkExecutionGatesAndReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = ProfileStorage(url: root.appendingPathComponent("bots.sqlite"))
        var transports: [UUID: FakeTransport] = [:]
        var requests: [UUID: JSON] = [:]
        let team = TeamStore(storage: storage, makeTransport: { profile in
            let transport = FakeTransport(); transports[profile.id] = transport
            transport.handler = { message in
                switch message["method"].string {
                case "initialize": transport.reply(message, .object(["protocolVersion": .number(1), "agentCapabilities": .object([:])]))
                case "session/new": transport.reply(message, .object(["sessionId": .string(profile.id.uuidString)]))
                case "session/prompt": requests[profile.id] = message
                default: break
                }
            }
            return transport
        })
        let manager = member("Alice", role: .manager), worker = member("Bob", role: .worker)
        try team.members.saveProfile(manager); try team.members.saveProfile(worker)
        let one = try team.createProject(name: "One", goal: "goal", acceptance: "tests", directory: "/one", managerID: manager.id, workers: [worker.id])
        let two = try team.createProject(name: "Two", goal: "goal", acceptance: "tests", directory: "/two", managerID: manager.id, workers: [worker.id])
        expectThrows(try team.addWork(projectID: one, title: "x", detail: "test", assigneeID: manager.id))
        try team.addWork(projectID: one, title: "Implement", detail: "pass tests", assigneeID: worker.id)
        let item = try requireValue(team.project(one)?.items.first)
        await team.dispatch(projectID: one, itemID: item.id)
        for _ in 0..<10 { await Task.yield() }
        let binding = try requireValue(team.project(one)?.members.first { $0.id == worker.id })
        let runtime = try requireValue(team.store(one)?.runtime(binding.runtimeID))
        expectTrue(runtime.running)
        expectEqual(team.project(one)?.items.first?.status, .running)
        let request = try requireValue(requests[binding.runtimeID])
        expectTrue(request["params"]["prompt"].array.first?["text"].string?.contains("worker") == true)
        expectTrue(request["params"]["prompt"].array.first?["text"].string?.contains("/one") == true)
        let reboot = TeamStore(storage: storage)
        expectEqual(reboot.project(one)?.items.first?.status, .uncertain)
        expectEqual(requests.count, 1)
        let secondBinding = try requireValue(team.project(two)?.members.first { $0.id == worker.id })
        let secondRuntime = try requireValue(team.store(two)?.runtime(secondBinding.runtimeID))
        await secondRuntime.connect()
        expectFalse(await secondRuntime.send("must be blocked"))
        expectTrue(secondRuntime.errorMessage?.contains("忙") == true)
        let managerBinding = try requireValue(team.project(one)?.members.first { $0.id == manager.id })
        let managerRuntime = try requireValue(team.store(one)?.runtime(managerBinding.runtimeID))
        await managerRuntime.connect()
        expectFalse(await managerRuntime.send("same directory blocked"))
        expectThrows(try team.changeStatus(one, to: .archived))
        let transport = try requireValue(transports[binding.runtimeID])
        transport.reply(request, .object(["stopReason": .string("end_turn")]))
        for _ in 0..<40 { await Task.yield() }
        expectEqual(team.project(one)?.items.first?.status, .review)
        expectThrows(try team.changeStatus(one, to: .completed))
        expectThrows(try team.review(projectID: one, itemID: item.id, accept: true, note: ""))
        try team.review(projectID: one, itemID: item.id, accept: true, note: "Tests inspected")
        try team.changeStatus(one, to: .completed)
        expectEqual(team.project(one)?.status, .completed)
        expectFalse(await runtime.send("completed project cannot run"))
        for store in team.allStores { for profile in store.profiles { store.runtime(profile.id)?.disconnect() } }
        let restored = TeamStore(storage: storage)
        expectEqual(restored.project(one)?.items.first?.status, .accepted)
    }
    func testV4DirectProfilesUpgradeWithoutLosingSessions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bots.sqlite")
        let storage = ProfileStorage(url: url)
        var profile = member("Legacy", role: .worker)
        profile.lastThreadID = "codex-context"; profile.lastDshSessionID = "dsh-context"
        try storage.save([profile])
        let json = try requireValue(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        var legacy = json; legacy["persistent"] = false
        let decoded = try JSONDecoder().decode(ServerProfile.self, from: JSONSerialization.data(withJSONObject: legacy))
        expectEqual(decoded, profile)
        expectEqual(try decoded.sshArguments().last, "true")
        var db: OpaquePointer?
        expectEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        expectEqual(sqlite3_exec(db, "ALTER TABLE bots DROP COLUMN daemon_url; UPDATE bots SET persistent=0; PRAGMA user_version=4", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        expectEqual(try storage.load(), [profile])
        expectTrue(FileManager.default.fileExists(atPath: url.path + ".v4-backup"))
        expectEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        var statement: OpaquePointer?
        expectEqual(sqlite3_prepare_v2(db, "SELECT persistent FROM bots", -1, &statement, nil), SQLITE_OK)
        expectEqual(sqlite3_step(statement), SQLITE_ROW)
        expectEqual(sqlite3_column_int(statement, 0), 1)
        sqlite3_finalize(statement); sqlite3_close(db)
    }
    func testV5AutoDeploymentMigration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bots.sqlite"), storage = ProfileStorage(url: root.appendingPathComponent("bots.sqlite"))
        var profile = member("Existing", role: .manager);profile.lastDshSessionID = "saved-context"
        try storage.save([profile])
        var db: OpaquePointer?
        expectEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        expectEqual(sqlite3_exec(db, "ALTER TABLE bots DROP COLUMN daemon_url; UPDATE bots SET supervisor_path='~/.local/lib/bots/bots_supervisor.py'; PRAGMA user_version=5", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        expectEqual(try storage.load(), [profile])
        expectTrue(FileManager.default.fileExists(atPath: url.path + ".v5-backup"))
        profile.daemonURL = "wss://private-host:9443/ws"
        try storage.save([profile])
        expectEqual(try storage.load().first?.daemonURL, profile.daemonURL)
    }
    func testV3MigrationPreservesMembers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bots.sqlite"), p = member("Old", role: .worker)
        let storage = ProfileStorage(url: url)
        try storage.save([p])
        var db: OpaquePointer?
        expectEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        expectEqual(sqlite3_exec(db, "ALTER TABLE bots DROP COLUMN metadata; ALTER TABLE bots DROP COLUMN daemon_url; DROP TABLE project_records; PRAGMA user_version=3", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let migrated = try storage.load()
        expectEqual(migrated.first?.id, p.id)
        expectEqual(migrated.first?.identity.role, .worker)
        expectTrue(migrated.first?.identity.projectID == nil)
        expectTrue(FileManager.default.fileExists(atPath: url.path + ".v3-backup"))
    }
}

@MainActor
private enum Checks {
    static var failures: [String] = []
    static func record(_ message: String, file: String, line: Int) {
        let failure = "\(file):\(line): \(message)"
        failures.append(failure)
        print("FAIL: " + failure)
    }
}
private struct CheckFailure: Error {}
@MainActor
private func expectEqual<T: Equatable>(_ lhs: T, _ rhs: T, file: String = #fileID, line: Int = #line) {
    if lhs != rhs { Checks.record("\(lhs) != \(rhs)", file: file, line: line) }
}
@MainActor
private func expectTrue(_ value: Bool, file: String = #fileID, line: Int = #line) {
    if !value { Checks.record("Expected true", file: file, line: line) }
}
@MainActor
private func expectFalse(_ value: Bool, file: String = #fileID, line: Int = #line) {
    if value { Checks.record("Expected false", file: file, line: line) }
}
@MainActor
private func expectThrows<T>(_ expression: @autoclosure () throws -> T, file: String = #fileID, line: Int = #line) {
    do { _ = try expression(); Checks.record("Expected error", file: file, line: line) }
    catch {}
}
@MainActor
private func requireValue<T>(_ value: T?, file: String = #fileID, line: Int = #line) throws -> T {
    guard let value else { Checks.record("Expected non-nil value", file: file, line: line); throw CheckFailure() }
    return value
}
@MainActor
private func fail(_ text: String, file: String = #fileID, line: Int = #line) {
    Checks.record(text, file: file, line: line)
}

@main
@MainActor
struct CoreChecks {
    static func main() async {
        if CommandLine.arguments.contains("--live-dsh") {
            await liveDSH()
            return
        }
        if CommandLine.arguments.contains("--long-prompt") {
            do { try await DshTests().testPromptRemainsPendingPastControlTimeout() }
            catch { fail(error.localizedDescription) }
            print("Long prompt check: \(Checks.failures.count) failures")
            if !Checks.failures.isEmpty { exit(1) }
            return
        }
        let framing = FramingTests()
        let rpc = RPCClientTests()
        let sessions = SessionStoreTests()
        let dsh = DshTests()
        let switching = ConnectionSwitchTests()
        let tests: [(String, @MainActor () async throws -> Void)] = [
            ("Project member scope and identity persistence", { try ProjectTests().testProjectIdentityScopeAndPersistence() }),
            ("Project execution gates and review workflow", { try await ProjectTests().testWorkExecutionGatesAndReview() }),
            ("SQLite v4 direct profiles migrate to Supervisor only", { try ProjectTests().testV4DirectProfilesUpgradeWithoutLosingSessions() }),
            ("SQLite v5 botdoned automatic deployment migration", { try ProjectTests().testV5AutoDeploymentMigration() }),
            ("SQLite v3 team migration", { try ProjectTests().testV3MigrationPreservesMembers() }),
            ("Swift Supervisor client live detach and task recovery", { try await SupervisorIntegrationTests().testSwiftClientDetachesAndResumesLiveTask() }),
            ("SQLite snapshots, profile updates and restart", { try await RecoveryTests().testSnapshotsSurviveProfileUpdatesAndRestart() }),
            ("SQLite v2 upgrade preserves cached history", { try RecoveryTests().testV2UpgradePreservesHistory() }),
            ("Configuration revisions reject stale runtime snapshots", { try RecoveryTests().testConfigurationRevisionRejectsStaleSnapshot() }),
            ("SQLite v1 upgrade and backup", { try RecoveryTests().testV1UpgradeBacksUpAndPreservesIdentity() }),
            ("Independent Bot tasks, connections and approvals", { try await MultiBotTests().testIndependentConnectionsTasksAndApprovals() }),
            ("SQLite round trip, permissions and atomic rollback", { try ProfileStorageTests().testRoundTripOrderAndAtomicRollback() }),
            ("SQLite migration and no reimport after deletion", { try ProfileStorageTests().testLegacyMigrationAndEmptyDatabaseDoesNotReimport() }),
            ("SQLite migration failure and legacy compatibility", { try ProfileStorageTests().testMalformedMigrationCanRetryWithoutPartialCommit() }),
            ("Create Bot during task preserves connection and session", { try await switching.testCreateBotDuringTaskPreservesConnectionAndSession() }),
            ("Create Bot offline selects new Bot", { try switching.testCreateBotOfflineSelectsNewBot() }),
            ("Idle connection switch closes and reconnects", { try await switching.testIdleSwitchClosesOldBackendAndConnectsTarget() }),
            ("Running connection switch has explicit feedback", { try await switching.testRunningSwitchReportsReasonWithoutCancellingTask() }),
            ("Detach during task preserves remote execution", { try await switching.testDetachDuringTaskDoesNotCancelOrCloseSession() }),
            ("Legacy profile migration and DSH launch", { try dsh.testLegacyProfileAndDSHSSHIsolation() }),
            ("ACP JSON-RPC envelopes", { try await dsh.testACPEnvelopeOnEveryMessageType() }),
            ("ACP prompt cancellation and numeric approvals", { try await dsh.testLongPromptCanStopAndDoesNotBlockApproval() }),
            ("ACP message blocks and partial tools", { try await dsh.testChunksPartialToolsAndCompletion() }),
            ("ACP close and history recovery boundary", { try await dsh.testCloseResumeAndHistoryBoundary() }),
            ("ACP capabilities and approval identities", { try await dsh.testCapabilitiesAndStaleApproval() }),
            ("Approval cannot cross reused wire IDs", { try await dsh.testStaleApprovalCannotAuthorizeNewRequestWithSameWireID() }),
            ("ACP disconnect and late completion", { try await dsh.testDisconnectReleasesLongRequestAndIgnoresLateResponse() }),
            ("UTF-8 framing", { try framing.testUTF8FragmentationAndMultipleLines() }),
            ("Malformed and oversized frames", { framing.testInvalidAndOversizedInput() }),
            ("SSH argument boundaries", { try framing.testSSHArgumentBoundariesAndShellQuoting() }),
            ("botdoned management and WSS URL validation", { try framing.testManagementCommandAndDirectURLValidation() }),
            ("Timeline reconciliation", { framing.testTimelineFinalItemsReplaceDeltasWithoutDuplicates() }),
            ("Bidirectional RPC", { try await rpc.testResponseNotificationAndServerRequestRouting() }),
            ("Request timeout", { try await rpc.testTimeoutClosesConnectionAndRejectsFurtherWrites() }),
            ("Disconnect pending request", { try await rpc.testDisconnectResolvesPendingRequests() }),
            ("Unsupported request", { try rpc.testUnknownServerRequestsAreRejected() }),
            ("Response while backend remains alive", { try await rpc.testProcessDeliversResponseBeforeServerExits() }),
            ("Closed stdin does not terminate the client", { try await rpc.testClosedProcessInputFailsWithoutSIGPIPE() }),
            ("Process pipe drainage", { try await rpc.testProcessTransportSeparatesDiagnosticsAndDrainsBeforeExit() }),
            ("Handshake and execution policies", { try await sessions.testConnectionOrderingAndSafeThreadPolicy() }),
            ("Fast completion and approvals", { try await sessions.testCompletionBeforeStartResponseDoesNotReviveTurnAndApprovalIsAnswered() }),
            ("History pagination and provider preservation", { try await sessions.testPaginationAndRestoredProviderIsNotOverridden() }),
            ("Chronological history and live event reconciliation", { try await sessions.testIdleHistoryAndLiveEventsDuringPagination() }),
            ("User input and explicit permission response", { try await sessions.testInputRequestsAndExtraPermissionsHaveExplicitResponses() }),
            ("Remote startup diagnostics", { try await sessions.testStartupFailureShowsRemoteDiagnostic() }),
            ("Late events after disconnect", { try await sessions.testLateEventsAfterDisconnectCannotAffectStore() })
        ]
        for (name, test) in tests {
            let failures = Checks.failures.count
            do { try await test() }
            catch { Checks.record(error.localizedDescription, file: name, line: 0) }
            if failures == Checks.failures.count { print("PASS: " + name) }
        }
        print("\(tests.count) checks, \(Checks.failures.count) failures")
        if !Checks.failures.isEmpty { exit(1) }
    }
    private static func liveDSH() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SessionStore(storage: ProfileStorage(url: root.appendingPathComponent("bots.sqlite")))
        defer { store.disconnect(); try? FileManager.default.removeItem(at: root) }
        do {
            let env = ProcessInfo.processInfo.environment
            guard let host = env["REMOTE_AGENT_DSH_HOST"], !host.isEmpty,
                  let path = env["REMOTE_AGENT_DSH_PATH"], !path.isEmpty,
                  let cwd = env["REMOTE_AGENT_DSH_CWD"], !cwd.isEmpty else {
                throw ClientError("请设置 DSH_HOST、DSH_PATH 和 DSH_CWD。")
            }
            var profile = ServerProfile()
            profile.backend = .dsh
            profile.host = host
            profile.dshPath = path
            profile.directory = cwd
            try store.saveProfile(profile)
            await store.connect()
            guard store.connected else { throw ClientError(store.errorMessage ?? "连接失败") }
            print("PASS: remote ACP initialized and sessions listed")
            guard await store.send("只回复 REMOTE_AGENT_ACP_OK，不要调用任何工具。") else { throw ClientError(store.errorMessage ?? "提交失败") }
            let deadline = Date().addingTimeInterval(90)
            while store.running && Date() < deadline && store.prompts.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
            if store.running || !store.prompts.isEmpty {
                await store.stop()
                throw ClientError("模型回复未完成，或请求了不应自动批准的权限。")
            }
            guard store.errorMessage == nil else { throw ClientError(store.errorMessage!) }
            guard store.timeline.entries.contains(where: { $0.kind == "agentMessage" && $0.text.contains("REMOTE_AGENT_ACP_OK") }) else {
                throw ClientError("未收到预期的模型文本。")
            }
            guard !store.timeline.entries.contains(where: { !$0.isMessage }) else { throw ClientError("测试要求不执行工具，但收到工具记录。") }
            print("PASS: real SessionStore sent prompt, received model reply and settled")
            guard await store.disconnectGracefully() else { throw ClientError(store.errorMessage ?? "关闭失败") }
            print("PASS: remote session closed before SSH teardown; no permission automatically accepted")
        } catch {
            print("FAIL: " + error.localizedDescription)
            await store.disconnectGracefully(force: true)
            try? FileManager.default.removeItem(at: root)
            exit(1)
        }
    }

}
