import Foundation

public enum AgentKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case codex, dsh
    public var id: String { rawValue }
    public var title: String { self == .codex ? "Codex" : "DeepSeek Harness" }
    public var badge: String { self == .codex ? "CODEX" : "DSH · ACP" }
    public var symbol: String { self == .codex ? "terminal" : "sparkles" }
}

public struct ServerProfile: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name = "新 Bot"
    public var host = ""
    public var user = ""
    public var port = ""
    public var identityFile = ""
    public var codexPath = "codex"
    public var directory = ""
    public var backend: AgentKind = .codex
    public var dshPath = "dsh"
    public var dshProfile = "acp"
    public var lastDshSessionID: String?
    public var lastThreadID: String?
    public var executablePath: String {
        get { backend == .codex ? codexPath : dshPath }
        set { if backend == .codex { codexPath = newValue } else { dshPath = newValue } }
    }
    public var recentSessionID: String? {
        get { backend == .codex ? lastThreadID : lastDshSessionID }
        set { if backend == .codex { lastThreadID = newValue } else { lastDshSessionID = newValue } }
    }
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case id, name, host, user, port, identityFile, codexPath, directory, lastThreadID
        case backend, dshPath, dshProfile, lastDshSessionID
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        host = try values.decode(String.self, forKey: .host)
        user = try values.decode(String.self, forKey: .user)
        port = try values.decode(String.self, forKey: .port)
        identityFile = try values.decode(String.self, forKey: .identityFile)
        codexPath = try values.decode(String.self, forKey: .codexPath)
        directory = try values.decode(String.self, forKey: .directory)
        lastThreadID = try values.decodeIfPresent(String.self, forKey: .lastThreadID)
        backend = try values.decodeIfPresent(AgentKind.self, forKey: .backend) ?? .codex
        dshPath = try values.decodeIfPresent(String.self, forKey: .dshPath) ?? "dsh"
        dshProfile = try values.decodeIfPresent(String.self, forKey: .dshProfile) ?? "acp"
        lastDshSessionID = try values.decodeIfPresent(String.self, forKey: .lastDshSessionID)
    }

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw ClientError("请填写 Bot 名称。") }
        guard host.range(of: #"^[A-Za-z0-9\[][A-Za-z0-9_.:\[\]%-]*$"#, options: .regularExpression) != nil else {
            throw ClientError("主机应为 SSH 别名、IP 或域名；用户名请单独填写。")
        }
        guard user.isEmpty || user.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil else {
            throw ClientError("SSH 用户名格式不正确。")
        }
        if !port.isEmpty {
            guard let p = Int(port), (1...65535).contains(p) else { throw ClientError("端口必须为 1–65535。") }
        }
        guard directory.hasPrefix("/"), !directory.contains("\0"), !directory.contains("\n"),
              !executablePath.isEmpty, !executablePath.contains("\0"), !executablePath.contains("\n"),
              !identityFile.contains("\0"), !identityFile.contains("\n") else {
            throw ClientError("工作目录需为远端绝对路径，路径不能包含换行或空字符。")
        }
        guard executablePath.hasPrefix("/") || !executablePath.contains("/") else {
            throw ClientError("Agent 路径需为绝对路径或 PATH 中的命令名。")
        }
        if backend == .dsh {
            guard dshProfile.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil else {
                throw ClientError("DSH profile 只能包含字母、数字、下划线、点和短横线。")
            }
        }
    }

    public static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    public func sshArguments() throws -> [String] {
        try validate()
        var args = ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                    "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3"]
        if !user.isEmpty { args += ["-l", user] }
        if !port.isEmpty { args += ["-p", port] }
        if !identityFile.isEmpty { args += ["-i", (identityFile as NSString).expandingTildeInPath] }
        let environment = executablePath.hasPrefix("/")
            ? "export PATH=" + Self.quote((executablePath as NSString).deletingLastPathComponent) + ":\"$PATH\" && "
            : ""
        let arguments = backend == .codex ? "app-server --listen stdio://" : "--profile " + Self.quote(dshProfile)
        let command = environment + "cd " + Self.quote(directory) + " && exec " + Self.quote(executablePath) + " " + arguments
        return args + ["--", host, command]
    }
}

public struct ProfileStorage: Sendable {
    public let url: URL
    public init(url: URL? = nil) {
        self.url = url ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RemoteCodex/servers.json")
    }
    public func load() throws -> [ServerProfile] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([ServerProfile].self, from: Data(contentsOf: url))
    }
    public func save(_ profiles: [ServerProfile]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(profiles).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
