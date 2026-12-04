import Foundation
import Combine

@MainActor
public final class BotsStore: ObservableObject {
    @Published public private(set) var profiles: [ServerProfile] = []
    @Published public private(set) var selectedID: UUID?
    @Published public var errorMessage: String?
    private var runtimes: [UUID: SessionStore] = [:]
    private var observations: [UUID: AnyCancellable] = [:]
    private var selectionSave: Task<Void, Never>?
    private var saves: [UUID: Task<Void, Never>] = [:]
    private var restoreIDs: [UUID] = []
    private var restored = false
    private var shuttingDown = false
    public let scopeProjectID: UUID?
    public var validateProfileChange: ((ServerProfile) throws -> Void)?
    public var canRemove: ((UUID) -> String?)?
    public var configureRuntime: ((SessionStore) -> Void)?
    private let persistence: RuntimePersistence
    private let storage: ProfileStorage
    private let makeTransport: ((ServerProfile) throws -> any Transport)?
    private let empty: SessionStore
    public var active: SessionStore { selectedID.flatMap { runtimes[$0] } ?? empty }
    public var hasActiveTasks: Bool { runtimes.values.contains { $0.running || $0.busy } }
    public var pendingApprovals: Int { runtimes.values.reduce(0) { $0 + $1.prompts.count } }

    public init(storage: ProfileStorage = ProfileStorage(), scopeProjectID: UUID? = nil, makeTransport: ((ServerProfile) throws -> any Transport)? = nil) {
        self.scopeProjectID = scopeProjectID
        self.storage = storage
        self.persistence = RuntimePersistence(storage, scope: scopeProjectID)
        self.makeTransport = makeTransport
        var placeholder = ServerProfile()
        placeholder.name = "未选择 Bot"
        empty = SessionStore(profile: placeholder, storage: storage, makeTransport: makeTransport)
        do {
            profiles = try storage.load().filter { $0.identity.projectID == scopeProjectID }
            for profile in profiles { install(profile) }
            let selected = try storage.loadSelection(scope: scopeProjectID)
            selectedID = profiles.contains { $0.id == selected } ? selected : profiles.first?.id
        } catch { errorMessage = error.localizedDescription }
    }

    public func runtime(_ id: UUID) -> SessionStore? { runtimes[id] }

