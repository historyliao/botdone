import Foundation
import Combine

@MainActor
public final class TeamStore: ObservableObject {
    public let members: BotsStore
    @Published public private(set) var projects: [Project] = []
    @Published public var errorMessage: String?
    private let storage: ProfileStorage
    private let makeTransport: ((ServerProfile) throws -> any Transport)?
    private var projectStores: [UUID: BotsStore] = [:]
    private var observations: [AnyCancellable] = []
    private var reservations: [UUID: UUID] = [:]
    public var hasActiveTasks: Bool { members.hasActiveTasks || projectStores.values.contains { $0.hasActiveTasks } }
    public var allStores: [BotsStore] { [members] + Array(projectStores.values) }

    public init(storage: ProfileStorage = ProfileStorage(), makeTransport: ((ServerProfile) throws -> any Transport)? = nil) {
        self.storage = storage; self.makeTransport = makeTransport
        members = BotsStore(storage: storage, makeTransport: makeTransport)
        do {
            projects = try storage.loadProjects()
            for index in projects.indices {
                for item in projects[index].items.indices where [.submitting, .running].contains(projects[index].items[item].status) {
                    projects[index].items[item].status = .uncertain
                    projects[index].items[item].note = "应用重启，执行结果待确认，不会自动重发。"
                }
                try storage.saveProject(projects[index])
            }
            for project in projects { install(project) }
        } catch { errorMessage = error.localizedDescription }
        members.validateProfileChange = { [weak self] profile in
            guard let self, let original = self.member(profile.id), original.identity.role != profile.identity.role else { return }
            if self.projects.contains(where: { ![.completed, .archived].contains($0.status) && $0.members.contains { $0.id == profile.id } }) {
                throw ClientError("成员仍参与未结束项目，请先结束项目再调整固定角色。")
            }
        }
        members.canRemove = { [weak self] id in
            self?.projects.contains(where: { $0.members.contains { $0.id == id } }) == true ? "该成员仍关联项目，保留其身份以保护项目历史。" : nil
        }
        configure(members)
        observe(members)
    }

    public func store(_ id: UUID) -> BotsStore? { projectStores[id] }
    public func project(_ id: UUID) -> Project? { projects.first { $0.id == id } }
    public func member(_ id: UUID) -> ServerProfile? { members.profiles.first { $0.id == id } }

