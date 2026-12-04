import SwiftUI
import RemoteCodexCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: TeamStore?
    private var terminating = false
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminating { return .terminateLater }
        if store?.hasActiveTasks == true {
            let alert = NSAlert()
            alert.messageText = "退出 botdone？"
            alert.informativeText = "当前仍有任务或请求。退出只关闭客户端连接，远端服务继续管理任务。如需停止，请先返回并点击停止。"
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
struct BotdoneApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = TeamStore()
    var body: some Scene {
        Window("botdone", id: "main") {
            TeamWorkspace(team: store)
                .frame(minWidth: 1060, minHeight: 650)
                .onAppear { delegate.store = store }
                .task { await store.restoreOnline() }
        }
        .defaultSize(width: 1320, height: 850)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("添加成员") { NotificationCenter.default.post(name: .newBotRequested, object: nil) }
                    .keyboardShortcut("n")
            }
        }
    }
}

extension Notification.Name {
    static let newBotRequested = Notification.Name("bots.newBotRequested")
}
