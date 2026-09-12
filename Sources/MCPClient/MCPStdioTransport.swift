import Foundation
import ToolDomain
import Utility

/// MCP transport over a locally-spawned stdio process (npx / uvx style). Speaks
/// newline-delimited JSON-RPC over the child's stdin/stdout. Responses are
/// correlated to requests by their integer `id`.
@MainActor
public final class StdioMCPTransport: MCPTransport {
    private let command: String
    private let args: [String]
    private let env: [String: String]
    private let cwd: String?

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var requestID: Int = 0
    /// In-flight requests awaiting a response, keyed by JSON-RPC id. Removing an
    /// entry is the atomic "claim" — both the reader and the timeout race to it, so
    /// whoever calls `removeValue` first owns resuming that continuation.
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]

    /// Reads block on `availableData`, so stdout / stderr / stdin each need their
    /// own serial queue — sharing one would let a blocked read starve writes.
    private let writeQueue = DispatchQueue(label: "mcp-stdio-write")
    private let readQueue = DispatchQueue(label: "mcp-stdio-read")
    private let stderrQueue = DispatchQueue(label: "mcp-stdio-stderr")
    private static let requestTimeout: TimeInterval = 30

    public init(command: String, args: [String], env: [String: String], cwd: String?) {
        self.command = command
        self.args = args
        self.env = env
        self.cwd = cwd
    }

    private func nextID() -> Int {
        requestID += 1
        return requestID
    }

    // MARK: - MCPTransport

    public func initializeSession() async throws {
        try launch()
        let payload = try await send(MCPRPC.initializeBody(id: nextID()))
        _ = try MCPRPC.extractResult(payload)
        writeNotification(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    public func listTools() async throws -> [MCPTool] {
        let payload = try await send(["jsonrpc": "2.0", "id": nextID(), "method": "tools/list"])
        let result = try MCPRPC.extractResult(payload)
        return MCPRPC.parseTools(result)
    }

    public func callTool(name: String, arguments: [String: Any]) async throws -> String {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": nextID(),
            "method": "tools/call",
            "params": ["name": name, "arguments": arguments]
        ]
        let payload = try await send(body)
        let result = try MCPRPC.extractResult(payload)
        return try MCPRPC.parseToolCallResult(result)
    }

    public func shutdown() {
        failAllPending(MCPError.noResponse)
        if let proc = process { Self.terminateInBackground(proc) }
        process = nil
        stdinHandle = nil
    }

    public func terminateSync(timeout: TimeInterval) {
        failAllPending(MCPError.noResponse)
        if let proc = process { Self.terminateSync(proc, timeout: timeout) }
        process = nil
        stdinHandle = nil
    }

    private nonisolated static func terminateInBackground(_ proc: Process) {
        let pid = proc.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            guard proc.isRunning else { return }
            proc.terminate()
            var countdown = 50
            while proc.isRunning, countdown > 0 {
                Thread.sleep(forTimeInterval: 0.1)
                countdown -= 1
            }
            if proc.isRunning { kill(pid, SIGKILL) }
        }
    }

    private nonisolated static func terminateSync(_ proc: Process, timeout: TimeInterval) {
        let pid = proc.processIdentifier
        guard proc.isRunning else { return }
        proc.terminate()
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning { kill(pid, SIGKILL) }
    }

    // MARK: - Process

    private func launch() throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Run through a login shell so PATH (npx/uvx etc.) resolves. `exec` replaces
        // the shell with the MCP process so signals reach it directly.
        let cmdLine = "exec " + ([command] + args).map(Self.shellQuote).joined(separator: " ")
        proc.arguments = ["-lc", cmdLine]

        var environment = ProcessInfo.processInfo.environment
        for (key, value) in env {
            environment[key] = value
        }
        proc.environment = environment

        if let cwd, !cwd.isEmpty {
            proc.currentDirectoryURL = URL(fileURLWithPath: PathResolver.expandTilde(cwd))
        }

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.failAllPending(MCPError.noResponse)
            }
        }

        try proc.run()
        process = proc
        stdinHandle = inPipe.fileHandleForWriting
        startReader(outPipe.fileHandleForReading)
        drain(errPipe.fileHandleForReading)
    }

    // MARK: - I/O

    /// Send a request and await its response, correlated by `id`. A timeout guards
    /// against a server that never replies, so chat can't hang indefinitely.
    private func send(_ body: [String: Any]) async throws -> [String: Any] {
        let id = (body["id"] as? Int) ?? nextID()
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            write(data)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.requestTimeout * 1_000_000_000))
                guard let self else { return }
                if let cont = self.pending.removeValue(forKey: id) {
                    cont.resume(throwing: MCPError.noResponse)
                }
            }
        }
    }

    private func writeNotification(_ body: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return }
        write(data)
    }

    private func write(_ data: Data) {
        guard let handle = stdinHandle else { return }
        let payload = data + Data([0x0A]) // newline framing
        writeQueue.async {
            try? handle.write(contentsOf: payload)
        }
    }

    private func handleLine(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        // Only responses carry an integer id; ignore server-initiated notifications.
        guard let id = obj["id"] as? Int else { return }
        if let cont = pending.removeValue(forKey: id) {
            cont.resume(returning: obj)
        }
    }

    private func failAllPending(_ error: Error) {
        let conts = pending
        pending.removeAll()
        for (_, cont) in conts {
            cont.resume(throwing: error)
        }
    }

    /// Background loop that accumulates stdout bytes and dispatches each complete
    /// newline-delimited JSON message back to the main actor.
    private nonisolated func startReader(_ handle: FileHandle) {
        readQueue.async { [weak self] in
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nlIndex = buffer.firstIndex(of: 0x0A) {
                    let line = buffer.subdata(in: buffer.startIndex ..< nlIndex)
                    buffer.removeSubrange(buffer.startIndex ... nlIndex)
                    if line.isEmpty { continue }
                    Task { @MainActor [weak self] in
                        self?.handleLine(line)
                    }
                }
            }
        }
    }

    /// Continuously drain stderr so a chatty server can't block on a full pipe.
    private nonisolated func drain(_ handle: FileHandle) {
        stderrQueue.async {
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
            }
        }
    }

    /// Minimal POSIX single-quote escaping for building the `zsh -lc` command line.
    private nonisolated static func shellQuote(_ value: String) -> String {
        if value.isEmpty { return "''" }
        // Safe unquoted characters; otherwise wrap in single quotes (escaping any
        // embedded single quote via the '\'' idiom).
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_./:@=")
        if value.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
