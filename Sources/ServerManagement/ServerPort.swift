import Darwin
import Foundation

/// Frees the ports the app's servers listen on, without touching processes the
/// app did not start.
public enum ServerPort {
    /// Set on the model servers and the proxy, as `<app pid>:<port>`. Repository
    /// servers go without it: starting a model must not stop one in use.
    static let ownerKey = "LMW_SERVER_OWNER"

    public struct Holder: Equatable, Sendable {
        public let port: Int
        /// Both nil when the port is taken but its process could not be identified.
        public let name: String?
        public let pid: Int32?

        public init(port: Int, name: String?, pid: Int32?) {
            self.port = port
            self.name = name
            self.pid = pid
        }
    }

    struct Marker: Equatable {
        let ownerPID: Int32
        let port: Int
    }

    struct Listener: Equatable {
        let pid: Int32?
        let name: String?
    }

    enum Verdict: Equatable {
        case ours
        case foreign
        /// Gone or on its way out, so nothing is left to judge it by.
        case exiting
    }

    enum State: Equatable {
        case free
        /// At least one listener is not the app's to stop.
        case foreign(Listener)
        /// Nothing foreign. `ours` may be stopped; it is empty when every
        /// listener is already exiting.
        case held(ours: [Listener])
    }

    static func inUseMessage(_ holder: Holder) -> String {
        var who = "another process"
        if let name = holder.name, let pid = holder.pid {
            who = "\(name) (PID \(pid))"
        }
        return "Port \(holder.port) is in use by \(who). Quit it and try again."
    }

    static func environment(
        for port: Int,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = base
        env[ownerKey] = "\(getpid()):\(port)"
        return env
    }

    // MARK: - Acting on a port

    /// The process the app must not stop, if one holds the port. Stops nothing.
    static func foreignHolder(_ port: Int) -> Holder? {
        guard case let .foreign(listener) = state(of: port) else { return nil }
        return Holder(port: port, name: listener.name, pid: listener.pid)
    }

