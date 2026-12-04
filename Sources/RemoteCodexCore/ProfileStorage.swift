import Foundation
import CSQLite
import Darwin

public struct ProfileStorage: Sendable {
    public let url: URL
    private let legacyURL: URL
    private static let columns = "id, position, name, host, user, port, identity_file, codex_path, directory, backend, dsh_path, dsh_profile, last_thread_id, last_dsh_session_id"

    public init(url: URL? = nil, legacyURL: URL? = nil) {
        self.url = url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RemoteCodex/bots.sqlite")
        self.legacyURL = legacyURL ?? self.url.deletingLastPathComponent().appendingPathComponent("servers.json")
    }

    public func load() throws -> [ServerProfile] {
        try withDatabase { db in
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
                profiles.append(profile)
            }
        }
    }

    public func save(_ profiles: [ServerProfile]) throws {
        try withDatabase { db in try replace(profiles, db) }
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
        try execute("BEGIN IMMEDIATE", db)
        do {
            let versionStatement = try prepare("PRAGMA user_version", db)
            let version: Int32
            do {
                defer { sqlite3_finalize(versionStatement) }
                guard sqlite3_step(versionStatement) == SQLITE_ROW else { throw failure(db) }
                version = sqlite3_column_int(versionStatement, 0)
            }
            guard version <= 1 else { throw ClientError("Bot 数据库由更新版本的程序创建，请升级 bots。") }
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
                if FileManager.default.fileExists(atPath: legacyURL.path) {
                    let profiles = try JSONDecoder().decode([ServerProfile].self, from: Data(contentsOf: legacyURL))
                    try replace(profiles, db)
                }
                try execute("PRAGMA user_version = 1", db)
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
        try execute("DELETE FROM bots", db)
        let statement = try prepare("INSERT INTO bots (\(Self.columns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", db)
        defer { sqlite3_finalize(statement) }
        for (position, profile) in profiles.enumerated() {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            let values: [String?] = [profile.id.uuidString, String(position), profile.name, profile.host,
                profile.user, profile.port, profile.identityFile, profile.codexPath, profile.directory,
                profile.backend.rawValue, profile.dshPath, profile.dshProfile, profile.lastThreadID, profile.lastDshSessionID]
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
