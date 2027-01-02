import Foundation
@testable import ServerManagement
import Testing

@Suite("Server port")
struct ServerPortTests {
    private func buffer(argc: Int32? = nil, arguments: [String], environment: [String]) -> [UInt8] {
        var bytes = withUnsafeBytes(of: argc ?? Int32(arguments.count)) { Array($0) }
        bytes += Array("/usr/bin/server".utf8) + [0, 0, 0, 0]
        for entry in arguments + environment {
            bytes += Array(entry.utf8) + [0]
        }
        return bytes + [0]
    }

    private func marker(in buffer: [UInt8]) -> String? {
        ServerPort.environmentValue(ServerPort.ownerKey, inProcessArguments: buffer)
    }

    @Test("Only a real environment entry with the exact key counts")
    func environmentEntry() {
        let found = buffer(arguments: ["server"], environment: ["PATH=/bin", "LMW_SERVER_OWNER=12:8080"])
        #expect(marker(in: found) == "12:8080")
        #expect(marker(in: buffer(arguments: ["server", "LMW_SERVER_OWNER=12:8080"], environment: [])) == nil)
        #expect(marker(in: buffer(arguments: ["server"], environment: ["X_LMW_SERVER_OWNER=12:8080"])) == nil)
    }

    @Test("Empty arguments are counted")
    func emptyArgument() {
        let bytes = buffer(arguments: ["server", "", "LMW_SERVER_OWNER=1:1"], environment: ["LMW_SERVER_OWNER=12:8080"])
        #expect(marker(in: bytes) == "12:8080")
    }

    @Test("A malformed buffer reads as nothing")
    func malformed() {
        let whole = buffer(arguments: ["server"], environment: ["LMW_SERVER_OWNER=12:8080"])
        for length in 0 ..< whole.count - 2 {
            #expect(marker(in: Array(whole.prefix(length))) == nil)
        }
        #expect(marker(in: buffer(argc: .max, arguments: ["server"], environment: [])) == nil)
        #expect(marker(in: buffer(argc: -1, arguments: ["server"], environment: [])) == nil)
        #expect(marker(in: buffer(argc: 3, arguments: ["server"], environment: [])) == nil)
    }

    @Test("A marker is a positive pid and a port")
    func markerParsing() {
        #expect(ServerPort.parseMarker("12:8080") == .init(ownerPID: 12, port: 8080))
        for value in ["", "12", "12:", ":8080", "0:8080", "-1:8080", "a:8080", "12:8080:1"] {
            #expect(ServerPort.parseMarker(value) == nil)
        }
    }

    @Test("Only this app's servers and orphans may be stopped")
    func decision() {
        let cases: [(marker: String, ownerAlive: Bool, allowed: Bool)] = [
            ("10:8080", true, true),
            ("11:8080", false, true),
            ("11:8080", true, false),
            ("10:8888", false, false),
            ("", false, false)
        ]
        for entry in cases {
            let allowed = ServerPort.mayStop(ServerPort.parseMarker(entry.marker), port: 8080, currentPID: 10) { _ in
                entry.ownerAlive
            }
            #expect(allowed == entry.allowed, "marker \(entry.marker), owner alive \(entry.ownerAlive)")
        }
    }

    @Test("A listener is ours, foreign or exiting")
    func verdicts() {
        let marked = buffer(arguments: ["server"], environment: ["LMW_SERVER_OWNER=10:8080"])
        let unmarked = buffer(arguments: ["server"], environment: [])
        func verdict(_ arguments: [UInt8]?, pid: Int32? = 5, visible: Bool = true, otherUsers: Bool = false) -> ServerPort.Verdict {
            ServerPort.verdict(
                pid: pid,
                visible: visible,
                isOtherUsers: otherUsers,
                arguments: arguments,
                port: 8080,
                currentPID: 10
            ) { _ in true }
        }
        #expect(verdict(marked) == .ours)
        #expect(verdict(unmarked) == .foreign)
        #expect(verdict(nil) == .exiting)
        #expect(verdict(nil, otherUsers: true) == .foreign)
        #expect(verdict(nil, pid: nil) == .foreign)
        #expect(verdict(marked, visible: false) == .exiting)
        #expect(verdict(unmarked, visible: false) == .exiting)
        #expect(verdict(nil, visible: false, otherUsers: true) == .foreign)
        #expect(verdict(nil, pid: nil, visible: false) == .foreign)
    }

