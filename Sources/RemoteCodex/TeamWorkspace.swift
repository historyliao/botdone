import SwiftUI
import RemoteCodexCore

private enum WorkspaceRoute: Hashable {
    case home, projects, members, settings, project(UUID), member(UUID)
}

struct TeamWorkspace: View {
    @ObservedObject var team: TeamStore
    @State private var route: WorkspaceRoute = .home
    @State private var memberDraft: ServerProfile?
    @State private var creatingProject = false
    @State private var managedMember: UUID?
    @State private var managementOutput = ""
    @State private var managing = false

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 12) {
                Label("botdone", systemImage: "person.3.sequence.fill").font(.title2.bold()).padding(.bottom, 12)
                nav("工作台", "square.grid.2x2", .home)
                nav("项目", "folder", .projects)
                nav("成员", "person.2", .members)
                Divider().padding(.vertical, 8)
                Text("进行中的项目").font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(team.projects.filter { ![.completed, .archived].contains($0.status) }) { project in
                            nav(project.name, "folder.badge.person.crop", .project(project.id))
                        }
                    }
                }
                Spacer()
                nav("设置", "gearshape", .settings)
                Text("固定团队 · 按项目协作").font(.caption2).foregroundStyle(.secondary)
            }.padding(18).navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
        } detail: {
            VStack(spacing: 0) {
                HStack {
                    Text("团队工作台").font(.headline)
                    Spacer()
                    Button { memberDraft = ServerProfile() } label: { Label("添加成员", systemImage: "person.badge.plus") }
                    Button { creatingProject = true } label: { Label("新建项目", systemImage: "plus") }.buttonStyle(.borderedProminent)
                }.padding(16)
                if let error = team.errorMessage ?? team.members.errorMessage {
                    HStack { Text(error).foregroundStyle(.red).textSelection(.enabled); Spacer(); Button("关闭") { team.errorMessage = nil; team.members.errorMessage = nil } }.padding(12)
                }
                Divider()
                page
            }.background(Color(nsColor: .textBackgroundColor))
        }
        .onReceive(NotificationCenter.default.publisher(for: .newBotRequested)) { _ in memberDraft = ServerProfile() }
        .sheet(isPresented: Binding(get: { memberDraft != nil }, set: { if !$0 { memberDraft = nil } })) {
            if let draft = memberDraft {
                ProfileEditor(profile: Binding(get: { memberDraft ?? draft }, set: { memberDraft = $0 }),
                              isNew: !team.members.profiles.contains { $0.id == draft.id }, close: { memberDraft = nil }) {
                    try team.members.saveProfile($0)
                }
            }
        }
        .sheet(isPresented: $creatingProject) {
            ProjectEditor(team: team) { id in route = .project(id) }
        }
    }

    private func manage(_ action: String) {
        guard let id = managedMember, let member = team.member(id) else { return }
        managing = true
        Task {
            defer { managing = false }
            do { managementOutput = try await BotdonedDeployment.shared.manage(member, action: action) }
            catch { managementOutput = error.localizedDescription }
        }
    }

    private func nav(_ title: String, _ symbol: String, _ destination: WorkspaceRoute) -> some View {
        Button { route = destination } label: {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity, alignment: .leading).padding(9)
                .background(route == destination ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
    }

    @ViewBuilder private var page: some View {
        switch route {
        case .home: home
        case .projects: projectList
        case .members: memberList
        case .settings:
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("设置与运行环境").font(.largeTitle.bold())
                    Text("数据存储").font(.headline)
                    Text("~/Library/Application Support/RemoteCodex/bots.sqlite").textSelection(.enabled)
                    Text("成员、项目、工作项、消息与草稿保存在 SQLite。服务器模型凭据和私钥内容不保存在这里。")
                    Text("远端常驻执行").font(.headline)
                    Text("所有成员统一通过 botdoned 运行。连接时自动通过 SSH 安装和启动 ~/.botdone/botdoned；暂离或退出后任务继续，权限申请不会自动放行。")
                    Picker("管理服务器（按成员配置）", selection: $managedMember) {
                        Text("选择成员环境").tag(Optional<UUID>.none)
                        ForEach(team.members.profiles) { Text("\($0.name) · \($0.host)").tag(Optional($0.id)) }
                    }
                    HStack {
                        Button("服务状态") { manage("status") }
                        Button("查看日志") { manage("logs") }
                        Button("空闲重启") { manage("restart") }
                    }.disabled(managing || managedMember == nil)
                    if managing { ProgressView("正在通过 SSH 管理 botdoned…") }
                    if !managementOutput.isEmpty { Text(managementOutput).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                    Link("查看部署说明", destination: URL(string: "https://github.com/historyliao/bots/blob/main/docs/persistent-connections-operations.md")!)
                    Text("协作边界").font(.headline)
                    Text("同一成员一次执行一项工作；同项目共享目录串行执行。项目参与配置与个人会话隔离。第一版由用户确认分派和验收，manager 提供规划建议。")
                }.frame(maxWidth: .infinity, alignment: .leading).padding(28)
            }
        case .project(let id):
            if let project = team.project(id), let store = team.store(id) {
                ProjectWorkspace(team: team, bots: store, projectID: project.id).id(project.id)
            } else { ContentUnavailableView("项目不存在", systemImage: "folder.badge.questionmark") }
        case .member(let id):
            if let member = team.member(id), let runtime = team.members.runtime(id) {
                VStack(spacing: 0) {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("\(member.name) · \(member.identity.role.title)").font(.title2.bold())
                            Text(member.identity.specialty.isEmpty ? "尚未设置专业职责" : member.identity.specialty).foregroundStyle(.secondary)
                            Text("参与项目：" + team.projects.filter { $0.members.contains { $0.id == id } }.map(\.name).joined(separator: "、")).font(.caption)
                        }
                        Spacer()
                        Button("编辑成员") { memberDraft = member }.disabled(runtime.connected || runtime.locked)
                        Button("删除成员", role: .destructive) { team.members.select(id); team.members.removeSelected(); if team.member(id) == nil { route = .members } }.disabled(runtime.connected || runtime.locked)
                    }.padding(18)
                    Text("个人对话 · 项目工作请进入对应项目，不在此会话分派。").font(.caption).foregroundStyle(.secondary).padding(.bottom, 8)
                    RuntimeConversation(bots: team.members, runtimeID: id, projectMode: false)
                }
            } else { ContentUnavailableView("成员不存在", systemImage: "person.crop.circle.badge.questionmark") }
        }
    }

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("一起推进下一项工作").font(.largeTitle.bold())
                    Text("\(team.projects.filter { ![.completed, .archived].contains($0.status) }.count) 个进行中的项目 · \(team.members.profiles.count) 名固定成员").foregroundStyle(.secondary)
                }
                Text("需要你处理").font(.title2.bold())
                attention
                HStack { Text("进行中的项目").font(.title2.bold()); Spacer(); Button("查看全部") { route = .projects } }
                let active = team.projects.filter { ![.completed, .archived].contains($0.status) }
                if active.isEmpty { empty("还没有项目", "先添加一名 manager，再创建项目并邀请 worker。") }
                ForEach(active) { projectCard($0) }
                HStack { Text("团队成员").font(.title2.bold()); Spacer(); Button("查看全部") { route = .members } }
                ForEach(team.members.profiles) { memberCard($0) }
                if team.members.profiles.isEmpty { empty("建立你的团队", "成员长期存在，可参与多个项目。") }
                Text("最近动态").font(.title2.bold())
                let events = team.projects.flatMap { project in project.activity.map { (project, $0) } }.sorted { $0.1.date > $1.1.date }.prefix(12)
                if events.isEmpty { Text("项目开始后，在这里显示分派、交付与验收记录。").foregroundStyle(.secondary) }
                ForEach(Array(events), id: \.1.id) { project, event in
                    Button { route = .project(project.id) } label: {
                        HStack { Image(systemName: "clock"); Text(project.name).fontWeight(.medium); Text(event.text); Spacer(); Text(event.date, style: .time).foregroundStyle(.secondary) }
                    }.buttonStyle(.plain).font(.callout)
                }
            }.padding(28)
        }
    }

    @ViewBuilder private var attention: some View {
        let reviews = team.projects.flatMap { p in p.items.filter { [.review, .uncertain].contains($0.status) }.map { (p, $0) } }
        let approvals = team.allStores.flatMap { store in store.profiles.compactMap { profile -> ServerProfile? in
            store.runtime(profile.id)?.prompts.isEmpty == false ? profile : nil
        } }
        if reviews.isEmpty && approvals.isEmpty { empty("当前没有待办", "待验收工作和成员权限申请会出现在这里。") }
        ForEach(approvals) { profile in
            Button {
                if let id = profile.identity.projectID { team.store(id)?.select(profile.id); route = .project(id) }
                else { route = .member(profile.id) }
            } label: { Label("\(profile.name) 需要权限审批 · \(profile.identity.projectID.flatMap { team.project($0)?.name } ?? "个人对话")", systemImage: "hand.raised.fill").frame(maxWidth: .infinity, alignment: .leading).padding(12) }
        }
        ForEach(Array(reviews), id: \.1.id) { project, item in
            Button { route = .project(project.id) } label: { Label("\(project.name) · \(item.title) · \(item.status.title)", systemImage: "checkmark.bubble").frame(maxWidth: .infinity, alignment: .leading).padding(12) }
        }
    }

    private var projectList: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            Text("项目").font(.largeTitle.bold())
            Text("一个项目是一项任务，有明确目标、目录、负责人和验收条件。").foregroundStyle(.secondary)
            ForEach(team.projects) { projectCard($0) }
            if team.projects.isEmpty { empty("还没有项目", "点击右上角“新建项目”开始。") }
        }.padding(28) }
    }

    private var memberList: some View {
        ScrollView { VStack(alignment: .leading, spacing: 16) {
            Text("团队成员").font(.largeTitle.bold())
            Text("身份固定，项目可变。manager 组织工作，worker 执行工作。每个成员可使用 Codex 或 DSH。").foregroundStyle(.secondary)
            ForEach(team.members.profiles) { memberCard($0) }
            if team.members.profiles.isEmpty { empty("添加第一个成员", "设置姓名、固定角色、专业职责和执行环境。") }
        }.padding(28) }
    }

    private func projectCard(_ project: Project) -> some View {
        Button { route = .project(project.id) } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack { Image(systemName: "folder.fill").foregroundStyle(.blue); Text(project.name).font(.headline); Spacer(); Text(project.status.title).font(.caption).foregroundStyle(.secondary) }
                Text(project.goal).lineLimit(2).foregroundStyle(.secondary)
                HStack { Text("负责人 \(project.members.first { $0.id == project.managerID }?.name ?? "未知")"); Text("\(project.members.count) 名成员"); Spacer(); Text("\(project.items.filter { $0.status == .accepted }.count)/\(project.items.count) 项验收通过") }.font(.caption)
                Text(project.directory).font(.caption.monospaced()).foregroundStyle(.secondary)
            }.padding(18).background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain)
    }

    private func memberCard(_ member: ServerProfile) -> some View {
        Button { route = .member(member.id) } label: {
            HStack(spacing: 14) {
                Image(systemName: member.identity.role == .manager ? "person.crop.circle.badge.checkmark" : "person.crop.circle").font(.title).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(member.name) · \(member.identity.role.title)").font(.headline)
                    Text(member.identity.specialty.isEmpty ? member.backend.title : "\(member.identity.specialty) · \(member.backend.title)").foregroundStyle(.secondary).font(.caption)
                }
                Spacer()
                Text(team.busyDescription(member.id).map { "忙于 \($0)" } ?? "空闲").font(.caption).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }.padding(16).background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain)
    }

    private func empty(_ title: String, _ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) { Text(title).font(.headline); Text(message).font(.callout).foregroundStyle(.secondary) }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading).background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct RuntimeConversation: View {
    @ObservedObject var bots: BotsStore
    var runtimeID: UUID
    var projectMode: Bool
    var body: some View {
        if let runtime = bots.runtime(runtimeID) {
            ContentView(store: runtime, bots: bots, projectMode: projectMode).id(runtimeID)
        }
    }
}

