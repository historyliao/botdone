import Foundation
import RemoteCodexCore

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
        expectTrue(command.contains("exec '/opt/My Codex/codex'"))
        profile.host = "-oProxyCommand=touch /tmp/injected"
        expectThrows(try profile.sshArguments())
        profile.host = "server"
        profile.port = "65536"
        expectThrows(try profile.validate())
        profile.port = ""
        profile.directory = "~/project"
        expectThrows(try profile.validate())
    }
    func testAbsoluteLauncherFindsSiblingNodeWithMinimalPATH() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nvm test ' " + UUID().uuidString)
        let bin = root.appendingPathComponent("bin")
        let work = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let codex = bin.appendingPathComponent("codex")
        let node = bin.appendingPathComponent("node")
        try Data("#!/usr/bin/env node\n".utf8).write(to: codex)
        try Data("#!/bin/sh\nprintf '%s\\n' \"$PWD\" \"$@\"\n".utf8).write(to: node)
        for file in [codex, node] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        var profile = ServerProfile()
        profile.host = "server"
        profile.directory = work.path
        profile.codexPath = codex.path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try requireValue(profile.sshArguments().last)]
        process.environment = ["PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        expectEqual(process.terminationStatus, 0)
        expectEqual(output.split(separator: "\n").map(String.init), [work.path, codex.path, "app-server", "--listen", "stdio://"])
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
struct SessionStoreTests {
    private func fixture() throws -> (SessionStore, FakeTransport, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let transport = FakeTransport()
        let store = SessionStore(storage: ProfileStorage(url: directory.appendingPathComponent("servers.json")), makeTransport: { _ in transport })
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
        let framing = FramingTests()
        let rpc = RPCClientTests()
        let sessions = SessionStoreTests()
        let tests: [(String, @MainActor () async throws -> Void)] = [
            ("UTF-8 framing", { try framing.testUTF8FragmentationAndMultipleLines() }),
            ("Malformed and oversized frames", { framing.testInvalidAndOversizedInput() }),
            ("SSH argument boundaries", { try framing.testSSHArgumentBoundariesAndShellQuoting() }),
            ("NVM launcher with minimal PATH", { try framing.testAbsoluteLauncherFindsSiblingNodeWithMinimalPATH() }),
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
}
