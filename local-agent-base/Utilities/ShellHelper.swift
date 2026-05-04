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
    struct ShellResult {
        let exitCode: Int32
        let output: String
    }

    static func run(
        executable: String,
        arguments: [String],
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        standardInput: Data? = nil,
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

            // Feed stdin via an in-memory pipe when the caller wants to pass
            // body text without dropping it on disk. `gh pr create --body-file -`
            // is the primary user — keeps PR descriptions out of /tmp.
            let stdinPipe: Pipe?
            if standardInput != nil {
                let p = Pipe()
                process.standardInput = p
                stdinPipe = p
            } else {
                stdinPipe = nil
            }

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
                if let data = standardInput, let stdinPipe {
                    // macOS のパイプバッファ (16〜64KB) を超える入力で
                    // 同期 write すると子プロセスが読み切るまでブロックする。
                    // 親側が calling thread (Swift 協調プール) を占有する間に
                    // 子側 stdout/stderr の readabilityHandler は別キューで動くので
                    // 即時 deadlock にはならないが、Task pool を 1 本詰める価値は
                    // ないので background queue に追い出す。close まで含めて全部
                    // queue 内で完結させる (close を本来の親 Task 側でやると
                    // write が遅れた場合に競合する)。
                    let handle = stdinPipe.fileHandleForWriting
                    DispatchQueue.global(qos: .utility).async {
                        try? handle.write(contentsOf: data)
                        try? handle.close()
                    }
                }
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
