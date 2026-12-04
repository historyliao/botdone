import Foundation
import CryptoKit

public struct BotdonedEndpoint: Decodable, Sendable {
    public var url: String
    public var token: String
    public var certificate: String
    public var version: String
    public var `protocol`: Int
    public init(url: String, token: String, certificate: String, version: String = "0.6.0", protocol: Int = 1) {
        self.url = url; self.token = token; self.certificate = certificate; self.version = version; self.protocol = `protocol`
    }
}

public actor BotdonedDeployment {
    public static let shared = BotdonedDeployment()
    private var deferred: [String: Task<Void, Never>] = [:]
    private var pending: [String: Task<SSHResult, Error>] = [:]

    func prepare(_ profile: ServerProfile, progress: @escaping @MainActor @Sendable (String) -> Void) async throws -> SSHResult {
        let key = [profile.host, profile.user, profile.port, profile.identityFile].joined(separator: "\u{0}")
        if let task = pending[key] { await progress("等待同服务器的安装检查"); return try await task.value }
        let task = Task { try await self.install(profile, progress: progress) }
        pending[key] = task
        defer { pending.removeValue(forKey: key) }
        let result = try await task.value
        if result.diagnostic.contains("upgrade deferred") { scheduleUpgrade(profile, key: key, progress: progress) }
        return result
    }

    private func scheduleUpgrade(_ profile: ServerProfile, key: String, progress: @escaping @MainActor @Sendable (String) -> Void) {
        guard deferred[key] == nil else { return }
        deferred[key] = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                do {
                    let status = try await SSHCommand.run(profile.sshArguments(command: "\"$HOME/.botdone/botdoned\" status"), timeout: 15)
                    let state = try JSONDecoder().decode(JSON.self, from: status.output)
                    if state["busy"] == .bool(false) {
                        let result = try await prepare(profile, progress: progress)
                        if !result.diagnostic.contains("upgrade deferred") { break }
                    }
                } catch { continue }
            }
            deferred.removeValue(forKey: key)
        }
    }

    public func manage(_ profile: ServerProfile, action: String) async throws -> String {
        let command: String
        switch action {
        case "status": command = "\"$HOME/.botdone/botdoned\" status"
        case "logs": command = "journalctl --user -u botdoned.service -n 60 --no-pager"
        case "restart": command = "exec 9>\"$HOME/.botdone/run/install.lock\"; flock -w 30 9 || exit; \"$HOME/.botdone/botdoned\" prepare-upgrade >/dev/null || exit; if ! systemctl --user restart botdoned.service; then \"$HOME/.botdone/botdoned\" resume >/dev/null 2>&1 || true; exit 1; fi; for attempt in $(seq 1 50); do \"$HOME/.botdone/botdoned\" status 2>/dev/null && exit 0; sleep 0.1; done; exit 1"
        default: throw ClientError("不支持的 botdoned 管理操作。")
        }
        let result = try await SSHCommand.run(profile.sshArguments(command: command), timeout: 30)
        return String(decoding: result.output, as: UTF8.self) + result.diagnostic
    }

    private func resource(_ name: String) throws -> URL {
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent("botdoned/" + name),
                          URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/daemon/" + name),
                          URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("scripts/" + name)]
        guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw ClientError("缺少 botdoned 安装资源，请重新构建或安装完整的 BotDone 应用。")
        }
        return url
    }

    private func install(_ profile: ServerProfile, progress: @escaping @MainActor @Sendable (String) -> Void) async throws -> SSHResult {
        await progress("检测远端系统与架构")
        let platform = try await SSHCommand.run(profile.sshArguments(command: "uname -s; uname -m"), timeout: 30)
        let lines = String(decoding: platform.output, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count == 2, lines[0] == "Linux" else { throw ClientError("botdoned 自动部署首版仅支持 Linux。") }
        let architecture: String
        switch lines[1] { case "x86_64", "amd64": architecture = "amd64"; case "aarch64", "arm64": architecture = "arm64"; default: throw ClientError("不支持的远端架构：" + lines[1]) }
        await progress("校验 botdoned 安装包")
        let name = "botdoned-linux-" + architecture
        let binary = try Data(contentsOf: resource(name))
        let manifest = try JSONDecoder().decode(JSON.self, from: Data(contentsOf: resource("manifest.json")))
        let digest = SHA256.hash(data: binary).map { String(format: "%02x", $0) }.joined()
        guard manifest["sha256"][name].string == digest, let version = manifest["version"].string else { throw ClientError("botdoned 安装包校验失败。") }
        await progress("检查远端版本与服务状态")
        let probe = try await SSHCommand.run(profile.sshArguments(command: "if [ -x \"$HOME/.botdone/botdoned\" ]; then sha256sum \"$HOME/.botdone/botdoned\" | cut -d ' ' -f 1; systemctl --user is-active --quiet botdoned.service && \"$HOME/.botdone/botdoned\" inspect 2>/dev/null || true; fi"), timeout: 15)
        let probeLines = String(decoding: probe.output, as: UTF8.self).split(separator: "\n", maxSplits: 1)
        let sameBinary = probeLines.first.map(String.init) == digest
        if sameBinary, probeLines.count == 2 {
            let output = Data(probeLines[1].utf8)
            if let endpoint = try? JSONDecoder().decode(BotdonedEndpoint.self, from: output), endpoint.protocol == 1 { return SSHResult(output: output, diagnostic: probe.diagnostic) }
        }
        await progress(sameBinary ? "启动已安装的 botdoned" : "上传、校验并安装 botdoned")
        let installer = try String(contentsOf: resource("install_botdoned.sh"), encoding: .utf8)
        let command = "sh -c " + ServerProfile.quote(installer) + " botdone-install " + ServerProfile.quote(digest) + " " + ServerProfile.quote(version)
        return try await SSHCommand.run(profile.sshArguments(command: command), input: sameBinary ? Data() : binary, timeout: 120)
    }
}
