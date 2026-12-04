import Foundation
import Combine

@MainActor
public final class BotsStore: ObservableObject {
    @Published public private(set) var profiles: [ServerProfile] = []
    @Published public private(set) var selectedID: UUID?
    @Published public var errorMessage: String?
    private var runtimes: [UUID: SessionStore] = [:]
    private var observations: [UUID: AnyCancellable] = [:]
    private let storage: ProfileStorage
    private let makeTransport: ((ServerProfile) throws -> any Transport)?
    private let empty: SessionStore
    public var active: SessionStore { selectedID.flatMap { runtimes[$0] } ?? empty }
    public var hasActiveTasks: Bool { runtimes.values.contains { $0.running || $0.busy } }
    public var pendingApprovals: Int { runtimes.values.reduce(0) { $0 + $1.prompts.count } }

    public init(storage: ProfileStorage = ProfileStorage(), makeTransport: ((ServerProfile) throws -> any Transport)? = nil) {
        self.storage = storage
        self.makeTransport = makeTransport
        var placeholder = ServerProfile()
        placeholder.name = "未选择 Bot"
        empty = SessionStore(profile: placeholder, storage: storage, makeTransport: makeTransport)
        do {
            profiles = try storage.load()
            for profile in profiles { install(profile) }
            selectedID = profiles.first?.id
        } catch { errorMessage = error.localizedDescription }
    }

    public func runtime(_ id: UUID) -> SessionStore? { runtimes[id] }

    private func install(_ profile: ServerProfile) {
        let runtime = SessionStore(profile: profile, storage: storage, makeTransport: makeTransport)
        runtimes[profile.id] = runtime
        observations[profile.id] = runtime.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    public func select(_ id: UUID) {
        guard runtimes[id] != nil else { return }
        selectedID = id
    }

    public func activate(_ id: UUID) async {
        select(id)
        guard let runtime = runtimes[id] else { return }
        await runtime.connect()
    }

    public func newBotDraft() -> ServerProfile { active.newBotDraft() }

    public func saveProfile(_ input: ServerProfile) throws {
        try input.validate()
        let existing = profiles.contains { $0.id == input.id }
        if let runtime = runtimes[input.id], runtime.connected || runtime.locked {
            throw ClientError("请先断开目标 Bot 再编辑运行配置。")
        }
        var profile = input
        profile.lastThreadID = nil
        profile.lastDshSessionID = nil
        var updated = try storage.load()
        if let index = updated.firstIndex(where: { $0.id == profile.id }) { updated[index] = profile }
        else { updated.append(profile) }
        try storage.save(updated)
        profiles = updated
        install(profile)
        if selectedID == nil || (!existing && !runtimes.values.contains { $0.connected || $0.locked }) { select(profile.id) }
    }

    public func removeSelected() {
        guard let id = selectedID, let runtime = runtimes[id], !runtime.connected, !runtime.locked else { return }
        do {
            let updated = try storage.load().filter { $0.id != id }
            try storage.save(updated)
            observations.removeValue(forKey: id)
            runtimes.removeValue(forKey: id)
            profiles = updated
            selectedID = updated.first?.id
        } catch { errorMessage = error.localizedDescription }
    }

    public func shutdown() async {
        let all = Array(runtimes.values)
        let tasks = all.map { runtime in Task { @MainActor in await runtime.disconnectGracefully(force: true) } }
        for task in tasks { _ = await task.value }
    }
}
