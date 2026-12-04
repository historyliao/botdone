import Foundation
import CSQLite
import Darwin

public struct ProfileStorage: Sendable {
    public let url: URL
    private let legacyURL: URL
    private static let columns = "id, position, name, host, user, port, identity_file, codex_path, directory, backend, dsh_path, dsh_profile, last_thread_id, last_dsh_session_id, persistent, supervisor_path, configuration_revision, metadata, daemon_url"

    public init(url: URL? = nil, legacyURL: URL? = nil) {
        self.url = url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RemoteCodex/bots.sqlite")
        self.legacyURL = legacyURL ?? self.url.deletingLastPathComponent().appendingPathComponent("servers.json")
    }

    public func load() throws -> [ServerProfile] {
        try withDatabase { try readProfiles($0) }
    }

    private func readProfiles(_ db: OpaquePointer) throws -> [ServerProfile] {
        let statement = try prepare("SELECT \(Self.columns) FROM bots ORDER BY position", db)
        defer { sqlite3_finalize(statement) }
        var profiles: [ServerProfile] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return profiles }
            guard result == SQLITE_ROW else { throw failure(db) }
            func value(_ column: Int32) -> String? {
                guard let text = sqlite3_column_text(statement, column) else { return nil }
                return String(cString: text)
            }
            guard let id = value(0).flatMap(UUID.init(uuidString:)),
                  let backend = value(9).flatMap(AgentKind.init(rawValue:)) else {
                throw ClientError("Bot 数据库中的身份或引擎类型无效。")
            }
            var profile = ServerProfile()
            profile.id = id
            profile.name = value(2) ?? ""
            profile.host = value(3) ?? ""
            profile.user = value(4) ?? ""
            profile.port = value(5) ?? ""
            profile.identityFile = value(6) ?? ""
            profile.codexPath = value(7) ?? ""
            profile.directory = value(8) ?? ""
            profile.backend = backend
            profile.dshPath = value(10) ?? ""
            profile.dshProfile = value(11) ?? ""
            profile.lastThreadID = value(12)
            profile.lastDshSessionID = value(13)
            profile.configurationRevision = Int(value(16) ?? "1") ?? 1
            profile.supervisorPath = "~/.botdone/botdoned"
            profile.daemonURL = value(18) ?? ""
            if let metadata = value(17) {
                profile.identity = try JSONDecoder().decode(MemberIdentity.self, from: Data(metadata.utf8))
            }
            profiles.append(profile)
        }
    }

    public func save(_ profiles: [ServerProfile], clearingCaches ids: [UUID] = []) throws {
        try withDatabase { db in
            try replace(profiles, db)
            for id in ids { try write("DELETE FROM runtime_cache WHERE bot_id = ?", [id.uuidString], db) }
        }
    }

    public func updateRecentSession(_ profile: ServerProfile) throws {
        try withDatabase { db in
            let statement = try prepare("UPDATE bots SET last_thread_id = ?, last_dsh_session_id = ? WHERE id = ?", db)
            defer { sqlite3_finalize(statement) }
            for (index, value) in [profile.lastThreadID, profile.lastDshSessionID, profile.id.uuidString].enumerated() {
                let result = value.map { value in value.withCString {
                    sqlite3_bind_text(statement, Int32(index + 1), $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                } } ?? sqlite3_bind_null(statement, Int32(index + 1))
                guard result == SQLITE_OK else { throw failure(db) }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
        }
    }

    private func withDatabase<T>(_ action: (OpaquePointer) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = Darwin.open(url.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        if descriptor >= 0 { Darwin.close(descriptor) }
        else if errno != EEXIST { throw ClientError("无法创建 Bot 数据库。") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var connection: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard let db = connection else { throw ClientError("无法打开 Bot 数据库。") }
        defer { sqlite3_close(db) }
        guard result == SQLITE_OK else { throw failure(db) }
        sqlite3_busy_timeout(db, 5000)
        try execute("PRAGMA foreign_keys = ON", db)
        let schema = try prepare("PRAGMA user_version", db)
        let schemaResult = sqlite3_step(schema)
        let oldVersion = sqlite3_column_int(schema, 0)
        sqlite3_finalize(schema)
        guard schemaResult == SQLITE_ROW else { throw failure(db) }
        if (1..<6).contains(oldVersion) { try backup(db, version: oldVersion) }
        try execute("BEGIN IMMEDIATE", db)
        do {
            let versionStatement = try prepare("PRAGMA user_version", db)
            let version: Int32
            do {
                defer { sqlite3_finalize(versionStatement) }
                guard sqlite3_step(versionStatement) == SQLITE_ROW else { throw failure(db) }
                version = sqlite3_column_int(versionStatement, 0)
            }
            guard version <= 6 else { throw ClientError("Bot 数据库由更新版本的程序创建，请升级 bots。") }
            if version == 0 {
                try execute("""
                    CREATE TABLE bots (
                        id TEXT PRIMARY KEY NOT NULL,
                        position INTEGER NOT NULL UNIQUE,
                        name TEXT NOT NULL, host TEXT NOT NULL, user TEXT NOT NULL, port TEXT NOT NULL,
                        identity_file TEXT NOT NULL, codex_path TEXT NOT NULL, directory TEXT NOT NULL,
                        backend TEXT NOT NULL CHECK (backend IN ('codex', 'dsh')),
                        dsh_path TEXT NOT NULL, dsh_profile TEXT NOT NULL,
                        last_thread_id TEXT, last_dsh_session_id TEXT
                    )
                    """, db)
                try execute("PRAGMA user_version = 1", db)
            }
            if version < 2 {
                try execute("CREATE TABLE runtime_cache (bot_id TEXT PRIMARY KEY REFERENCES bots(id) ON DELETE CASCADE, payload TEXT NOT NULL)", db)
                try execute("CREATE TABLE app_state (key TEXT PRIMARY KEY, value TEXT NOT NULL)", db)
                try execute("PRAGMA user_version = 2", db)
            }
            if version < 3 {
                try execute("ALTER TABLE bots ADD COLUMN persistent INTEGER NOT NULL DEFAULT 0", db)
                try execute("ALTER TABLE bots ADD COLUMN supervisor_path TEXT NOT NULL DEFAULT '~/.local/lib/bots/bots_supervisor.py'", db)
                try execute("ALTER TABLE bots ADD COLUMN configuration_revision INTEGER NOT NULL DEFAULT 1", db)
                try execute("PRAGMA user_version = 3", db)
            }
            if version < 4 {
                try execute("ALTER TABLE bots ADD COLUMN metadata TEXT NOT NULL DEFAULT '{\"role\":\"worker\",\"specialty\":\"\",\"instructions\":\"\"}'", db)
                try execute("CREATE TABLE project_records (id TEXT PRIMARY KEY, payload TEXT NOT NULL)", db)
                try execute("PRAGMA user_version = 4", db)
            }
            if version < 5 {
                try execute("UPDATE bots SET persistent = 1", db)
                try execute("PRAGMA user_version = 5", db)
            }
            if version < 6 {
                try execute("ALTER TABLE bots ADD COLUMN daemon_url TEXT NOT NULL DEFAULT ''", db)
                try execute("UPDATE bots SET supervisor_path = '~/.botdone/botdoned'", db)
                try execute("PRAGMA user_version = 6", db)
            }
            if version == 0, FileManager.default.fileExists(atPath: legacyURL.path) {
                let profiles = try JSONDecoder().decode([ServerProfile].self, from: Data(contentsOf: legacyURL))
                try replace(profiles, db)
            }
            let value = try action(db)
            try execute("COMMIT", db)
            return value
        } catch {
            try? execute("ROLLBACK", db)
            throw error
        }
    }

    private func replace(_ profiles: [ServerProfile], _ db: OpaquePointer) throws {
        let ids = Set(profiles.map { $0.id.uuidString })
        guard ids.count == profiles.count else { throw ClientError("Bot ID 重复，保存已取消。") }
        let existing = try prepare("SELECT id FROM bots", db)
        var removed: [String] = []
        while sqlite3_step(existing) == SQLITE_ROW {
            if let text = sqlite3_column_text(existing, 0) {
                let id = String(cString: text)
                if !ids.contains(id) { removed.append(id) }
            }
        }
        sqlite3_finalize(existing)
        for id in removed { try write("DELETE FROM bots WHERE id = ?", [id], db) }
        try execute("UPDATE bots SET position = -position - 1", db)
        let statement = try prepare("INSERT INTO bots (\(Self.columns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET position=excluded.position, name=excluded.name, host=excluded.host, user=excluded.user, port=excluded.port, identity_file=excluded.identity_file, codex_path=excluded.codex_path, directory=excluded.directory, backend=excluded.backend, dsh_path=excluded.dsh_path, dsh_profile=excluded.dsh_profile, last_thread_id=excluded.last_thread_id, last_dsh_session_id=excluded.last_dsh_session_id, persistent=excluded.persistent, supervisor_path=excluded.supervisor_path, configuration_revision=excluded.configuration_revision, metadata=excluded.metadata, daemon_url=excluded.daemon_url", db)
        defer { sqlite3_finalize(statement) }
        for (position, profile) in profiles.enumerated() {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            let values: [String?] = [profile.id.uuidString, String(position), profile.name, profile.host,
                profile.user, profile.port, profile.identityFile, profile.codexPath, profile.directory,
                profile.backend.rawValue, profile.dshPath, profile.dshProfile, profile.lastThreadID, profile.lastDshSessionID, "1", profile.supervisorPath, String(profile.configurationRevision), String(decoding: try JSONEncoder().encode(profile.identity), as: UTF8.self), profile.daemonURL]
            for (index, value) in values.enumerated() {
                let result: Int32
                if let value {
                    result = value.withCString { sqlite3_bind_text(statement, Int32(index + 1), $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                } else { result = sqlite3_bind_null(statement, Int32(index + 1)) }
                guard result == SQLITE_OK else { throw failure(db) }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
        }
    }

    public func loadProjects() throws -> [Project] {
        try withDatabase { db in
            let statement = try prepare("SELECT payload FROM project_records ORDER BY rowid", db)
            defer { sqlite3_finalize(statement) }
            var projects: [Project] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { return projects }
                guard result == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { throw failure(db) }
                projects.append(try JSONDecoder().decode(Project.self, from: Data(String(cString: text).utf8)))
            }
        }
    }

    public func saveProject(_ project: Project, adding profiles: [ServerProfile] = []) throws {
        try withDatabase { db in
            if !profiles.isEmpty {
                var all = try readProfiles(db)
                guard !profiles.contains(where: { p in all.contains { $0.id == p.id } }) else { throw ClientError("项目运行身份重复。") }
                all.append(contentsOf: profiles)
                try replace(all, db)
            }
            let payload = String(decoding: try JSONEncoder().encode(project), as: UTF8.self)
            try write("INSERT INTO project_records(id,payload) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload", [project.id.uuidString, payload], db)
        }
    }

    public func saveSnapshot(_ snapshot: RuntimeSnapshot, botID: UUID) throws {
        let payload = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        try withDatabase { db in
            if let revision = snapshot.configurationRevision {
                let statement = try prepare("SELECT 1 FROM bots WHERE id = ? AND configuration_revision = ?", db)
                defer { sqlite3_finalize(statement) }
                try bind([botID.uuidString, String(revision)], statement, db)
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { return }
                guard result == SQLITE_ROW else { throw failure(db) }
            }
            try write("INSERT INTO runtime_cache(bot_id, payload) VALUES (?, ?) ON CONFLICT(bot_id) DO UPDATE SET payload=excluded.payload", [botID.uuidString, payload], db)
        }
    }

    public func loadSnapshot(_ botID: UUID) throws -> RuntimeSnapshot? {
        try withDatabase { db in
            let statement = try prepare("SELECT payload FROM runtime_cache WHERE bot_id = ?", db)
            defer { sqlite3_finalize(statement) }
            try bind([botID.uuidString], statement, db)
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return nil }
            guard result == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { throw failure(db) }
            return try JSONDecoder().decode(RuntimeSnapshot.self, from: Data(String(cString: value).utf8))
        }
    }

    public func saveSelection(_ id: UUID?, scope: UUID? = nil) throws {
        let key = scope.map { "selected_project_" + $0.uuidString } ?? "selected_bot"
        try withDatabase { db in
            try write("INSERT INTO app_state(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [key, id?.uuidString ?? ""], db)
        }
    }

    public func loadSelection(scope: UUID? = nil) throws -> UUID? {
        let key = scope.map { "selected_project_" + $0.uuidString } ?? "selected_bot"
        return try withDatabase { db in
            let statement = try prepare("SELECT value FROM app_state WHERE key = ?", db)
            defer { sqlite3_finalize(statement) }
            try bind([key], statement, db)
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return nil }
            guard result == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { throw failure(db) }
            return UUID(uuidString: String(cString: value))
        }
    }

    private func backup(_ db: OpaquePointer, version: Int32) throws {
        let path = url.path + ".v\(version)-backup"
        if FileManager.default.fileExists(atPath: path) { return }
        var destination: OpaquePointer?
        guard sqlite3_open(path, &destination) == SQLITE_OK, let destination else {
            if let destination { sqlite3_close(destination) }
            throw ClientError("无法备份 Bot 数据库。")
        }
        defer { sqlite3_close(destination) }
        guard let copy = sqlite3_backup_init(destination, "main", db, "main") else { throw failure(destination) }
        let result = sqlite3_backup_step(copy, -1)
        let finish = sqlite3_backup_finish(copy)
        guard result == SQLITE_DONE, finish == SQLITE_OK else { throw failure(destination) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    private func bind(_ values: [String], _ statement: OpaquePointer, _ db: OpaquePointer) throws {
        for (index, value) in values.enumerated() {
            let result = value.withCString { sqlite3_bind_text(statement, Int32(index + 1), $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            guard result == SQLITE_OK else { throw failure(db) }
        }
    }

    private func write(_ sql: String, _ values: [String], _ db: OpaquePointer) throws {
        let statement = try prepare(sql, db)
        defer { sqlite3_finalize(statement) }
        try bind(values, statement, db)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
    }

    private func prepare(_ sql: String, _ db: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure(db)
        }
        return statement
    }

    private func execute(_ sql: String, _ db: OpaquePointer) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure(db) }
    }

    private func failure(_ db: OpaquePointer) -> ClientError {
        ClientError("Bot 数据库存储失败：" + String(cString: sqlite3_errmsg(db)))
    }
}