    @Test("One foreign listener protects them all, an exiting one is only waited for")
    func mixedListeners() {
        let own = ServerPort.Listener(pid: 1, name: "own")
        let other = ServerPort.Listener(pid: 2, name: "other")
        let dying = ServerPort.Listener(pid: 3, name: "dying")
        let verdicts: [Int32: ServerPort.Verdict] = [1: .ours, 2: .foreign, 3: .exiting]
        func decide(_ listeners: [ServerPort.Listener]) -> ServerPort.State {
            ServerPort.decide(listeners) { verdicts[$0.pid ?? 0] ?? .foreign }
        }
        #expect(decide([]) == .free)
        #expect(decide([own, dying]) == .held(ours: [own]))
        #expect(decide([dying]) == .held(ours: []))
        #expect(decide([own, dying, other]) == .foreign(other))
    }

    @Test("lsof field output")
    func lsof() {
        let output = "p12\ncPython\nf3\np34\ncMy Server\nf4\nf5\n"
        #expect(ServerPort.parseLsof(output) == [.init(pid: 12, name: "Python"), .init(pid: 34, name: "My Server")])
        #expect(ServerPort.parseLsof("").isEmpty)
    }

    private func netstatRow(_ address: String, process: String, state: String = "LISTEN") -> String {
        "tcp4       0      0  \(address)          *.*                    \(state)                 0            0  131072  131072"
            + "            \(process)    00080 00000006 0000000000000bf9 00000001 00000800      1      0 000000"
    }

    @Test("netstat rows for exactly the port")
    func netstat() {
        let output = [
            "Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)",
            netstatRow("127.0.0.1.631", process: "cupsd:639"),
            netstatRow("*.8080", process: "Example Web Server:41"),
            netstatRow("127.0.0.1.80", process: "httpd:7"),
            netstatRow("*.81", process: "web:2 helper:41"),
            netstatRow("127.0.0.1.80", process: "client:8", state: "ESTABLISHED")
        ].joined(separator: "\n")
        #expect(ServerPort.parseNetstat(output, port: 631) == [.init(pid: 639, name: "cupsd")])
        #expect(ServerPort.parseNetstat(output, port: 80) == [.init(pid: 7, name: "httpd")])
        #expect(ServerPort.parseNetstat(output, port: 8080) == [.init(pid: 41, name: "Example Web Server")])
        #expect(ServerPort.parseNetstat(output, port: 81) == [.init(pid: 41, name: "web:2 helper")])
        #expect(ServerPort.parseNetstat(output, port: 31).isEmpty)
    }

    @Test("A listening row without a readable process still holds the port")
    func netstatUnknownProcess() {
        let output = netstatRow("127.0.0.1.631", process: "?")
        #expect(ServerPort.parseNetstat(output, port: 631) == [.init(pid: nil, name: nil)])
    }

    @Test("The message names the process and the port")
    func message() {
        #expect(ServerPort.inUseMessage(.init(port: 8080, name: "nginx", pid: 5))
            == "Port 8080 is in use by nginx (PID 5). Quit it and try again.")
        #expect(ServerPort.inUseMessage(.init(port: 8888, name: nil, pid: nil))
            == "Port 8888 is in use by another process. Quit it and try again.")
    }
}

private let python = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }

@Suite("Server port with live processes", .serialized, .enabled(if: python != nil))
struct ServerPortLiveTests {
    private static let listen = """
    import socket, sys, time
    s = socket.socket()
    s.bind(("127.0.0.1", int(sys.argv[1])))
    s.listen()
    print("ready", flush=True)
    time.sleep(30)
    """

    private static let connect = """
    import socket, sys, time
    s = socket.create_connection(("127.0.0.1", int(sys.argv[1])))
    print("ready", flush=True)
    time.sleep(30)
    """

    private func freePort() throws -> Int {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(sock) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(sock, $0, length) == 0 && getsockname(sock, $0, &length) == 0
            }
        }
        try #require(bound)
        return Int(UInt16(bigEndian: address.sin_port))
    }

    /// Returns once the script has printed that it is ready.
    private func launch(_ script: String, port: Int, environment: [String: String]) throws -> Process {
        let process = Process()
        process.executableURL = try URL(filePath: #require(python))
        process.arguments = ["-I", "-c", script, String(port)]
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let ready = !pipe.fileHandleForReading.availableData.isEmpty
        if !ready { stop(process) }
        try #require(ready, "The python process did not start")
        return process
    }

    private func stop(_ process: Process) {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    private var unmarkedEnvironment: [String: String] {
        ProcessInfo.processInfo.environment.filter { $0.key != ServerPort.ownerKey }
    }

    private func orphanEnvironment(port: Int) throws -> [String: String] {
        let owner = Process()
        owner.executableURL = URL(filePath: "/usr/bin/true")
        try owner.run()
        owner.waitUntilExit()
        var environment = unmarkedEnvironment
        environment[ServerPort.ownerKey] = "\(owner.processIdentifier):\(port)"
        return environment
    }

    @Test("An orphaned server is stopped, its client is not")
    func orphanIsStopped() throws {
        let port = try freePort()
        let server = try launch(Self.listen, port: port, environment: orphanEnvironment(port: port))
        defer { stop(server) }
        let client = try launch(Self.connect, port: port, environment: unmarkedEnvironment)
        defer { stop(client) }

        try #require(ServerPort.reclaim(port) == nil)
        server.waitUntilExit()
        #expect(server.terminationReason == .uncaughtSignal)
        #expect(client.isRunning)
    }

    @Test("A server launched by this process is stopped, also through sandbox-exec")
    func ownSandboxedServerIsStopped() throws {
        let port = try freePort()
        let server = Process()
        server.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        server.arguments = try ["-p", "(version 1)(allow default)", #require(python), "-I", "-c", Self.listen, String(port)]
        server.environment = ServerPort.environment(for: port)
        let pipe = Pipe()
        server.standardOutput = pipe
        try server.run()
        defer { stop(server) }
        // A test run that is itself sandboxed cannot nest another sandbox.
        guard !pipe.fileHandleForReading.availableData.isEmpty else { return }

        try #require(ServerPort.reclaim(port) == nil)
        server.waitUntilExit()
        #expect(server.terminationReason == .uncaughtSignal)
    }

    @Test("A server already on its way out does not block the port", arguments: [SIGKILL, SIGTERM])
    func exitingServerIsWaitedFor(signal: Int32) throws {
        let port = try freePort()
        let server = try launch(Self.listen, port: port, environment: ServerPort.environment(for: port))
        defer { stop(server) }

        kill(server.processIdentifier, signal)
        #expect(ServerPort.reclaim(port) == nil)
    }

    @Test("A process the app did not start is reported and left alone")
    func foreignIsLeftAlone() throws {
        let port = try freePort()
        let server = try launch(Self.listen, port: port, environment: unmarkedEnvironment)
        defer { stop(server) }

        #expect(ServerPort.foreignHolder(port)?.pid == server.processIdentifier)
        ServerPort.stopLeftovers(port)
        let holder = try #require(ServerPort.reclaim(port))
        #expect(holder.pid == server.processIdentifier)
        #expect(holder.name != nil)
        #expect(server.isRunning)
    }
}