    /// Stops a server this app left on the port. Returns nil once the port is
    /// free, otherwise who still holds it.
    static func reclaim(_ port: Int, timeout: TimeInterval = 5) -> Holder? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let listeners = listeners(on: port)
            let holder: (Listener) -> Holder = { Holder(port: port, name: $0.name, pid: $0.pid) }
            switch classify(listeners.found, stoppable: listeners.stoppable, port: port) {
            case .free:
                return nil
            case let .foreign(listener):
                return holder(listener)
            case let .held(ours):
                kill(ours)
            }
            if Date() >= deadline {
                return listeners.found.first.map(holder)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// For teardown: stops this app's listeners, unless a foreign one shares the
    /// port, without waiting for it.
    static func stopLeftovers(_ port: Int) {
        if case let .held(ours) = state(of: port) {
            kill(ours)
        }
    }

    private static func kill(_ listeners: [Listener]) {
        for pid in listeners.compactMap(\.pid) {
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    // MARK: - Ownership

    static func parseMarker(_ value: String) -> Marker? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let pid = Int32(parts[0]), pid > 0, let port = Int(parts[1]) else { return nil }
        return Marker(ownerPID: pid, port: port)
    }

    static func mayStop(
        _ marker: Marker?,
        port: Int,
        currentPID: Int32 = getpid(),
        isAlive: (Int32) -> Bool = isAlive
    ) -> Bool {
        guard let marker, marker.port == port else { return false }
        return marker.ownerPID == currentPID || !isAlive(marker.ownerPID)
    }

    private static func isAlive(_ pid: Int32) -> Bool {
        Darwin.kill(pid, 0) == 0 || errno == EPERM
    }

    /// `visible`: `lsof` reports the listener. `arguments` is nil when they
    /// cannot be read.
    static func verdict(
        pid: Int32?,
        visible: Bool,
        isOtherUsers: Bool,
        arguments: [UInt8]?,
        port: Int,
        currentPID: Int32 = getpid(),
        isAlive: (Int32) -> Bool = isAlive
    ) -> Verdict {
        guard pid != nil, !isOtherUsers else { return .foreign }
        guard visible, let arguments else { return .exiting }
        let marker = environmentValue(ownerKey, inProcessArguments: arguments).flatMap(parseMarker)
        return mayStop(marker, port: port, currentPID: currentPID, isAlive: isAlive) ? .ours : .foreign
    }

    static func decide(_ listeners: [Listener], verdict: (Listener) -> Verdict) -> State {
        if listeners.isEmpty { return .free }
        var ours: [Listener] = []
        for listener in listeners {
            switch verdict(listener) {
            case .ours: ours.append(listener)
            case .foreign: return .foreign(listener)
            case .exiting: break
            }
        }
        return .held(ours: ours)
    }

    private static func isOtherUsers(_ pid: Int32) -> Bool {
        Darwin.kill(pid, 0) != 0 && errno == EPERM
    }

    private static func classify(_ listeners: [Listener], stoppable: Bool, port: Int) -> State {
        decide(listeners) { listener in
            verdict(
                pid: listener.pid,
                visible: stoppable,
                isOtherUsers: listener.pid.map(isOtherUsers) ?? false,
                arguments: listener.pid.flatMap(processArguments),
                port: port
            )
        }
    }

    private static func state(of port: Int) -> State {
        let listeners = listeners(on: port)
        return classify(listeners.found, stoppable: listeners.stoppable, port: port)
    }

    // MARK: - Process environment

    /// Reads an environment entry out of a `KERN_PROCARGS2` buffer: argc, the
    /// executable path, NUL padding, argc arguments, then the environment.
    static func environmentValue(_ key: String, inProcessArguments buffer: [UInt8]) -> String? {
        let header = MemoryLayout<Int32>.size
        guard buffer.count > header else { return nil }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc >= 0, argc < buffer.count else { return nil }

        guard var index = buffer[header...].firstIndex(of: 0) else { return nil }
        while index < buffer.count, buffer[index] == 0 {
            index += 1
        }
        for _ in 0 ..< argc {
            guard let end = buffer[index...].firstIndex(of: 0) else { return nil }
            index = end + 1
        }

        let prefix = Array("\(key)=".utf8)
        // An empty string ends the environment.
        while index < buffer.count, buffer[index] != 0 {
            guard let end = buffer[index...].firstIndex(of: 0) else { return nil }
            let entry = buffer[index ..< end]
            if entry.starts(with: prefix) {
                return String(bytes: entry.dropFirst(prefix.count), encoding: .utf8)
            }
            index = end + 1
        }
        return nil
    }

    static func processArguments(of pid: Int32) -> [UInt8]? {
        var argmaxName: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var argmax: Int32 = 0
        var argmaxSize = MemoryLayout<Int32>.size
        guard sysctl(&argmaxName, 2, &argmax, &argmaxSize, nil, 0) == 0, argmax > 0 else { return nil }

        var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var buffer = [UInt8](repeating: 0, count: Int(argmax))
        var size = buffer.count
        guard sysctl(&name, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return Array(buffer.prefix(size))
    }

    // MARK: - Listeners

    /// `stoppable` is false for listeners only `netstat` can see: they belong to
    /// other users.
    private static func listeners(on port: Int) -> (found: [Listener], stoppable: Bool) {
        let lsof = output(of: "/usr/sbin/lsof", ["+c", "0", "-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpc"])
        let own = parseLsof(lsof)
        if !own.isEmpty { return (own, true) }
        let netstat = output(of: "/usr/sbin/netstat", ["-anv", "-p", "tcp"])
        return (parseNetstat(netstat, port: port), false)
    }

    /// Parses `lsof -Fpc`: a `p<pid>` line, then `c<name>`; other fields are ignored.
    static func parseLsof(_ output: String) -> [Listener] {
        var listeners: [Listener] = []
        var pid: Int32?
        for line in output.split(separator: "\n") {
            let value = String(line.dropFirst())
            if line.hasPrefix("p") {
                pid = Int32(value)
            } else if line.hasPrefix("c"), let current = pid {
                listeners.append(Listener(pid: current, name: value))
                pid = nil
            }
        }
        return listeners
    }

    static func parseNetstat(_ output: String, port: Int) -> [Listener] {
        var listeners: [Listener] = []
        for line in output.split(separator: "\n") {
            let columns = line.split(separator: " ")
            guard columns.count > 5, columns[3].hasSuffix(".\(port)"), columns[5] == "LISTEN" else { continue }
            let listener = netstatProcess(columns.dropFirst(6))
            if !listeners.contains(listener) {
                listeners.append(listener)
            }
        }
        return listeners
    }

    /// The `name:pid` column follows four numeric ones. The name may contain
    /// spaces and colons, and nothing after the pid has a colon.
    private static func netstatProcess(_ columns: ArraySlice<Substring>) -> Listener {
        let fields = columns.dropFirst(4)
        guard let last = fields.lastIndex(where: { $0.contains(":") }),
              let colon = fields[last].lastIndex(of: ":"),
              let pid = Int32(fields[last][fields[last].index(after: colon)...])
        else { return Listener(pid: nil, name: nil) }
        let name = fields[..<last] + [fields[last][..<colon]]
        return Listener(pid: pid, name: name.joined(separator: " "))
    }

    private static func output(of path: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        // Read first: a full pipe would keep the process from exiting.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(bytes: data, encoding: .utf8) ?? ""
    }
}
