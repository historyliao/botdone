import Foundation

public struct TimelineEntry: Identifiable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var title: String
    public var text: String
    public var status: String
    public var isMessage: Bool { kind == "agentMessage" || kind == "userMessage" }
}

public struct Timeline: Sendable {
    public private(set) var entries: [TimelineEntry] = []
    public init() {}
    public mutating func clear() { entries.removeAll() }

    public mutating func upsert(_ item: JSON) {
        guard let id = item["id"].string, let type = item["type"].string else { return }
        let existing = entries.first(where: { $0.id == id })
        let title: String
        let text: String
        switch type {
        case "userMessage":
            title = "你"
            text = item["content"].array.compactMap { $0["text"].string }.joined(separator: "\n")
        case "agentMessage":
            title = "Codex"
            text = item["text"].string ?? existing?.text ?? ""
        case "commandExecution":
            title = item["command"].string ?? "执行命令"
            text = item["aggregatedOutput"].string ?? existing?.text ?? ""
        case "fileChange":
            title = "文件变更"
            text = item["changes"].array.map { ($0["path"].string ?? "") + "\n" + ($0["diff"].string ?? "") }.joined(separator: "\n\n")
        case "plan": title = "计划"; text = item["text"].string ?? ""
        case "reasoning": return
        default:
            title = type
            text = item.pretty
        }
        let entry = TimelineEntry(id: id, kind: type, title: title, text: Self.bounded(text), status: item["status"].string ?? "")
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index] = entry }
        else { entries.append(entry) }
    }

    public mutating func delta(id: String, kind: String, text: String) {
        if let index = entries.firstIndex(where: { $0.id == id }) {
            entries[index].text = Self.bounded(entries[index].text + text)
        } else {
            entries.append(TimelineEntry(id: id, kind: kind, title: kind == "agentMessage" ? "Codex" : "执行命令", text: Self.bounded(text), status: "inProgress"))
        }
    }

    public mutating func diff(turnID: String, text: String) {
        let id = "diff-" + turnID
        let entry = TimelineEntry(id: id, kind: "diff", title: "本轮累计 diff", text: Self.bounded(text), status: "")
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index] = entry }
        else { entries.append(entry) }
    }
    private static func bounded(_ text: String) -> String {
        guard text.utf8.count > 512 * 1024 else { return text }
        return "[较早内容已截断，完整记录保存在远端]\n" + String(text.suffix(128 * 1024))
    }
}

public struct ThreadSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let directory: String
    public init?(_ json: JSON) {
        guard let id = json["id"].string else { return nil }
        self.id = id
        title = json["name"].string ?? json["preview"].string.flatMap { $0.isEmpty ? nil : $0 } ?? "新会话"
        directory = json["cwd"].string ?? ""
    }
}

public struct ServerPrompt: Identifiable, Equatable, Sendable {
    public let requestID: JSON
    public let method: String
    public let params: JSON
    public var id: String { requestID.pretty }
    public var isQuestion: Bool { method == "item/tool/requestUserInput" }
    public var title: String {
        if isQuestion { return "Codex 需要补充信息" }
        return method == "item/fileChange/requestApproval" ? "文件修改审批" : "执行审批"
    }
    public var canAccept: Bool {
        let decisions = params["availableDecisions"].array
        return decisions.isEmpty || decisions.contains(.string("accept"))
    }
    public var declineDecision: String {
        let decisions = params["availableDecisions"].array
        return decisions.isEmpty || decisions.contains(.string("decline")) ? "decline" : "cancel"
    }
}
