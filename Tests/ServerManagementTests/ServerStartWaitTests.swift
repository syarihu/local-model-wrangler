import Foundation
import Model
@testable import ServerManagement
import Testing

@Suite("Server start wait")
struct ServerStartWaitTests {
    @Test("A stopped server is started only when allowed")
    func entryFromStopped() {
        for status in [ServerStatus.stopped, .error] {
            #expect(ServerStartWait.entry(status: status, hasProcess: false, hasExitedProcess: false, startIfStopped: true) == .start)
            #expect(ServerStartWait.entry(status: status, hasProcess: false, hasExitedProcess: false, startIfStopped: false) == .refuseStopped)
        }
    }

    @Test("A server on its way up is joined")
    func entryJoins() {
        for status in [ServerStatus.starting, .running, .error] {
            #expect(ServerStartWait.entry(status: status, hasProcess: true, hasExitedProcess: false, startIfStopped: false) == .join)
        }
    }

    @Test("A dead process is cleaned up before starting again")
    func entryRestarts() {
        #expect(ServerStartWait.entry(status: .starting, hasProcess: true, hasExitedProcess: true, startIfStopped: true) == .restart)
        #expect(ServerStartWait.entry(status: .starting, hasProcess: true, hasExitedProcess: true, startIfStopped: false) == .refuseExited)
    }

    private func observation(
        status: ServerStatus = .starting,
        stopped: Bool = false,
        hasProcess: Bool = true,
        processExited: Bool = false,
        backendReady: Bool = false,
        proxyReady: Bool = true,
        timedOut: Bool = false
    ) -> ServerStartWait.Observation {
        .init(
            status: status,
            stopped: stopped,
            hasProcess: hasProcess,
            processExited: processExited,
            backendReady: backendReady,
            proxyReady: proxyReady,
            timedOut: timedOut
        )
    }

    @Test("Ready needs a running status, the backend and the proxy")
    func ready() {
        #expect(ServerStartWait.step(observation(status: .running, backendReady: true)) == .ready)
        #expect(ServerStartWait.step(observation(status: .running)) == .wait)
        #expect(ServerStartWait.step(observation(backendReady: true)) == .wait)
        #expect(ServerStartWait.step(observation(status: .running, backendReady: true, proxyReady: false)) == .wait)
    }

    @Test("A temporary error status keeps waiting while the process lives")
    func errorWithProcess() {
        #expect(ServerStartWait.step(observation(status: .error)) == .wait)
    }

    @Test("Stops, exits and timeouts end the wait")
    func failures() {
        #expect(ServerStartWait.step(observation(stopped: true, processExited: true)) == .stopped)
        #expect(ServerStartWait.step(observation(status: .stopped, processExited: true)) == .exited)
        #expect(ServerStartWait.step(observation(status: .stopped, hasProcess: false)) == .stopped)
        #expect(ServerStartWait.step(observation(timedOut: true)) == .timedOut)
    }

    @Test("The log tail comes from the newest session")
    func logTail() {
        let lines = ["===== [server-session a] =====", "old", "===== [server-session b] =====", "1", "2"]
        #expect(ServerStartWait.logTail(lines) == ["1", "2"])
        #expect(ServerStartWait.logTail(lines, count: 1) == ["2"])
        #expect(ServerStartWait.logTail(["a", "b", "c"], count: 2) == ["b", "c"])
        #expect(ServerStartWait.logTail([]).isEmpty)
    }

    @Test("503 means loading only when asked for")
    func healthReading() {
        #expect(ServerHealthMonitor.reading(reachable: true, statusCode: 503, treats503AsLoading: true) == .loading)
        #expect(ServerHealthMonitor.reading(reachable: true, statusCode: 503, treats503AsLoading: false) == .healthy)
        #expect(ServerHealthMonitor.reading(reachable: true, statusCode: 200, treats503AsLoading: true) == .healthy)
        #expect(ServerHealthMonitor.reading(reachable: false, statusCode: nil, treats503AsLoading: true) == .unreachable)
    }

    @Test("The proxy is healthy only once it reports the backend")
    func proxyReading() {
        func reading(_ body: String, statusCode: Int = 200) -> ServerHealthMonitor.Reading {
            ServerHealthMonitor.proxyReading(reachable: true, statusCode: statusCode, body: Data(body.utf8))
        }
        #expect(reading(#"{"status": "ok", "backend": true}"#) == .healthy)
        #expect(reading(#"{"status": "degraded", "backend": false}"#) == .loading)
        #expect(reading(#"{"status": "ok"}"#) == .loading)
        #expect(reading("not json") == .loading)
        #expect(reading(#"{"backend": true}"#, statusCode: 503) == .loading)
        #expect(ServerHealthMonitor.proxyReading(reachable: false, statusCode: nil, body: nil) == .unreachable)
    }
}
