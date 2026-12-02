import SwiftUI
import RemoteCodexCore

struct ContentView: View {
    @ObservedObject var store: SessionStore
    @State private var editing: ServerProfile?
    @State private var draft = ""
    @State private var followOutput = true
    @State private var showDiagnostics = false
    @State private var expanded: Set<String> = []

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 340)
        } detail: {
            VStack(spacing: 0) {
                header
                if let error = store.errorMessage { errorBanner(error) }
                conversation
                if let prompt = store.prompts.first {
                    Label("\(prompt.title) · \(store.prompts.count) 个待处理请求", systemImage: "hand.raised.fill")
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        .background(.orange.opacity(0.12))
                }
                if showDiagnostics {
                    ScrollView {
                        Text(store.diagnostics.isEmpty ? "暂无诊断信息" : store.diagnostics)
                            .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }
                    .frame(height: 130).background(.background.secondary)
                }
                composer
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
        .sheet(item: $editing) { profile in
            ProfileEditor(profile: profile) { try store.saveProfile($0) }
        }
        .sheet(item: Binding(get: { store.prompts.first }, set: { _ in })) { prompt in
            PromptView(prompt: prompt, entries: store.timeline.entries) { accept, answers in
                store.answer(prompt, accept: accept, answers: answers)
            }
            .id(prompt.id)
            .interactiveDismissDisabled()
        }
        .toolbar {
            ToolbarItem {
                Button { showDiagnostics.toggle() } label: { Image(systemName: "terminal") }
                    .help("显示连接诊断")
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "network").font(.title2).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remote Codex").font(.headline)
                    Text("SSH 工作空间").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { editing = ServerProfile() } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless).disabled(store.connected || store.busy).help("添加服务器")
            }.padding(16)
            if store.profiles.isEmpty {
                Button("添加服务器") { editing = ServerProfile() }.padding(.horizontal, 16).padding(.bottom, 12)
            } else {
                Picker("服务器", selection: Binding(get: { store.selectedID }, set: { store.select($0) })) {
                    ForEach(store.profiles) { profile in Text(profile.name).tag(Optional(profile.id)) }
                }
                .labelsHidden().padding(.horizontal, 12).disabled(store.connected || store.busy)
                HStack {
                    Button("编辑") { editing = store.selectedProfile }.disabled(store.connected || store.busy)
                    Button("删除", role: .destructive) { store.removeProfile() }.disabled(store.connected || store.busy)
                    Spacer()
                    if store.connected {
                        Button("断开") { store.disconnect() }.disabled(store.locked)
                    } else {
                        Button("连接") { Task { await store.connect() } }.disabled(store.busy)
                            .keyboardShortcut("r", modifiers: [.command, .shift])
                    }
                }
                .controlSize(.small).padding(12)
                .disabled(store.selectedProfile == nil)
            }
            Divider()
            HStack {
                Text("会话").font(.subheadline.weight(.semibold))
                Spacer()
                Button { Task { await store.refreshThreads() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("刷新会话列表")
                Button { Task { await store.newThread() } } label: { Image(systemName: "square.and.pencil") }
                    .help("新建会话 ⌘N")
            }
            .buttonStyle(.borderless).padding(14).disabled(!store.connected || store.locked)
            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(store.threads) { thread in
                        Button { Task { await store.openThread(thread.id) } } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "bubble.left").padding(.top, 2)
                                Text(thread.title).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.system(size: 12)).padding(10)
                            .background(store.threadID == thread.id ? Color.accentColor.opacity(0.12) : .clear)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(!store.connected || store.locked)
                    }
                    if store.nextCursor != nil {
                        Button("加载更多") { Task { await store.refreshThreads(more: true) } }
                            .disabled(!store.connected || store.locked).padding(8)
                    }
                    if store.threads.isEmpty {
                        Text(store.connected ? "暂无会话，发送消息即可开始" : "连接后查看远端会话")
                            .font(.caption).foregroundStyle(.secondary).padding()
                    }
                }.padding(.horizontal, 8)
            }
            Divider()
            Label("密钥由系统 SSH 管理", systemImage: "lock.shield")
                .font(.caption).foregroundStyle(.secondary).padding(14)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 12) {
            Circle().fill(store.connected ? .green : .gray).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 4) {
                Text(store.selectedProfile?.name ?? "选择远程工作空间").font(.headline)
                Text(store.selectedProfile.map { "\($0.host) · \($0.directory)" } ?? "连接服务器，在真实项目中与 Codex 协作")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
            }
            Spacer()
            if store.busy { ProgressView().controlSize(.small) }
            VStack(alignment: .trailing, spacing: 4) {
                Text(store.status).font(.caption.weight(.medium))
                if !store.model.isEmpty { Text(store.model).font(.caption2).foregroundStyle(.secondary) }
            }
        }.padding(18).background(.background.secondary)
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .top) {
            Image(systemName: "exclamationmark.circle")
            Text(error).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button { store.errorMessage = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
        }
        .font(.callout).foregroundStyle(.red).padding(12).background(.red.opacity(0.06))
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if store.timeline.entries.isEmpty {
                        VStack(alignment: .leading, spacing: 15) {
                            Image(systemName: "terminal.fill").font(.system(size: 35)).foregroundStyle(.blue)
                            Text("在远程机器上开始协作").font(.title2.weight(.semibold))
                            Text("连接服务器后，可以让 Codex 阅读项目、解释代码，或执行修改。文件和命令都在远端运行。")
                                .foregroundStyle(.secondary)
                            Text("例如：梳理当前项目结构，并说明主要入口。")
                                .font(.callout).padding(14).background(.blue.opacity(0.06))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }.frame(maxWidth: 600, alignment: .leading).padding(.vertical, 70)
                    }
                    ForEach(store.timeline.entries) { entry in entryView(entry) }
                    Color.clear.frame(height: 1).id("bottom")
                }.padding(24).frame(maxWidth: 900).frame(maxWidth: .infinity)
            }
            .onChange(of: store.timeline.entries) { _, _ in
                if followOutput { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    @ViewBuilder
    private func entryView(_ entry: TimelineEntry) -> some View {
        if entry.isMessage {
            VStack(alignment: .leading, spacing: 8) {
                Label(entry.title, systemImage: entry.kind == "userMessage" ? "person.crop.circle" : "sparkles")
                    .font(.caption.weight(.semibold)).foregroundStyle(entry.kind == "userMessage" ? Color.secondary : .blue)
                if entry.kind == "userMessage" {
                    Text(entry.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(.init(entry.text)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(16)
            .background(entry.kind == "userMessage" ? Color.blue.opacity(0.06) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            DisclosureGroup(isExpanded: Binding(get: { expanded.contains(entry.id) }, set: { value in
                if value { expanded.insert(entry.id) } else { expanded.remove(entry.id) }
            })) {
                ScrollView(.horizontal) {
                    Text(entry.text.isEmpty ? "等待输出…" : entry.text)
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                }
            } label: {
                HStack {
                    Image(systemName: entry.kind == "commandExecution" ? "terminal" : "doc.text")
                    Text(entry.title).lineLimit(1)
                    Spacer()
                    Text(entry.status).font(.caption2).foregroundStyle(.secondary)
                }.font(.callout)
            }
            .padding(12).background(.background.secondary).clipShape(RoundedRectangle(cornerRadius: 9))
        }
    }

    private var composer: some View {
        VStack(spacing: 10) {
            HStack {
                Toggle("跟随输出", isOn: $followOutput).toggleStyle(.checkbox).font(.caption)
                Spacer()
                Text("⌘ Return 发送").font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 12) {
                TextEditor(text: $draft)
                    .font(.body).scrollContentBackground(.hidden).frame(minHeight: 60, maxHeight: 120)
                    .padding(6).background(.background.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .disabled(!store.connected || store.locked)
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text(store.connected ? "给远端 Codex 发送消息…" : "请先连接服务器")
                                .foregroundStyle(.tertiary).padding(12).allowsHitTesting(false)
                        }
                    }
                if store.running {
                    Button { Task { await store.stop() } } label: { Label("停止", systemImage: "stop.fill") }
                        .disabled(store.busy)
                } else {
                    Button {
                        let text = draft
                        Task {
                            if await store.send(text) { draft = "" }
                        }
                    } label: { Label("发送", systemImage: "arrow.up") }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                    .disabled(!store.connected || store.locked || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            Text("远端 workspace-write 沙箱 · 按需审批 · 断开连接后任务不保证继续")
                .font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }.padding(16).background(.background)
    }
}
