import Foundation

public enum MemberRole: String, Codable, CaseIterable, Identifiable, Sendable {
    case manager, worker
    public var id: String { rawValue }
    public var title: String { rawValue }
}

public struct MemberIdentity: Codable, Equatable, Sendable {
    public var role: MemberRole = .worker
    public var specialty = ""
    public var projectID: UUID?
    public var sourceMemberID: UUID?
    public var instructions = ""
    public init() {}
}

public enum ProjectStatus: String, Codable, CaseIterable, Sendable {
    case planning, active, completed, archived
    public var title: String {
        switch self { case .planning: "待规划"; case .active: "进行中"; case .completed: "已完成"; case .archived: "已归档" }
    }
}

public struct ProjectMember: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let runtimeID: UUID
    public let name: String
    public let role: MemberRole
    public let specialty: String
    public init(profile: ServerProfile, runtimeID: UUID) {
        id = profile.id; self.runtimeID = runtimeID; name = profile.name
        role = profile.identity.role; specialty = profile.identity.specialty
    }
}

public enum WorkStatus: String, Codable, CaseIterable, Sendable {
    case todo, submitting, running, review, accepted, uncertain
    public var title: String {
        switch self {
        case .todo: "待执行"; case .submitting: "提交中"; case .running: "执行中"
        case .review: "待验收"; case .accepted: "已通过"; case .uncertain: "结果待确认"
        }
    }
}

public struct WorkItem: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var title: String
    public var detail: String
    public var assigneeID: UUID
    public var status: WorkStatus = .todo
    public var note = ""
    public init(title: String, detail: String, assigneeID: UUID) {
        self.title = title; self.detail = detail; self.assigneeID = assigneeID
    }
}

public struct ProjectActivity: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var date = Date()
    public var text: String
    public init(_ text: String) { self.text = text }
}

public struct Project: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    public var goal: String
    public var acceptance: String
    public var directory: String
    public var managerID: UUID
    public var members: [ProjectMember] = []
    public var status: ProjectStatus = .planning
    public var items: [WorkItem] = []
    public var activity: [ProjectActivity] = []
    public var createdAt = Date()
    public init(name: String, goal: String, acceptance: String, directory: String, managerID: UUID) {
        self.name = name; self.goal = goal; self.acceptance = acceptance
        self.directory = directory; self.managerID = managerID
    }
}
