import SwiftUI
import RemoteCodexCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: BotsStore?
    private var terminating = false
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminating { return .terminateLater }
        if store?.hasActiveTasks == true {
            let alert = NSAlert()
            alert.messageText = "退出 bots？"
            alert.informativeText = "当前仍有任务或请求。常驻 Bot 将继续在远端运行；直接连接的 Bot 会断开，任务不保证继续。需要停止任务时，请先返回并点击停止。"
            alert.addButton(withTitle: "返回")
            alert.addButton(withTitle: "退出")
            if alert.runModal() != .alertSecondButtonReturn { return .terminateCancel }
        }
        guard let store else { return .terminateNow }
        terminating = true
        Task { @MainActor in
            await store.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct BotsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = BotsStore()
    var body: some Scene {
        Window("bots", id: "main") {
            BotsWorkspace(store: store)
                .frame(minWidth: 1060, minHeight: 650)
                .onAppear { delegate.store = store }
                .task { await store.restoreOnline() }
        }
        .defaultSize(width: 1320, height: 850)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建 Bot") { NotificationCenter.default.post(name: .newBotRequested, object: nil) }
                    .keyboardShortcut("n")
                Button("新建会话") { let runtime = store.active; Task { await runtime.newThread() } }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(!store.active.connected || store.active.locked)
            }
        }
    }
}

extension Notification.Name {
    static let newBotRequested = Notification.Name("bots.newBotRequested")
}

struct BotsWorkspace: View {
    @ObservedObject var store: BotsStore
    var body: some View { ContentView(store: store.active, bots: store) }
}
