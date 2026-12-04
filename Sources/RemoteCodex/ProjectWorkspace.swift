import SwiftUI
import RemoteCodexCore

struct ProjectWorkspace: View {
    @ObservedObject var team: TeamStore
    @ObservedObject var bots: BotsStore
    let projectID: UUID
    @State private var tab = "overview"
    @State private var selectedMember: UUID?
    @State private var creatingWork = false
    @State private var addingMembers = false
    @State private var reviewing: WorkItem?
    @State private var error: String?
    private var project: Project? { team.project(projectID) }

    var body: some View {
        if let project {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(project.name).font(.title.bold())
                        Text(project.status.title).font(.caption).padding(6).background(.blue.opacity(0.1), in: Capsule())
                        Spacer()
                        Menu("项目状态") {
                            Button("进行中") { update(.active) }
                            Button("完成项目") { update(.completed) }
                            Button("归档项目") { update(.archived) }
                            if [.completed, .archived].contains(project.status) { Button("重新打开") { update(.planning) } }
                        }
                    }
                    Text("负责人：\(project.members.first { $0.id == project.managerID }?.name ?? "未知") · \(project.directory)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Picker("项目页面", selection: $tab) {
                        Text("概览").tag("overview"); Text("工作项").tag("work"); Text("成员").tag("members"); Text("对话").tag("chat")
                    }.pickerStyle(.segmented).frame(maxWidth: 540)
                }.padding(20)
                if let error { HStack { Text(error).foregroundStyle(.red); Spacer(); Button("关闭") { self.error = nil } }.padding(12) }
                Divider()
                if tab == "chat" { chat(project) }
                else {
                    ScrollView { VStack(alignment: .leading, spacing: 20) {
                        if tab == "overview" { overview(project) }
                        else if tab == "work" { work(project) }
                        else { members(project) }
                    }.padding(24).frame(maxWidth: .infinity, alignment: .leading) }
                }
            }
            .sheet(isPresented: $creatingWork) { WorkEditor(team: team, project: project) }
            .sheet(isPresented: $addingMembers) { AddProjectMembers(team: team, project: project) }
            .sheet(item: $reviewing) { item in ReviewEditor(team: team, projectID: projectID, item: item) }
            .onChange(of: bots.selectedID) { _, id in
                if id != nil { selectedMember = id }
            }
            .onAppear {
                if let id = bots.selectedID, bots.runtime(id)?.prompts.isEmpty == false { selectedMember = id; tab = "chat" }
            }
        }
    }

    private func update(_ status: ProjectStatus) {
        do { try team.changeStatus(projectID, to: status) } catch { self.error = error.localizedDescription }
    }

    @ViewBuilder private func overview(_ project: Project) -> some View {
        Text("任务目标").font(.title2.bold()); Text(project.goal).textSelection(.enabled)
        Text("完成条件").font(.title2.bold()); Text(project.acceptance).textSelection(.enabled)
        HStack {
            Button("与负责人讨论计划") {
                selectedMember = project.members.first { $0.id == project.managerID }?.runtimeID
                if let selectedMember { bots.select(selectedMember) }
                tab = "chat"
            }.buttonStyle(.borderedProminent)
            Button("创建工作项") { creatingWork = true }.disabled([.archived, .completed].contains(project.status))
        }
        Label("同一成员一次执行一项任务；项目共享目录串行执行。分派与验收由用户确认。", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
        Text("项目动态").font(.title2.bold())
        ForEach(project.activity.reversed()) { event in
            HStack(alignment: .top) { Text(event.date, style: .time).foregroundStyle(.secondary); Text(event.text) }.font(.callout)
        }
    }

    @ViewBuilder private func members(_ project: Project) -> some View {
        HStack { Text("项目成员").font(.title2.bold()); Spacer(); Button("添加已有成员") { addingMembers = true }.disabled([.archived, .completed].contains(project.status)) }
        ForEach(project.members) { member in
            HStack {
                Image(systemName: member.role == .manager ? "person.crop.circle.badge.checkmark" : "person.crop.circle").font(.title2)
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(member.name) · \(member.role.title)").font(.headline)
                    Text(member.specialty.isEmpty ? "尚未设置专业职责" : member.specialty).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(bots.runtime(member.runtimeID)?.status ?? "未启动").font(.caption)
                if let count = bots.runtime(member.runtimeID)?.prompts.count, count > 0 { Text("待审批 \(count)").foregroundStyle(.orange) }
                Button("查看对话") { selectedMember = member.runtimeID; bots.select(member.runtimeID); tab = "chat" }
            }.padding(16).background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder private func work(_ project: Project) -> some View {
        HStack { Text("工作项").font(.title2.bold()); Spacer(); Button("创建工作项") { creatingWork = true }.disabled([.archived, .completed].contains(project.status)) }
        if project.items.isEmpty { Text("与 manager 确认计划后，在这里创建并分派具体工作。").foregroundStyle(.secondary) }
        ForEach(project.items) { item in
            VStack(alignment: .leading, spacing: 12) {
                HStack { Text(item.title).font(.headline); Spacer(); Text(item.status.title).font(.caption) }
                Text(item.detail).textSelection(.enabled)
                Text("负责人：\(project.members.first { $0.id == item.assigneeID }?.name ?? "未知")").font(.caption).foregroundStyle(.secondary)
                if !item.note.isEmpty { Text(item.note).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                HStack {
                    if item.status == .todo {
                        Button("分派执行") { Task { await team.dispatch(projectID: projectID, itemID: item.id) } }.buttonStyle(.borderedProminent)
                            .disabled(team.projectBusy(projectID) || [.archived, .completed].contains(project.status))
                    }
                    if [.review, .uncertain].contains(item.status) {
                        Button("查看结果并验收") { reviewing = item }.disabled(team.projectBusy(projectID) || [.archived, .completed].contains(project.status))
                    }
                    Button("打开执行对话") {
                        selectedMember = project.members.first { $0.id == item.assigneeID }?.runtimeID
                        if let selectedMember { bots.select(selectedMember) }; tab = "chat"
                    }
                }
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading).background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func chat(_ project: Project) -> some View {
        VStack(spacing: 0) {
            HStack {
                Picker("对话成员", selection: Binding(get: {
                    selectedMember ?? bots.selectedID ?? project.members.first { $0.id == project.managerID }?.runtimeID
                }, set: { id in selectedMember = id; if let id { bots.select(id) } })) {
                    ForEach(project.members) { member in Text("\(member.name) · \(member.role.title)").tag(Optional(member.runtimeID)) }
                }.frame(maxWidth: 360)
                Spacer()
                Text("项目独立会话").font(.caption).foregroundStyle(.secondary)
            }.padding(12)
            if let id = selectedMember ?? bots.selectedID ?? project.members.first(where: { $0.id == project.managerID })?.runtimeID {
                RuntimeConversation(bots: bots, runtimeID: id, projectMode: true)
            }
        }
    }
}

private struct WorkEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var team: TeamStore
    let project: Project
    @State private var title = ""
    @State private var detail = ""
    @State private var assignee: UUID?
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("创建工作项").font(.title2.bold())
            TextField("标题", text: $title)
            TextField("具体工作与验收要求", text: $detail, axis: .vertical).lineLimit(3...6)
            Picker("执行成员", selection: $assignee) {
                Text("选择 worker").tag(Optional<UUID>.none)
                ForEach(project.members.filter { $0.role == .worker }) { Text($0.name).tag(Optional($0.id)) }
            }
            Text("创建后由用户确认分派，不会立即执行。").font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red) }
            HStack { Spacer(); Button("取消") { dismiss() }; Button("创建") {
                do {
                    guard let assignee else { throw ClientError("请选择 worker。") }
                    try team.addWork(projectID: project.id, title: title, detail: detail, assigneeID: assignee)
                    dismiss()
                } catch { self.error = error.localizedDescription }
            }.buttonStyle(.borderedProminent) }
        }.textFieldStyle(.roundedBorder).padding(24).frame(width: 550)
    }
}

