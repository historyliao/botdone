import Foundation

public struct RuntimeSnapshot: Codable, Sendable {
    public var activeSessionID: String?
    public var sessions: [String: Timeline]
    public var wasConnected: Bool
    public var taskUncertain: Bool
    public var draft: String
    public var remoteStopped: Bool?
    public var threads: [ThreadSummary]?
    public var configurationRevision: Int?
    public var supervisorRunID: String?
    public var supervisorSequence: Int?
    public var model: String
    public init(activeSessionID: String?, sessions: [String: Timeline], wasConnected: Bool, taskUncertain: Bool, draft: String, model: String) {
        self.activeSessionID = activeSessionID
        self.sessions = sessions
        self.wasConnected = wasConnected
        self.taskUncertain = taskUncertain
        self.draft = draft
        self.model = model
    }
}

actor RuntimePersistence {
    let storage: ProfileStorage
    let scope: UUID?
    init(_ storage: ProfileStorage, scope: UUID? = nil) { self.storage = storage; self.scope = scope }
    func save(_ snapshot: RuntimeSnapshot, id: UUID) throws {
        guard !Task.isCancelled else { return }
        try storage.saveSnapshot(snapshot, botID: id)
    }
    func select(_ id: UUID?) throws {
        guard !Task.isCancelled else { return }
        try storage.saveSelection(id, scope: scope)
    }
}
