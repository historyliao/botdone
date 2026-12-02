import Foundation

public struct ServerProfile: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name = "远程服务器"
    public var host = ""
    public var user = ""
    public var port = ""
    public var identityFile = ""
    public var codexPath = "codex"
    public var directory = ""
    public var lastThreadID: String?
    public init() {}

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw ClientError("请填写连接名称。") }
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
              !codexPath.isEmpty, !codexPath.contains("\0"), !codexPath.contains("\n"),
              !identityFile.contains("\0"), !identityFile.contains("\n") else {
            throw ClientError("工作目录需为远端绝对路径，路径不能包含换行或空字符。")
        }
        guard codexPath.hasPrefix("/") || !codexPath.contains("/") else {
            throw ClientError("Codex 路径需为绝对路径或 PATH 中的命令名。")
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
        let environment = codexPath.hasPrefix("/")
            ? "export PATH=" + Self.quote((codexPath as NSString).deletingLastPathComponent) + ":\"$PATH\" && "
            : ""
        let command = environment + "cd " + Self.quote(directory) + " && exec " + Self.quote(codexPath) + " app-server --listen stdio://"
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
