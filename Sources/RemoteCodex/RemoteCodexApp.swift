import SwiftUI
import RemoteCodexCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: SessionStore?
    private var terminating = false
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminating { return .terminateLater }
        if store?.running == true || store?.busy == true {
            let alert = NSAlert()
            alert.messageText = "退出 bots？"
            alert.informativeText = "当前仍有任务或请求。退出将关闭 SSH 连接，远端任务不保证继续。需要停止任务时，请先返回并点击停止。"
            alert.addButton(withTitle: "返回")
            alert.addButton(withTitle: "退出")
            if alert.runModal() != .alertSecondButtonReturn { return .terminateCancel }
        }
        guard let store else { return .terminateNow }
        terminating = true
        Task { @MainActor in
            await store.disconnectGracefully(force: true)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct BotsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = SessionStore()
    var body: some Scene {
        Window("bots", id: "main") {
            ContentView(store: store)
                .frame(minWidth: 1060, minHeight: 650)
                .onAppear { delegate.store = store }
        }
        .defaultSize(width: 1320, height: 850)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建 Bot") { NotificationCenter.default.post(name: .newBotRequested, object: nil) }
                    .keyboardShortcut("n")
                Button("新建会话") { Task { await store.newThread() } }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(!store.connected || store.locked)
            }
        }
    }
}

extension Notification.Name {
    static let newBotRequested = Notification.Name("bots.newBotRequested")
}