    private func observe(_ store: BotsStore) {
        observations.append(store.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshWork(); self?.objectWillChange.send() }
        })
    }

    private func configure(_ store: BotsStore) {
        store.configureRuntime = { [weak self] runtime in
            runtime.executionGate = { [weak self, weak runtime] in
                guard let self, let profile = runtime?.selectedProfile else { return "成员不可用。" }
                return self.blockReason(profile)
            }
        }
        for profile in store.profiles {
            if let runtime = store.runtime(profile.id) { store.configureRuntime?(runtime) }
        }
    }

    private func install(_ project: Project) {
        let store = BotsStore(storage: storage, scopeProjectID: project.id, makeTransport: makeTransport)
        projectStores[project.id] = store
        if (try? storage.loadSelection(scope: project.id)) == nil,
           let manager = project.members.first(where: { $0.id == project.managerID }) { store.select(manager.runtimeID) }
        configure(store)
        observe(store)
    }

    public func busyDescription(_ memberID: UUID) -> String? {
        if reservations[memberID] != nil { return "任务提交中" }
        for store in allStores {
            for profile in store.profiles where (profile.identity.sourceMemberID ?? profile.id) == memberID {
                if let runtime = store.runtime(profile.id), runtime.running || runtime.busy || runtime.taskUncertain {
                    return profile.identity.projectID.flatMap { project($0)?.name } ?? "个人对话"
                }
            }
        }
        return nil
    }

    private func blockReason(_ profile: ServerProfile) -> String? {
        let source = profile.identity.sourceMemberID ?? profile.id
        if allStores.contains(where: { $0.runtime(profile.id)?.taskUncertain == true }) { return "该成员上次任务结果待确认，请先人工核实结果。" }
        if let reserved = reservations[source], reserved != profile.id { return "该成员正在其他任务中提交，请稍后重试。" }
        if let projectID = profile.identity.projectID {
            guard let project = project(projectID), project.status != .archived, project.status != .completed else { return "该项目已结束，不能继续执行。" }
        }
        for store in allStores {
            for other in store.profiles where other.id != profile.id {
                guard let runtime = store.runtime(other.id) else { continue }
                let sameMember = (other.identity.sourceMemberID ?? other.id) == source
                let sameProject = profile.identity.projectID != nil && other.identity.projectID == profile.identity.projectID
                if (sameMember || sameProject) && (runtime.running || runtime.busy || runtime.taskUncertain) {
                    return sameMember ? "该成员忙于其他项目或任务结果待确认。" : "项目共享工作目录，请等待当前成员执行结束。"
                }
            }
        }
        return nil
    }

    public func createProject(name: String, goal: String, acceptance: String, directory: String, managerID: UUID, workers: Set<UUID>) throws -> UUID {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !acceptance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ClientError("请填写项目名称、目标和验收条件。") }
        guard let manager = member(managerID), manager.identity.role == .manager else { throw ClientError("请选择一个 manager 作为项目负责人。") }
        let chosen = workers.union([managerID])
        let selected = members.profiles.filter { chosen.contains($0.id) }
        guard selected.count == chosen.count else { throw ClientError("成员不存在。") }
        var project = Project(name: name, goal: goal, acceptance: acceptance, directory: directory, managerID: managerID)
        var profiles: [ServerProfile] = []
        for member in selected {
            guard member.host == manager.host, member.user == manager.user, member.port == manager.port,
                  member.identityFile == manager.identityFile else { throw ClientError("第一版项目成员须使用相同 SSH 环境与账号。") }
            if member.id != managerID && member.identity.role != .worker { throw ClientError("一个项目只设置一名 manager，其余参与者须为 worker。") }
            var profile = member
            profile.id = UUID(); profile.directory = directory
            profile.lastThreadID = nil; profile.lastDshSessionID = nil
            profile.configurationRevision = 1
            profile.identity.projectID = project.id
            profile.identity.sourceMemberID = member.id
            profile.identity.instructions = """
            你是固定团队成员 \(member.name)，组织角色 \(member.identity.role.title)，专业职责：\(member.identity.specialty)。
            项目：\(name)。目标：\(goal)。验收条件：\(acceptance)。工作目录：\(directory)。
            负责人：\(manager.name)。只处理本项目范围，不扩大执行权限。共享目录禁止自行启动其他成员并行写入。
            \(member.identity.role == .manager ? "负责分析、规划、向用户建议分工、检查交付。自然语言分工建议不代表系统已派单；请用户在工作项页确认执行。" : "执行分派工作，报告实际变更、测试证据和阻塞。完成后等待验收，不自行宣称项目完成。")
            """
            try profile.validate()
            project.members.append(ProjectMember(profile: member, runtimeID: profile.id))
            profiles.append(profile)
        }
        project.activity.append(ProjectActivity("创建项目，负责人 \(manager.name)"))
        try storage.saveProject(project, adding: profiles)
        projects.append(project); install(project)
        return project.id
    }

    public func addMembers(_ ids: Set<UUID>, to projectID: UUID) throws {
        guard var project = project(projectID), ![.completed, .archived].contains(project.status),
              let managerBinding = project.members.first(where: { $0.id == project.managerID }),
              let manager = projectStores[projectID]?.profiles.first(where: { $0.id == managerBinding.runtimeID }) else { throw ClientError("项目不可修改。") }
        guard !projectBusy(projectID) else { throw ClientError("请等待项目当前任务结束再添加成员。") }
        var profiles: [ServerProfile] = []
        for id in ids {
            guard !project.members.contains(where: { $0.id == id }), let member = member(id), member.identity.role == .worker else { throw ClientError("请选择尚未加入项目的 worker。") }
            guard member.host == manager.host, member.user == manager.user, member.port == manager.port, member.identityFile == manager.identityFile else { throw ClientError("成员的 SSH 环境与项目不一致。") }
            var profile = member
            profile.id = UUID(); profile.directory = project.directory; profile.lastThreadID = nil; profile.lastDshSessionID = nil
            profile.identity.projectID = projectID; profile.identity.sourceMemberID = id
            profile.identity.instructions = "你是 \(member.name)，角色 worker，职责 \(member.identity.specialty)。项目 \(project.name)，目标 \(project.goal)，验收 \(project.acceptance)，工作目录 \(project.directory)。执行分派任务并报告证据，等待负责人验收，不扩大权限。"
            try profile.validate()
            project.members.append(ProjectMember(profile: member, runtimeID: profile.id)); profiles.append(profile)
            project.activity.append(ProjectActivity("添加成员 \(member.name)"))
        }
        try storage.saveProject(project, adding: profiles)
        replace(project)
        try projectStores[projectID]?.reload()
    }

    private func replace(_ project: Project) {
        if let index = projects.firstIndex(where: { $0.id == project.id }) { projects[index] = project }
    }

    public func projectBusy(_ id: UUID) -> Bool {
        projectStores[id]?.hasActiveTasks == true || project(id)?.items.contains { [.submitting, .running].contains($0.status) } == true
    }

    public func addWork(projectID: UUID, title: String, detail: String, assigneeID: UUID) throws {
        guard var project = project(projectID), ![.archived, .completed].contains(project.status),
              project.members.contains(where: { $0.id == assigneeID && $0.role == .worker }),
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ClientError("填写工作项和验收要求，并选择项目中的 worker。") }
        project.items.append(WorkItem(title: title, detail: detail, assigneeID: assigneeID))
        project.activity.append(ProjectActivity("创建工作项：\(title)"))
        try storage.saveProject(project); replace(project)
    }

    public func dispatch(projectID: UUID, itemID: UUID) async {
        do {
            guard var project = project(projectID), ![.archived, .completed].contains(project.status),
                  let index = project.items.firstIndex(where: { $0.id == itemID }), project.items[index].status == .todo,
                  let binding = project.members.first(where: { $0.id == project.items[index].assigneeID && $0.role == .worker }),
                  let runtime = projectStores[projectID]?.runtime(binding.runtimeID), let profile = runtime.selectedProfile else { throw ClientError("工作项不能分派。") }
            if let reason = blockReason(profile) { throw ClientError(reason) }
            guard !runtime.locked, !runtime.taskUncertain, !projectBusy(projectID) else { throw ClientError("成员或项目仍忙，或任务结果待确认。") }
            reservations[binding.id] = binding.runtimeID
            defer { reservations.removeValue(forKey: binding.id) }
            project.items[index].status = .submitting
            project.status = .active
            project.activity.append(ProjectActivity("用户确认分派：\(project.items[index].title) → \(binding.name)"))
            try storage.saveProject(project); replace(project)
            await runtime.connect()
            guard runtime.connected else { throw ClientError(runtime.errorMessage ?? "成员连接失败。") }
            let accepted = await runtime.send("工作项：\(project.items[index].title)\n具体要求与验收：\(project.items[index].detail)\n请完成后汇报修改、验证证据和未解决问题。")
            guard var latest = self.project(projectID), let current = latest.items.firstIndex(where: { $0.id == itemID }) else { return }
            latest.items[current].status = accepted ? (runtime.running ? .running : (runtime.errorMessage == nil && !runtime.taskUncertain ? .review : .uncertain)) : .uncertain
            latest.items[current].note = accepted ? "" : (runtime.errorMessage ?? "提交结果待确认，勿重复执行。")
            try storage.saveProject(latest); replace(latest)
        } catch {
            if var project = project(projectID), let index = project.items.firstIndex(where: { $0.id == itemID }), project.items[index].status == .submitting {
                project.items[index].status = .uncertain; project.items[index].note = error.localizedDescription
                try? storage.saveProject(project); replace(project)
            }
            errorMessage = error.localizedDescription
        }
    }

    private func refreshWork() {
        for original in projects {
            var project = original
            for index in project.items.indices where project.items[index].status == .running {
                guard let binding = project.members.first(where: { $0.id == project.items[index].assigneeID }),
                      let runtime = projectStores[project.id]?.runtime(binding.runtimeID), !runtime.running, !runtime.busy else { continue }
                project.items[index].status = runtime.connected && !runtime.taskUncertain && runtime.errorMessage == nil ? .review : .uncertain
                project.items[index].note = runtime.errorMessage ?? (runtime.taskUncertain ? "任务结果待确认" : "")
                project.activity.append(ProjectActivity("\(project.items[index].title)：\(project.items[index].status.title)"))
            }
            if project != original {
                do { try storage.saveProject(project); replace(project) } catch { errorMessage = error.localizedDescription }
            }
        }
    }

    public func review(projectID: UUID, itemID: UUID, accept: Bool, note: String) throws {
        guard var project = project(projectID), !projectBusy(projectID), ![.completed, .archived].contains(project.status),
              let index = project.items.firstIndex(where: { $0.id == itemID }), [.review, .uncertain].contains(project.items[index].status) else { throw ClientError("工作项尚不能验收。") }
        guard !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ClientError("请记录验收证据或退回原因。") }
        project.items[index].status = accept ? .accepted : .todo
        project.items[index].note = note
        project.activity.append(ProjectActivity("用户\(accept ? "验收通过" : "退回")：\(project.items[index].title)；\(note)"))
        try storage.saveProject(project); replace(project)
        if let binding = project.members.first(where: { $0.id == project.items[index].assigneeID }), let runtime = projectStores[projectID]?.runtime(binding.runtimeID) {
            runtime.confirmTaskOutcome()
        }
    }

    public func changeStatus(_ id: UUID, to status: ProjectStatus) throws {
        guard var project = project(id), !projectBusy(id) else { throw ClientError("请先结束项目中的任务。") }
        if [.completed, .archived].contains(status),
           project.items.contains(where: { $0.status == .uncertain }) || projectStores[id]?.profiles.contains(where: { projectStores[id]?.runtime($0.id)?.taskUncertain == true }) == true {
            throw ClientError("项目仍有结果待确认的任务，请先核实。")
        }
        if status == .completed && (project.items.isEmpty || project.items.contains { $0.status != .accepted }) { throw ClientError("请先验收全部工作项。") }
        project.status = status; project.activity.append(ProjectActivity("用户将项目标为\(status.title)"))
        try storage.saveProject(project); replace(project)
    }

    public func restoreOnline() async {
        for store in allStores { await store.restoreOnline() }
    }
    public func shutdown() async {
        let tasks = allStores.map { store in Task { @MainActor in await store.shutdown() } }
        for task in tasks { await task.value }
    }
}