    private func install(_ profile: ServerProfile) {
        let runtime = SessionStore(profile: profile, storage: storage, makeTransport: makeTransport)
        do {
            if let snapshot = try storage.loadSnapshot(profile.id) {
                runtime.restore(snapshot)
                if snapshot.wasConnected { restoreIDs.append(profile.id) }
            }
        } catch { errorMessage = "缓存读取失败：" + error.localizedDescription }
        configureRuntime?(runtime)
        runtimes[profile.id] = runtime
        observations[profile.id] = runtime.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            self.objectWillChange.send()
            self.scheduleSave(profile.id)
        }
    }

    public func select(_ id: UUID) {
        guard runtimes[id] != nil else { return }
        selectedID = id
        selectionSave?.cancel()
        selectionSave = Task { do { try await persistence.select(id) } catch { errorMessage = error.localizedDescription } }
    }

    public func activate(_ id: UUID) async {
        select(id)
        guard let runtime = runtimes[id] else { return }
        await runtime.connect()
    }

    public func newBotDraft() -> ServerProfile { active.newBotDraft() }

    public func saveProfile(_ input: ServerProfile) throws {
        try input.validate()
        try validateProfileChange?(input)
        guard input.identity.projectID == scopeProjectID else { throw ClientError("成员作用域不匹配。") }
        let existing = profiles.contains { $0.id == input.id }
        if let runtime = runtimes[input.id], runtime.connected || runtime.locked {
            throw ClientError("请先断开目标 Bot 再编辑运行配置。")
        }
        var profile = input
        var updated = try storage.load()
        var resetCache = false
        if let index = updated.firstIndex(where: { $0.id == profile.id }) {
            var original = updated[index]
            original.name = profile.name
            original.lastThreadID = nil
            original.lastDshSessionID = nil
            var candidate = profile
            candidate.lastThreadID = nil
            candidate.lastDshSessionID = nil
            candidate.configurationRevision = original.configurationRevision
            resetCache = original != candidate
            if resetCache, runtimes[profile.id]?.requiresRemoteStop == true {
                throw ClientError("远端 Bot 可能仍在运行，请重新连接并停止 Bot 后再修改配置。")
            }
            profile.configurationRevision = updated[index].configurationRevision + (resetCache ? 1 : 0)
            profile.lastThreadID = resetCache ? nil : updated[index].lastThreadID
            profile.lastDshSessionID = resetCache ? nil : updated[index].lastDshSessionID
            updated[index] = profile
        } else {
            profile.lastThreadID = nil
            profile.lastDshSessionID = nil
            updated.append(profile)
        }
        try storage.save(updated, clearingCaches: resetCache ? [profile.id] : [])
        saves.removeValue(forKey: profile.id)?.cancel()
        profiles = updated.filter { $0.identity.projectID == scopeProjectID }
        install(profile)
        if selectedID == nil || (!existing && !runtimes.values.contains { $0.connected || $0.locked }) { select(profile.id) }
    }

    public func removeSelected() {
        guard let id = selectedID, let runtime = runtimes[id], !runtime.connected, !runtime.locked else { return }
        if let reason = canRemove?(id) { errorMessage = reason; return }
        if runtime.requiresRemoteStop {
            errorMessage = "远端 Bot 可能仍在运行，请重新连接并停止 Bot 后再删除。"
            return
        }
        do {
            let updated = try storage.load().filter { $0.id != id }
            try storage.save(updated)
            saves.removeValue(forKey: id)?.cancel()
            observations.removeValue(forKey: id)
            runtimes.removeValue(forKey: id)
            profiles = updated.filter { $0.identity.projectID == scopeProjectID }
            selectedID = profiles.first?.id
        } catch { errorMessage = error.localizedDescription }
    }

    public func reload() throws {
        profiles = try storage.load().filter { $0.identity.projectID == scopeProjectID }
        for profile in profiles where runtimes[profile.id] == nil { install(profile) }
        if !profiles.contains(where: { $0.id == selectedID }) { selectedID = profiles.first?.id }
    }

    private func scheduleSave(_ id: UUID) {
        guard !shuttingDown else { return }
        saves[id]?.cancel()
        saves[id] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, let runtime = self.runtimes[id] else { return }
            do { try await self.persistence.save(runtime.snapshot(), id: id) }
            catch { self.errorMessage = "缓存保存失败：" + error.localizedDescription }
        }
    }

    public func flush() async {
        selectionSave?.cancel()
        for save in saves.values { save.cancel() }
        saves = [:]
        for (id, runtime) in runtimes {
            do { try await persistence.save(runtime.snapshot(), id: id) }
            catch { errorMessage = "缓存保存失败：" + error.localizedDescription }
        }
        do { try await persistence.select(selectedID) } catch { errorMessage = error.localizedDescription }
    }

    public func restoreOnline() async {
        guard !restored else { return }
        restored = true
        let ids = Array(Set(restoreIDs))
        for start in stride(from: 0, to: ids.count, by: 3) {
            let batch = ids[start..<min(start + 3, ids.count)].compactMap { runtimes[$0] }
            let tasks = batch.map { runtime in Task { @MainActor in await runtime.connect() } }
            for task in tasks { await task.value }
        }
    }

    public func shutdown() async {
        shuttingDown = true
        await flush()
        let all = Array(runtimes.values)
        let tasks = all.map { runtime in Task { @MainActor in await runtime.disconnectGracefully(force: true) } }
        for task in tasks { _ = await task.value }
    }
}
