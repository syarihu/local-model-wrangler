import Foundation

/// Utility to execute external processes with timeout, cancellation, and output capturing.
public enum ProcessRunner {
    public enum ProcessError: Error, LocalizedError, Sendable {
        case executionFailed(command: [String], exitCode: Int32, output: String)
        case timedOut(command: [String], limit: TimeInterval)

        public var errorDescription: String? {
            switch self {
            case let .executionFailed(command, exitCode, output):
                return "Command '\(command.joined(separator: " "))' failed with exit code \(exitCode): \(output)"
            case let .timedOut(command, limit):
                return "Command '\(command.joined(separator: " "))' timed out after \(limit) seconds"
            }
        }
    }

    /// Executes a command and captures its standard output.
    ///
    /// - Parameters:
    ///   - cmd: The command and its arguments.
    ///   - cwd: Working directory, or nil to inherit.
    ///   - timeout: Optional timeout in seconds.
    /// - Returns: `(ok, output)` tuple where `ok` is true if exit code is 0.
    public static func capture(
        _ cmd: [String],
        cwd: String? = nil,
        timeout: TimeInterval? = nil
    ) -> (ok: Bool, output: String) {
        guard let timeout else { return inlineCapture(cmd, cwd: cwd) }
        return boundedCapture(cmd, cwd: cwd, limit: timeout)
    }

    /// Executes a command and returns the trimmed output on success, or throws `ProcessError`.
    @discardableResult
    public static func run(
        _ cmd: [String],
        cwd: String? = nil,
        timeout: TimeInterval? = nil
    ) throws -> String {
        let (ok, output) = capture(cmd, cwd: cwd, timeout: timeout)
        guard ok else {
            throw ProcessError.executionFailed(command: cmd, exitCode: 1, output: output)
        }
        return output
    }

    /// Executes a command without a timeout.
    private static func inlineCapture(
        _ cmd: [String],
        cwd: String?
    ) -> (ok: Bool, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = cmd
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return (false, "") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        waitForExit(process)
        return (process.terminationStatus == 0, text(from: data))
    }

    /// Executes a command with a strict timeout using a temporary file sink to prevent pipe deadlock.
    private static func boundedCapture(
        _ cmd: [String],
        cwd: String?,
        limit: TimeInterval
    ) -> (ok: Bool, output: String) {
        var template = Array((NSTemporaryDirectory() as NSString)
            .appendingPathComponent("proc-capture-XXXXXX").utf8CString)
        let descriptor = mkstemp(&template)
        guard descriptor >= 0 else { return (false, "") }
        let sinkPath = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let sink = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        defer {
            try? sink.close()
            unlink(sinkPath)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = cmd
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.standardOutput = sink
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return (false, "") }

        if !waitForExit(process, within: limit) {
            process.terminate()
            guard waitForExit(process, within: grace) else { return (false, "") }
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: sinkPath)) else {
            return (false, "")
        }
        return (process.terminationStatus == 0, text(from: data))
    }

    private static func waitForExit(_ process: Process, within limit: TimeInterval) -> Bool {
        let deadline = DispatchTime.now() + limit
        while process.isRunning {
            if DispatchTime.now() >= deadline { return false }
            usleep(pollInterval)
        }
        return true
    }

    private static func waitForExit(_ process: Process) {
        while process.isRunning {
            usleep(inlinePollInterval)
        }
    }

    private static let grace: TimeInterval = 2
    private static let pollInterval: UInt32 = 20000
    private static let inlinePollInterval: UInt32 = 500

    private static func text(from data: Data) -> String {
        String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Runs a process without intercepting output, returning only the exit status code.
    @discardableResult
    public static func inherit(_ cmd: [String], cwd: String? = nil) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = cmd
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        do { try process.run() } catch { return 127 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
