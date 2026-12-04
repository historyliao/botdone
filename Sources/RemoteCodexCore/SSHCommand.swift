import Foundation
import Darwin

struct SSHResult: Sendable {
    let output: Data
    let diagnostic: String
}

actor SSHCommand {
    static func run(_ arguments: [String], input: Data = Data(), timeout: Double = 90) async throws -> SSHResult {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = arguments
            let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
            guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw ClientError("无法配置 SSH 上传管道。") }
            process.standardInput = stdin; process.standardOutput = stdout; process.standardError = stderr
            try process.run()
            let output = Task.detached { stdout.fileHandleForReading.readDataToEndOfFile() }
            let diagnostic = Task.detached { stderr.fileHandleForReading.readDataToEndOfFile() }
            let writer = Task.detached {
                defer { try? stdin.fileHandleForWriting.close() }
                try stdin.fileHandleForWriting.write(contentsOf: input)
            }
            let deadline = Task.detached {
                try? await Task.sleep(for: .seconds(timeout))
                if !Task.isCancelled && process.isRunning { process.terminate() }
            }
            process.waitUntilExit()
            deadline.cancel()
            _ = try? await writer.value
            let data = await output.value
            let errors = String(decoding: await diagnostic.value, as: UTF8.self)
            guard process.terminationStatus == 0 else { throw ClientError("SSH 管理操作失败：" + String(errors.suffix(4000))) }
            return SSHResult(output: data, diagnostic: errors)
        }.value
    }
}
