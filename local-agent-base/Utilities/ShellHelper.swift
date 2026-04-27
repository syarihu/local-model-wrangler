import Foundation

final class OutputBuffer: @unchecked Sendable {
    private var buffer = ""
    private let lock = NSLock()

    func append(_ text: String) {
        lock.lock()
        buffer += text
        lock.unlock()
    }

    var value: String {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }
}

enum ShellHelper {
    struct ShellResult: Sendable {
        let exitCode: Int32
        let output: String
    }

    static func run(
        executable: String,
        arguments: [String],
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> ShellResult {
        let outputBuffer = OutputBuffer()

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments

            if let workDir = workingDirectory {
                process.currentDirectoryURL = workDir
            }

            if let env = environment {
                var merged = ProcessInfo.processInfo.environment
                for (key, value) in env {
                    merged[key] = value
                }
                process.environment = merged
            }

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                outputBuffer.append(text)
                onOutput?(text)
            }

            process.terminationHandler = { proc in
                pipe.fileHandleForReading.readabilityHandler = nil
                let remaining = pipe.fileHandleForReading.readDataToEndOfFile()
                if let text = String(data: remaining, encoding: .utf8), !text.isEmpty {
                    outputBuffer.append(text)
                    onOutput?(text)
                }

                continuation.resume(returning: ShellResult(
                    exitCode: proc.terminationStatus,
                    output: outputBuffer.value
                ))
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    static func runShell(
        command: String,
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> ShellResult {
        try await run(
            executable: "/bin/zsh",
            arguments: ["-l", "-c", command],
            workingDirectory: workingDirectory,
            environment: environment,
            onOutput: onOutput
        )
    }
}