private struct ReviewEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var team: TeamStore
    let projectID: UUID
    let item: WorkItem
    @State private var note = ""
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("验收：\(item.title)").font(.title2.bold())
            Text("请先在执行对话中检查实际变更与验证结果。结果待确认的任务应先核实远端状态，退回后不会自动重发。").font(.callout).foregroundStyle(.secondary)
            TextField("验证证据或退回原因", text: $note, axis: .vertical).lineLimit(3...6).textFieldStyle(.roundedBorder)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Button("取消") { dismiss() }; Spacer()
                Button("退回待执行") { review(false) }
                Button("验收通过") { review(true) }.buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width: 560)
    }
    private func review(_ accept: Bool) {
        do { try team.review(projectID: projectID, itemID: item.id, accept: accept, note: note); dismiss() }
        catch { self.error = error.localizedDescription }
    }
}

private struct AddProjectMembers: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var team: TeamStore
    let project: Project
    @State private var selected: Set<UUID> = []
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加已有成员").font(.title2.bold())
            Text("成员身份固定，加入后创建本项目独立会话。").font(.caption).foregroundStyle(.secondary)
            let available = team.members.profiles.filter { p in p.identity.role == .worker && !project.members.contains { $0.id == p.id } }
            if available.isEmpty { Text("没有可添加的 worker，请先在成员页添加。").foregroundStyle(.secondary) }
            ForEach(available) { member in
                Toggle("\(member.name) · \(member.host)", isOn: Binding(get: { selected.contains(member.id) }, set: { if $0 { selected.insert(member.id) } else { selected.remove(member.id) } }))
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack { Spacer(); Button("取消") { dismiss() }; Button("添加") {
                do { try team.addMembers(selected, to: project.id); dismiss() } catch { self.error = error.localizedDescription }
            }.disabled(selected.isEmpty).buttonStyle(.borderedProminent) }
        }.padding(24).frame(width: 500)
    }
}
