import Foundation
import Model
@testable import ServerManagement
import Testing

@Suite("Server exit")
struct ServerExitTests {
    @Test("Only a server that was running ends up stopped")
    func exitStatus() {
        for status in [ServerStatus.starting, .running, .error] {
            let outcome = ServerExit.outcome(status: status, exited: .server, signaled: false, code: 1, stopsPartner: false)
            #expect(outcome.status == (status == .running ? .stopped : .error))
        }
    }

    @Test("The exit message names the process, the cause and what else stops")
    func exitMessage() {
        func message(_ role: ServerExit.Role, signaled: Bool = false, stopsPartner: Bool = true) -> String {
            ServerExit.outcome(status: .running, exited: role, signaled: signaled, code: 9, stopsPartner: stopsPartner).message
        }
        #expect(message(.proxy) == "[server] proxy exited with code 9; stopping the model backend")
        #expect(message(.backend, signaled: true) == "[server] model backend was killed by signal 9; stopping the proxy")
        #expect(message(.backend, stopsPartner: false) == "[server] model backend exited with code 9")
        #expect(message(.server) == "[server] server exited with code 9")
    }
}

/// Runs only throwaway processes of its own, never a real server.
@Suite("Server process exit", .serialized)
@MainActor
struct ServerProcessExitTests {
    /// Never restored: an exit handled after a test ends still writes to the log.
    private static let baseDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ServerProcessExitTests-\(UUID().uuidString)", isDirectory: true)

    private let manager: ProcessManager

    init() {
        let directory = Self.baseDirectory
        ProcessManager.baseDirectoryURLProvider = { directory }
        manager = ProcessManager()
    }