private struct ProjectEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var team: TeamStore
    var created: (UUID) -> Void
    @State private var name = ""
    @State private var goal = ""
    @State private var acceptance = ""
    @State private var directory = ""
    @State private var managerID: UUID?
    @State private var workers: Set<UUID> = []
    @State private var error: String?
    @State private var memberDraft: ServerProfile?

    private var managers: [ServerProfile] { team.members.profiles.filter { $0.identity.role == .manager } }
    private var selectedManager: ServerProfile? { managerID.flatMap { team.member($0) } }
    private func sameEnvironment(_ member: ServerProfile) -> Bool {
        guard let manager = selectedManager else { return false }
        return member.host == manager.host && member.user == manager.user && member.port == manager.port && member.identityFile == manager.identityFile
    }
    private var validation: String? {
        if managers.isEmpty { return "团队中还没有 manager，请添加负责人或修改现有成员的组织角色。" }
        if selectedManager?.identity.role != .manager { return "请选择一名 manager 作为负责人。" }
        if [name, goal, acceptance].contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return "请填写项目名称、任务目标和验收条件。"
        }
        if !directory.hasPrefix("/") || directory.contains("\n") || directory.contains("\0") { return "远端工作目录须为有效的绝对路径。" }
        if team.members.profiles.contains(where: { workers.contains($0.id) && ($0.identity.role != .worker || !sameEnvironment($0)) }) {
            return "请取消勾选与负责人 SSH 环境不同的成员。"
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("新建项目").font(.title2.bold())
            Form {
                TextField("项目名称", text: $name)
                TextField("任务目标", text: $goal, axis: .vertical).lineLimit(2...4)
                TextField("验收条件", text: $acceptance, axis: .vertical).lineLimit(2...4)
                TextField("远端工作目录", text: $directory, prompt: Text("绝对路径，例如 /data/project"))
                Picker("负责人", selection: $managerID) {
                    Text("选择 manager").tag(Optional<UUID>.none)
                    ForEach(managers) { Text("\($0.name) · \($0.host)").tag(Optional($0.id)) }
                }
                HStack {
                    Button("添加 manager") {
                        var profile = ServerProfile()
                        profile.identity.role = .manager
                        memberDraft = profile
                    }
                    if !team.members.profiles.isEmpty {
                        Menu("修改成员角色") {
                            ForEach(team.members.profiles) { member in
                                Button(member.name) { memberDraft = member }
                                    .disabled(team.members.runtime(member.id).map { $0.connected || $0.locked } ?? true)
                            }
                        }
                    }
                }
                Text("参与成员（worker）").font(.headline)
                ForEach(team.members.profiles.filter { $0.identity.role == .worker }) { member in
                    Toggle("\(member.name) · \(member.host)\(selectedManager != nil && !sameEnvironment(member) ? "（SSH 环境不同）" : "")", isOn: Binding(get: { workers.contains(member.id) }, set: { if $0 { workers.insert(member.id) } else { workers.remove(member.id) } }))
                        .disabled(!workers.contains(member.id) && !sameEnvironment(member))
                }
            }.textFieldStyle(.roundedBorder)
            Text("成员须与负责人使用同一 SSH 环境；项目会话独立于个人会话。共享目录执行串行。").font(.caption).foregroundStyle(.secondary)
            if let validation { Text(validation).foregroundStyle(.secondary).font(.callout) }
            if let error { Text(error).foregroundStyle(.red) }
            HStack { Spacer(); Button("取消") { dismiss() }; Button("创建项目") {
                do {
                    guard let managerID else { throw ClientError("请先添加并选择 manager。") }
                    let id = try team.createProject(name: name, goal: goal, acceptance: acceptance, directory: directory, managerID: managerID, workers: workers)
                    created(id); dismiss()
                } catch { self.error = error.localizedDescription }
            }.buttonStyle(.borderedProminent).disabled(validation != nil) }
        }.padding(24).frame(width: 610)
        .onAppear { if managerID == nil && managers.count == 1 { managerID = managers[0].id } }
        .sheet(item: $memberDraft) { draft in
            ProfileEditor(profile: Binding(get: { memberDraft ?? draft }, set: { memberDraft = $0 }),
                          isNew: team.member(draft.id) == nil, close: { memberDraft = nil }) { profile in
                try team.members.saveProfile(profile)
                if profile.identity.role == .manager { managerID = profile.id; workers.remove(profile.id) }
                else if managerID == profile.id { managerID = nil }
                error = nil
            }
        }
    }
}
