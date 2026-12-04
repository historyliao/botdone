import Foundation

public struct TimelineEntry: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var title: String
    public var text: String
    public var status: String
    public var isMessage: Bool { kind == "agentMessage" || kind == "userMessage" }
}

public struct Timeline: Codable, Sendable {
    public private(set) var entries: [TimelineEntry] = []
    private var toolInputs: [String: String] = [:]
    private var toolOutputs: [String: String] = [:]
    public init() {}
    public mutating func clear() { entries.removeAll(); toolInputs = [:]; toolOutputs = [:] }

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

    public mutating func delta(id: String, kind: String, text: String, title: String? = nil) {
        if let index = entries.firstIndex(where: { $0.id == id }) {
            entries[index].text = Self.bounded(entries[index].text + text)
            if let title { entries[index].title = title }
        } else {
            entries.append(TimelineEntry(id: id, kind: kind, title: title ?? (kind == "agentMessage" ? "Codex" : "执行命令"), text: Self.bounded(text), status: "inProgress"))
        }
    }

    public mutating func diff(turnID: String, text: String) {
        let id = "diff-" + turnID
        let entry = TimelineEntry(id: id, kind: "diff", title: "本轮累计 diff", text: Self.bounded(text), status: "")
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index] = entry }
        else { entries.append(entry) }
    }
    public mutating func applyACPTool(_ update: JSON) {
        guard let id = update["toolCallId"].string else { return }
        let existing = entries.first { $0.id == id }
        if !update["rawInput"].isNull { toolInputs[id] = update["rawInput"].pretty }
        if !update["content"].isNull {
            toolOutputs[id] = update["content"].array.map { block in
                let content = block["content"]
                return content["text"].string ?? block.pretty
            }.joined(separator: "\n")
        }
        let entry = TimelineEntry(id: id, kind: "toolCall", title: update["title"].string ?? existing?.title ?? "工具调用",
                                  text: Self.bounded([toolInputs[id], toolOutputs[id]].compactMap { $0 }.joined(separator: "\n\n")),
                                  status: update["status"].string ?? existing?.status ?? "")
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index] = entry }
        else { entries.append(entry) }
    }

    private static func bounded(_ text: String) -> String {
        guard text.utf8.count > 512 * 1024 else { return text }
        return "[较早内容已截断，完整记录保存在远端]\n" + String(text.suffix(128 * 1024))
    }
}

public struct ThreadSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let directory: String
    public init(id: String, title: String, directory: String) { self.id = id; self.title = title; self.directory = directory }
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
    private let contextID = UUID()
    public init(requestID: JSON, method: String, params: JSON) { self.requestID = requestID; self.method = method; self.params = params }
    public var id: String { contextID.uuidString }
    public var isACP: Bool { method == "session/request_permission" }
    public var itemID: String? { isACP ? params["toolCall"]["toolCallId"].string : params["itemId"].string }
    public var allowOptionID: String? { params["options"].array.first { $0["kind"].string == "allow_once" }?["optionId"].string }
    public var rejectOptionID: String? { params["options"].array.first { $0["kind"].string == "reject_once" }?["optionId"].string }
    public var isQuestion: Bool { method == "item/tool/requestUserInput" }
    public var title: String {
        if isACP { return "工具权限审批" }
        if isQuestion { return "Codex 需要补充信息" }
        return method == "item/fileChange/requestApproval" ? "文件修改审批" : "执行审批"
    }
    public var canAccept: Bool {
        if isACP { return allowOptionID != nil }
        let decisions = params["availableDecisions"].array
        return decisions.isEmpty || decisions.contains(.string("accept"))
    }
    public var declineDecision: String {
        let decisions = params["availableDecisions"].array
        return decisions.isEmpty || decisions.contains(.string("decline")) ? "decline" : "cancel"
    }
}