    private func process(_ path: String, _ arguments: [String]) -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        return proc
    }

    private func sleeper() -> Process {
        process("/bin/sleep", ["30"])
    }

    private func failing() -> Process {
        process("/bin/sh", ["-c", "exit 3"])
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try #require(condition())
    }

    private var log: String {
        manager.logBuffer.flush()
        return manager.logBuffer.logLines.joined(separator: "\n")
    }

    private func cleanUp(_ processes: Process...) {
        for proc in processes where proc.isRunning {
            proc.terminate()
        }
    }

    @Test("A proxy exit takes the backend down")
    func proxyExits() async throws {
        let proxy = failing()
        let backend = sleeper()
        defer { cleanUp(proxy, backend) }
        try manager.runStandIns(process: proxy, backend: backend, status: .running)

        try await waitUntil { manager.status == .stopped && !backend.isRunning }
        #expect(manager.canChangeSettings)
        #expect(!manager.hasProcess)
        #expect(log.contains("proxy exited with code 3; stopping the model backend"))
    }

    @Test("A backend exit takes the proxy down")
    func backendExits() async throws {
        let proxy = sleeper()
        let backend = failing()
        defer { cleanUp(proxy, backend) }
        try manager.runStandIns(process: proxy, backend: backend, status: .running)

        try await waitUntil { manager.status == .stopped && !proxy.isRunning }
        #expect(!manager.hasProcess)
        #expect(log.contains("model backend exited with code 3; stopping the proxy"))
    }

    @Test("Shutdown output of the stopped process stays out of the log tail")
    func partnerShutdownOutput() async throws {
        let directory = Self.baseDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let trapped = directory.appendingPathComponent("trapped-\(UUID().uuidString)").path

        // The backend waits for the proxy's trap before it exits.
        let proxy = process("/bin/sh", ["-c", """
        sleep 30 & child=$!
        trap 'for i in 1 2 3 4 5; do echo "shutdown line $i"; done; kill $child; exit 0' TERM
        : > "$0"
        wait $child
        """, trapped])
        let backend = process("/bin/sh", ["-c", """
        i=0
        while [ ! -e "$0" ] && [ $i -lt 500 ]; do sleep 0.02; i=$((i + 1)); done
        echo "the reason it crashed"
        exit 3
        """, trapped])
        defer { cleanUp(proxy, backend) }
        try manager.runStandIns(process: proxy, backend: backend, status: .running)

        var file: String {
            (try? String(contentsOf: manager.serverLogFileURL, encoding: .utf8)) ?? ""
        }
        try await waitUntil {
            log.contains("the reason it crashed")
                && file.contains("the reason it crashed")
                && file.contains("shutdown line 5")
        }
        #expect(!log.contains("shutdown line"))
    }

    @Test("An exit while starting is an error")
    func exitWhileStarting() async throws {
        let server = failing()
        defer { cleanUp(server) }
        try manager.runStandIns(process: server, status: .starting)

        try await waitUntil { manager.status == .error }
        #expect(manager.canChangeSettings)
        #expect(log.contains("server exited with code 3"))
    }

    @Test("A killed server that was running is stopped")
    func exitWhileRunning() async throws {
        let server = sleeper()
        defer { cleanUp(server) }
        try manager.runStandIns(process: server, status: .running)
        server.terminate()

        try await waitUntil { manager.status == .stopped }
        #expect(!manager.hasProcess)
        #expect(log.contains("server was killed by signal 15"))
    }

    /// A server that exits once `gate` exists, printing `lines` lines after it is gone.
    private func gatedServer(gate: String, lines: Int) -> Process {
        process("/bin/sh", ["-c", """
        i=0
        while [ ! -e "$0" ] && [ $i -lt 500 ]; do sleep 0.02; i=$((i + 1)); done
        (sleep 0.05; i=0; while [ $i -lt "$1" ]; do echo "late line $i"; i=$((i + 1)); done) &
        exit 3
        """, gate, String(lines)])
    }

    private func failureText(_ outcome: ServerStartOutcome) throws -> String {
        guard case let .failed(text) = outcome else {
            try #require(Bool(false), "expected a failure, got \(outcome)")
            return ""
        }
        return text
    }

    // Joining with `startIfStopped: false` while `starting` neither starts a
    // server nor probes a port.
    @Test("A joined wait reports why the server exited", arguments: [0, 8])
    func joinedWaitExit(lateLines: Int) async throws {
        try FileManager.default.createDirectory(at: Self.baseDirectory, withIntermediateDirectories: true)
        let gate = Self.baseDirectory.appendingPathComponent("gate-\(UUID().uuidString)").path
        let server = gatedServer(gate: gate, lines: lateLines)
        defer { cleanUp(server) }
        try manager.runStandIns(process: server, status: .starting)

        // Runs only once the wait below has chosen to join and suspends.
        Task { @MainActor in
            _ = FileManager.default.createFile(atPath: gate, contents: nil)
        }
        let text = try await failureText(manager.ensureServerReady(startIfStopped: false, timeout: 10))

        #expect(text.hasPrefix("The server process exited before it was ready."))
        #expect(text.components(separatedBy: "server exited with code 3").count == 2)
    }

    @Test("An exit handled before the first look is still reported")
    func exitBeforeFirstLook() async throws {
        let server = failing()
        defer { cleanUp(server) }
        try manager.runStandIns(process: server, status: .starting)
        try await waitUntil { manager.status == .error }

        let text = try await failureText(manager.pollUntilReady(timeout: 10))

        #expect(text.contains("server exited with code 3"))
    }

    @Test("A stop during a joined wait is reported as a stop")
    func joinedWaitStop() async throws {
        let server = sleeper()
        defer { cleanUp(server) }
        try manager.runStandIns(process: server, status: .starting)

        Task { @MainActor in
            manager.stop()
        }
        let outcome = await manager.ensureServerReady(startIfStopped: false, timeout: 10)

        #expect(outcome == .failed(ServerStartWait.stoppedReason))
    }

    @Test("An exit after a deliberate stop is ignored")
    func exitAfterStop() async throws {
        let proxy = sleeper()
        let backend = sleeper()
        defer { cleanUp(proxy, backend) }
        try manager.runStandIns(process: proxy, backend: backend, status: .starting)
        manager.stop()

        try await waitUntil { !proxy.isRunning && !backend.isRunning }
        manager.handleExit(of: proxy)
        manager.handleExit(of: backend)
        #expect(manager.status == .stopped)
        #expect(!log.contains("[server]"))
    }

    // The proxy tests inject the probe and the start step, and drop the proxy
    // before any server stand-in exits, so the real proxy port is never touched.

    /// Counts calls instead of probing or launching anything.
    private final class ProxyCalls {
        var probes = 0
        var starts = 0
        var answers = false
    }

    private func ensureProxy(_ calls: ProxyCalls) async -> String? {
        await manager.ensureAnthropicProxy(
            probe: {
                calls.probes += 1
                return calls.answers
            },
            start: {
                calls.starts += 1
                return nil
            }
        )
    }

    @Test("A standalone proxy exit leaves the server alone, and the next ensure starts another")
    func standaloneProxyExits() async throws {
        manager.useMLXProxy = false
        // Must not exit on a stalled runner while the proxy handle is set: that sweeps the real port.
        let server = process("/bin/sleep", ["600"])
        let proxy = failing()
        defer {
            manager.dropStandaloneProxy()
            cleanUp(server, proxy)
        }
        try manager.runStandIns(process: server, status: .running)
        try manager.runStandaloneProxy(proxy)

        try await waitUntil { log.contains("[proxy] standalone proxy exited with code 3") }
        #expect(!manager.anthropicProxyRunning)
        #expect(manager.status == .running)
        #expect(manager.hasProcess)
        #expect(server.isRunning)

        let calls = ProxyCalls()
        #expect(await ensureProxy(calls) == nil)
        #expect(calls.starts == 1)
    }

    @Test("A running standalone proxy is neither probed nor restarted")
    func standaloneProxyAlive() async throws {
        manager.useMLXProxy = false
        let proxy = sleeper()
        defer {
            manager.dropStandaloneProxy()
            cleanUp(proxy)
        }
        try manager.runStandaloneProxy(proxy)

        let calls = ProxyCalls()
        #expect(await ensureProxy(calls) == nil)
        #expect(manager.anthropicProxyRunning)
        #expect(calls.probes == 0)
        #expect(calls.starts == 0)
    }

    @Test("A proxy without a handle is reused only while it answers")
    func adoptedProxy() async {
        manager.useMLXProxy = false
        let calls = ProxyCalls()
        calls.answers = true

        #expect(await ensureProxy(calls) == nil)
        #expect(await ensureProxy(calls) == nil)
        #expect(manager.anthropicProxyRunning)
        #expect(calls.starts == 0)

        calls.answers = false
        #expect(await ensureProxy(calls) == nil)
        #expect(!manager.anthropicProxyRunning)
        #expect(calls.starts == 1)
    }

    @Test("Concurrent ensures share one start and its result")
    func concurrentEnsures() async throws {
        manager.useMLXProxy = false
        let proxy = sleeper()
        defer {
            manager.dropStandaloneProxy()
            cleanUp(proxy)
        }
        var starts = 0
        var ready = false
        func ensure() async -> String? {
            await manager.ensureAnthropicProxy(probe: { false }, start: {
                starts += 1
                // Alive but not ready yet, as a launched proxy is for a while.
                try? manager.runStandaloneProxy(proxy)
                while !ready {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                return "outcome"
            })
        }

        let first = Task { @MainActor in await ensure() }
        defer { ready = true }
        try await waitUntil { proxy.isRunning }
        var joined = false
        let second = Task { @MainActor in
            joined = true
            return await ensure()
        }
        try await waitUntil { joined }
        ready = true

        #expect(await first.value == "outcome")
        #expect(await second.value == "outcome")
        #expect(starts == 1)
    }

    // `stop` is safe in the two tests below: no proxy handle or adopted flag is
    // set when it runs, so nothing sweeps the port.

    @Test("A stop during the probe discards its answer")
    func stopDuringProbe() async throws {
        manager.useMLXProxy = false
        var probing = false
        var release = false
        var starts = 0
        defer { release = true }
        let ensure = Task { @MainActor in
            await manager.ensureAnthropicProxy(
                probe: {
                    probing = true
                    while !release {
                        try? await Task.sleep(nanoseconds: 20_000_000)
                    }
                    return true
                },
                start: {
                    starts += 1
                    return nil
                }
            )
        }
        try await waitUntil { probing }
        manager.stop()
        release = true

        #expect(await ensure.value == ServerStartWait.stoppedReason)
        #expect(!manager.anthropicProxyRunning)
        #expect(starts == 0)
    }

    @Test("An ensure after a stop does not join the one from before it")
    func ensureAfterStop() async throws {
        manager.useMLXProxy = false
        var probing: Set<String> = []
        var released: Set<String> = []
        var starts: [String] = []
        func ensure(_ name: String) async -> String? {
            await manager.ensureAnthropicProxy(
                probe: {
                    probing.insert(name)
                    while !released.contains(name) {
                        try? await Task.sleep(nanoseconds: 20_000_000)
                    }
                    return false
                },
                start: {
                    starts.append(name)
                    return name
                }
            )
        }
        defer { released = ["old", "new", "third"] }

        let old = Task { @MainActor in await ensure("old") }
        try await waitUntil { probing.contains("old") }
        manager.stop()
        let new = Task { @MainActor in await ensure("new") }
        try await waitUntil { probing.contains("new") }
        released.insert("old")
        #expect(await old.value == ServerStartWait.stoppedReason)

        var joined = false
        let third = Task { @MainActor in
            joined = true
            return await ensure("third")
        }
        try await waitUntil { joined }
        released = ["old", "new", "third"]

        #expect(await new.value == "new")
        #expect(await third.value == "new")
        #expect(starts == ["new"])
    }
}
