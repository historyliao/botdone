import SwiftUI
import RemoteCodexCore

struct ContentView: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var bots: BotsStore
    @State private var editing: ServerProfile?
    @State private var followOutput = true
    @State private var showInspector = true
    @State private var expanded: Set<String> = []
    private var accent: Color { store.backend == .dsh ? .purple : .blue }
    private var tools: [TimelineEntry] { store.timeline.entries.filter { !$0.isMessage } }

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 245, ideal: 265, max: 330)
        } detail: {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    header
                    if let error = bots.errorMessage ?? store.errorMessage { errorBanner(error) }
                    if let notice = store.historyNotice {
                        Label(notice, systemImage: "clock.arrow.circlepath")
                            .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12).background(.blue.opacity(0.05))
                    }
                    conversation
                    composer
                }.frame(minWidth: 420, maxWidth: .infinity)
                if showInspector {
                    Divider()
                    inspector.frame(width: 280)
                }
            }.background(Color(nsColor: .textBackgroundColor))
        }
        .onReceive(NotificationCenter.default.publisher(for: .newBotRequested)) { _ in beginNewBot() }
        .sheet(isPresented: Binding(get: { editing != nil || !store.prompts.isEmpty }, set: { presented in
            if !presented && store.prompts.isEmpty { editing = nil }
        })) {
            Group {
                if let prompt = store.prompts.first {
                    PromptView(prompt: prompt, entries: store.timeline.entries, stop: { let runtime = store; Task { await runtime.stop() } }) { accept, answers in
                        store.answer(prompt, accept: accept, answers: answers)
                    }.id(prompt.id)
                } else if let profile = editing {
                    ProfileEditor(profile: Binding(get: { editing ?? profile }, set: { editing = $0 }),
                                  isNew: !bots.profiles.contains { $0.id == profile.id }, close: { editing = nil }) {
                        try bots.saveProfile($0)
                    }
                }
            }.interactiveDismissDisabled(!store.prompts.isEmpty)
        }
        .toolbar {
            ToolbarItem {
                Button { showInspector.toggle() } label: { Image(systemName: "sidebar.right") }.help("显示运行详情")
            }
        }
    }

    private func beginNewBot() {
        if editing == nil { editing = bots.newBotDraft() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 22, weight: .medium)).foregroundStyle(.white)
                    .frame(width: 40, height: 40).background(.blue.gradient, in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text("bots").font(.system(size: 18, weight: .semibold))
                    Text("远程 Bot 工作台").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(18)
            Button(action: beginNewBot) { Label("新建 Bot", systemImage: "plus").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).padding(.horizontal, 14).padding(.bottom, 8)
                .help("新建 Bot ⌘N，不中断当前任务")
            sectionHeading("我的 BOTS") { EmptyView() }
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(bots.profiles) { profile in
                        Button { Task { await bots.activate(profile.id) } } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: profile.backend.symbol).font(.system(size: 15))
                                    .foregroundStyle(profile.backend == .dsh ? Color.purple : .blue)
                                    .frame(width: 30, height: 30).background(.background, in: RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(profile.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                    Text(bots.runtime(profile.id).map { $0.prompts.isEmpty ? $0.status : "待审批 \($0.prompts.count)" } ?? profile.backend.badge).font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 2)
                                if bots.selectedID == profile.id {
                                    Circle().fill(store.connected ? .green : .blue).frame(width: 7, height: 7).padding(.top, 9)
                                }
                            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(bots.selectedID == profile.id ? Color.accentColor.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).help("切换 Bot，后台任务继续运行")
                    }
                    if bots.profiles.isEmpty {
                        Button(action: beginNewBot) {
                            Label("创建第一个 Bot", systemImage: "plus.circle").frame(maxWidth: .infinity).padding(12)
                        }.buttonStyle(.plain).foregroundStyle(.blue)
                    }
                }.padding(.horizontal, 10)
            }.frame(maxHeight: min(CGFloat(max(bots.profiles.count, 1)) * 66 + 14, 210))
            if bots.selectedID != nil {
                HStack {
                    Button { editing = store.selectedProfile } label: { Image(systemName: "slider.horizontal.3") }.help("编辑 Bot")
                        .disabled(store.connected || store.busy || store.switching)
                    Button(role: .destructive) { bots.removeSelected() } label: { Image(systemName: "trash") }.help("删除 Bot")
                        .disabled(store.connected || store.busy || store.switching)
                    Spacer()
                    if store.connected {
                        Button(store.selectedProfile?.persistent == true ? "暂离" : "断开") {
                            let runtime = store
                            Task { await runtime.disconnectGracefully() }
                        }.disabled(store.selectedProfile?.persistent == true ? store.busy : store.locked)
                        if store.selectedProfile?.persistent == true {
                            Button("停止 Bot") { let runtime = store; Task { await runtime.stopBot() } }
                                .disabled(store.locked)
                        }
                    } else {
                        Button("启动 Bot") { Task { await store.connect() } }.buttonStyle(.borderedProminent)
                            .disabled(store.busy || store.switching).keyboardShortcut("r", modifiers: [.command, .shift])
                    }
                }.buttonStyle(.borderless).controlSize(.small).padding(14)
            }
            Divider().padding(.horizontal, 14)
            sectionHeading("工作会话") {
                Button { let runtime = store; Task { await runtime.refreshThreads() } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(!store.connected || store.locked || !store.canListSessions).help("刷新会话")
                Button { let runtime = store; Task { await runtime.newThread() } } label: { Image(systemName: "square.and.pencil") }
                    .disabled(!store.connected || store.locked).help("新建会话 ⇧⌘N")
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(store.threads) { thread in
                        Button { let runtime = store; Task { await runtime.openThread(thread.id) } } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: thread.id == store.threadID ? "bubble.left.and.bubble.right.fill" : "bubble.left")
                                    .foregroundStyle(thread.id == store.threadID ? accent : .secondary)
                                Text(thread.title).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                            }.font(.system(size: 12)).padding(11)
                                .background(store.threadID == thread.id ? accent.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 9))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(!store.connected || store.locked || (!store.canResumeSessions && thread.id != store.threadID))
                    }
                    if store.nextCursor != nil {
                        Button("加载更多") { let runtime = store; Task { await runtime.refreshThreads(more: true) } }.disabled(store.locked || !store.connected).padding(8)
                    }
                    if store.threads.isEmpty {
                        Text(store.connected ? "新建会话，开始一项任务" : "连接后查看远端会话")
                            .font(.caption).foregroundStyle(.tertiary).padding(.vertical, 24)
                    }
                }.padding(.horizontal, 10)
            }
            Divider()
            HStack(spacing: 7) {
                Image(systemName: "lock.shield")
                Text("SSH 加密 · 系统密钥认证")
            }.font(.caption2).foregroundStyle(.secondary).padding(16)
        }.background(Color(nsColor: .windowBackgroundColor))
    }

    private func sectionHeading<Actions: View>(_ title: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack {
            Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            Spacer()
            actions()
        }.buttonStyle(.borderless).padding(.horizontal, 18).padding(.vertical, 12)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: store.backend.symbol).foregroundStyle(accent)
                .font(.title2).frame(width: 42, height: 42).background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(store.selectedProfile?.name ?? "Bot 工作空间").font(.headline)
                    Text(store.backend.badge).font(.system(size: 9, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 3).background(accent.opacity(0.09), in: Capsule()).foregroundStyle(accent)
                }
                Text(store.selectedProfile.map { "\($0.host)  /  \($0.directory)" } ?? "通过 SSH 连接 Codex 或 DeepSeek Harness")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
            }
            Spacer()
            HStack(spacing: 6) {
                if store.busy { ProgressView().controlSize(.small) }
                else { Circle().fill(store.running ? Color.orange : (store.connected ? .green : .gray)).frame(width: 6, height: 6) }
                Text(store.status).font(.caption)
            }.padding(.horizontal, 10).padding(.vertical, 7).background(.background, in: Capsule())
        }.padding(18).background(.background.secondary)
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle")
            Text(error).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).lineLimit(8)
            Button { store.errorMessage = nil; bots.errorMessage = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
        }.font(.callout).foregroundStyle(.red).padding(12).background(.red.opacity(0.05))
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if store.timeline.entries.isEmpty {
                        VStack(alignment: .leading, spacing: 16) {
                            Text(store.historyNotice == nil ? "从一个任务开始" : "继续这个会话").font(.system(size: 27, weight: .semibold))
                            Text(store.historyNotice == nil ? "选择远端 Bot，让它在真实工作目录中阅读代码、执行命令并完成任务。" : "远端上下文已恢复。发送新消息继续工作，此后收到的内容会显示在这里。")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                Label("Codex", systemImage: "terminal")
                                Label("DeepSeek Harness", systemImage: "sparkles")
                            }.font(.caption).foregroundStyle(.secondary)
                            Button { store.draft = "梳理当前项目结构，说明主要入口，不要修改文件。" } label: {
                                HStack {
                                    Image(systemName: "folder.badge.gearshape")
                                    Text("梳理项目结构与主要入口")
                                    Spacer()
                                    Image(systemName: "arrow.up.left")
                                }.font(.callout).padding(16).background(accent.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                            }.buttonStyle(.plain).disabled(!store.connected)
                        }.padding(.vertical, 65).padding(.horizontal, 8)
                    }
                    ForEach(store.timeline.entries) { entry in entryView(entry) }
                    Color.clear.frame(height: 1).id("bottom")
                }.padding(22).frame(maxWidth: 880).frame(maxWidth: .infinity)
            }.onChange(of: store.timeline.entries) { _, _ in if followOutput { proxy.scrollTo("bottom", anchor: .bottom) } }
        }
    }

    @ViewBuilder
    private func entryView(_ entry: TimelineEntry) -> some View {
        if entry.isMessage {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: entry.kind == "userMessage" ? "person.fill" : store.backend.symbol)
                    .font(.system(size: 13)).foregroundStyle(entry.kind == "userMessage" ? Color.secondary : accent)
                    .frame(width: 28, height: 28).background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 8) {
                    Text(entry.kind == "userMessage" ? "你" : (store.selectedProfile?.name ?? store.backend.title)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if entry.kind == "userMessage" { Text(entry.text).textSelection(.enabled) }
                    else { Text(.init(entry.text)).textSelection(.enabled) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(14).background(entry.kind == "userMessage" ? accent.opacity(0.04) : .clear, in: RoundedRectangle(cornerRadius: 12))
        } else {
            DisclosureGroup(isExpanded: Binding(get: { expanded.contains(entry.id) }, set: { value in
                if value { expanded.insert(entry.id) } else { expanded.remove(entry.id) }
            })) {
                ScrollView(.horizontal) {
                    Text(entry.text.isEmpty ? "等待输出…" : entry.text).font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled).padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: entry.status == "failed" ? "exclamationmark.circle" : "wrench.and.screwdriver")
                        .foregroundStyle(entry.status == "failed" ? Color.orange : .secondary)
                    Text(entry.title).lineLimit(1)
                    Spacer()
                    Text(entry.status).font(.caption2).foregroundStyle(.secondary)
                }.font(.callout)
            }.padding(12).background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func sendMessage() {
        let runtime = store
        let text = runtime.draft
        guard runtime.connected, !runtime.locked,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task { if await runtime.send(text), runtime.draft == text { runtime.draft = "" } }
    }

    private var composer: some View {
        VStack(spacing: 10) {
            HStack {
                Toggle("跟随输出", isOn: $followOutput).toggleStyle(.checkbox).font(.caption2)
                Spacer()
                Text("Enter 发送 · Shift+Enter 换行").font(.caption2).foregroundStyle(.tertiary)
            }
            HStack(alignment: .bottom, spacing: 12) {
                MessageEditor(text: $store.draft, enabled: store.connected && !store.locked, send: sendMessage)
                    .frame(minHeight: 55, maxHeight: 110).padding(8)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                    .disabled(!store.connected || store.locked)
                    .overlay(alignment: .topLeading) {
                        if store.draft.isEmpty {
                            Text(store.connected ? "向 \(store.backend.title) 描述任务…" : "启动 Bot 后开始对话")
                                .foregroundStyle(.tertiary).padding(14).allowsHitTesting(false)
                        }
                    }
                if store.running {
                    Button { let runtime = store; Task { await runtime.stop() } } label: { Image(systemName: "stop.fill"); Text(store.stopping ? "停止中" : "停止") }
                        .disabled(store.busy || store.stopping)
                } else {
                    Button(action: sendMessage) { Image(systemName: "arrow.up"); Text("发送") }
                    .buttonStyle(.borderedProminent).tint(accent)
                    .disabled(!store.connected || store.locked || store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            Text(store.selectedProfile?.persistent == true ? "远端常驻 · 暂离后任务继续 · 停止 Bot 需先结束任务" : (store.backend == .dsh ? "DSH ACP · 更新已提交消息 · 权限由远端 profile 决定" : "Codex · workspace-write 沙箱 · 按需审批"))
                .font(.caption2).foregroundStyle(.tertiary).frame(maxWidth: .infinity, alignment: .leading)
        }.padding(16).background(.background)
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("运行详情").font(.headline)
                VStack(alignment: .leading, spacing: 12) {
                    detailRow("Bot", store.selectedProfile?.name ?? "未选择")
                    detailRow("运行引擎", store.backend.title)
                    detailRow("状态", store.status)
                    detailRow("模型", store.model.isEmpty ? "由远端配置" : store.model)
                    detailRow("传输", store.backend == .dsh ? "SSH / ACP v1" : "SSH / app-server")
                    if let id = store.threadID {
                        Text("SESSION").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                        Text(id).font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                    }
                }.padding(14).background(.background, in: RoundedRectangle(cornerRadius: 12))
                HStack {
                    statCard("工具记录", tools.count, color: accent)
                    statCard("待审批", store.prompts.count, color: .orange)
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("任务活动").font(.subheadline.weight(.semibold))
                    if tools.isEmpty { Text("执行工具后在此显示状态").font(.caption).foregroundStyle(.tertiary) }
                    ForEach(Array(tools.suffix(8))) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Circle().fill(entry.status == "failed" ? Color.orange : accent.opacity(0.7)).frame(width: 5, height: 5).padding(.top, 5)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(entry.title).font(.caption).lineLimit(2)
                                Text(entry.status).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Divider()
                DisclosureGroup("连接诊断") {
                    Text(store.diagnostics.isEmpty ? "暂无诊断信息" : store.diagnostics)
                        .font(.system(size: 10, design: .monospaced)).textSelection(.enabled).padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption)
                Label("文件与工具在服务器上运行", systemImage: "server.rack").font(.caption2).foregroundStyle(.tertiary)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }.background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
    }
    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }.font(.caption)
    }
    private func statCard(_ title: String, _ count: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(String(count)).font(.system(size: 23, weight: .semibold, design: .rounded)).foregroundStyle(color)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(13).background(.background, in: RoundedRectangle(cornerRadius: 10))
    }
}
