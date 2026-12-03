import SwiftUI
import RemoteCodexCore

struct PromptView: View {
    let prompt: ServerPrompt
    let entries: [TimelineEntry]
    var stop: (() -> Void)? = nil
    let answer: (Bool, [String: String]) -> Void
    @State private var answers: [String: String] = [:]

    private var questions: [JSON] { prompt.params["questions"].array }
    private var ready: Bool {
        questions.allSatisfy { question in
            guard let id = question["id"].string else { return false }
            return !(answers[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(prompt.title, systemImage: prompt.isQuestion ? "questionmark.bubble" : "hand.raised")
                .font(.title2.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if prompt.isQuestion {
                        ForEach(Array(questions.enumerated()), id: \.offset) { _, question in
                            questionView(question)
                        }
                    } else {
                        if let reason = prompt.params["reason"].string { Text(reason) }
                        if let network = prompt.params["networkApprovalContext"].string {
                            Text(network)
                        } else if !prompt.params["networkApprovalContext"].isNull {
                            Text("网络访问：\(prompt.params["networkApprovalContext"].pretty)")
                        }
                        if let command = prompt.params["command"].string {
                            Text(command).font(.system(.body, design: .monospaced))
                        }
                        if let cwd = prompt.params["cwd"].string { Text("目录：\(cwd)").foregroundStyle(.secondary) }
                        if let root = prompt.params["grantRoot"].string { Text("申请写入范围：\(root)") }
                        if let item = entries.first(where: { $0.id == prompt.itemID }) {
                            if item.text.contains("danger-full-access") {
                                Label("申请绕过沙箱执行，请核对以下工具参数。", systemImage: "exclamationmark.shield")
                                    .font(.callout).foregroundStyle(.orange)
                            }
                            Text(item.title).font(.headline)
                            Text(item.text).font(.system(.caption, design: .monospaced))
                        }
                        DisclosureGroup("查看完整请求") {
                            Text(prompt.params.pretty).font(.system(.caption, design: .monospaced))
                        }
                    }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 430)
            HStack {
                if let stop { Button("停止任务", action: stop) }
                Spacer()
                Button(prompt.isQuestion ? "跳过" : "拒绝") { answer(false, [:]) }
                Button(prompt.isQuestion ? "提交回答" : "本次允许") { answer(true, answers) }
                    .buttonStyle(.borderedProminent)
                    .disabled(prompt.isQuestion ? !ready : !prompt.canAccept)
            }
        }.padding(24).frame(width: 640).frame(minHeight: 220)
    }

    @ViewBuilder
    private func questionView(_ question: JSON) -> some View {
        if let id = question["id"].string {
            VStack(alignment: .leading, spacing: 8) {
                Text(question["header"].string ?? "问题").font(.headline)
                Text(question["question"].string ?? "")
                ForEach(Array(question["options"].array.enumerated()), id: \.offset) { _, option in
                    Button {
                        answers[id] = option["label"].string ?? ""
                    } label: {
                        HStack(alignment: .top) {
                            Image(systemName: answers[id] == option["label"].string ? "checkmark.circle.fill" : "circle")
                            VStack(alignment: .leading) {
                                Text(option["label"].string ?? "")
                                Text(option["description"].string ?? "").font(.caption).foregroundStyle(.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain).padding(8).background(.background.secondary)
                }
                if question["isSecret"] == .bool(true) {
                    SecureField("填写回答", text: Binding(get: { answers[id] ?? "" }, set: { answers[id] = $0 }))
                } else {
                    TextField("选择选项或填写回答", text: Binding(get: { answers[id] ?? "" }, set: { answers[id] = $0 }))
                }
            }
        }
    }
}
