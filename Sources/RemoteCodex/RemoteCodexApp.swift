import SwiftUI
import RemoteCodexCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: SessionStore?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if store?.running == true || store?.busy == true {
            let alert = NSAlert()
            alert.messageText = "退出 Remote Codex？"
            alert.informativeText = "当前仍有任务或请求。退出将关闭 SSH 连接，远端任务不保证继续。需要停止任务时，请先返回并点击停止。"
            alert.addButton(withTitle: "返回")
            alert.addButton(withTitle: "退出")
            if alert.runModal() != .alertSecondButtonReturn { return .terminateCancel }
        }
        store?.disconnect()
        return .terminateNow
    }
}

@main
struct RemoteCodexApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = SessionStore()
    var body: some Scene {
        Window("Remote Codex", id: "main") {
            ContentView(store: store)
                .frame(minWidth: 940, minHeight: 650)
                .onAppear { delegate.store = store }
        }
        .defaultSize(width: 1180, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建会话") { Task { await store.newThread() } }
                    .keyboardShortcut("n")
                    .disabled(!store.connected || store.locked)
            }
        }
    }
}
