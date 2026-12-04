import Foundation

public struct RuntimeSnapshot: Codable, Sendable {
    public var activeSessionID: String?
    public var sessions: [String: Timeline]
    public var wasConnected: Bool
    public var taskUncertain: Bool
    public var draft: String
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
    init(_ storage: ProfileStorage) { self.storage = storage }
    func save(_ snapshot: RuntimeSnapshot, id: UUID) throws { try storage.saveSnapshot(snapshot, botID: id) }
    func select(_ id: UUID?) throws { try storage.saveSelection(id) }
}
