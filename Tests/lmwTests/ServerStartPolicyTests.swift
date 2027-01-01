@testable import lmw
import Testing

@Suite("Server start policy")
struct ServerStartPolicyTests {
    private func action(
        running: Bool = false,
        status: String? = "stopped",
        requested: Bool = false,
        canAsk: Bool = false
    ) -> ServerStartPolicy {
        .action(serverRunning: running, serverStatus: status, startRequested: requested, canAsk: canAsk)
    }

    @Test("A running server is only checked by a run that may wait for it")
    func running() {
        #expect(action(running: true, status: "running") == .proceed)
        #expect(action(running: true, status: "running", requested: true) == .wait)
        #expect(action(running: true, status: "running", canAsk: true) == .wait)
        #expect(action(running: true, status: nil, requested: true) == .proceed)
    }

    @Test("A stopped server is started on request, asked about at a terminal, and left alone otherwise")
    func stopped() {
        for status in ["stopped", "error"] {
            #expect(action(status: status, requested: true) == .start)
            #expect(action(status: status, requested: true, canAsk: true) == .start)
            #expect(action(status: status, canAsk: true) == .ask)
            #expect(action(status: status) == .leaveStopped)
        }
    }

    @Test("A loading server is waited for without asking")
    func starting() {
        #expect(action(status: "starting", canAsk: true) == .wait)
        #expect(action(status: "starting", requested: true) == .wait)
        #expect(action(status: "starting") == .leaveStopped)
    }

    @Test("An older app cannot be asked to start the server")
    func olderApp() {
        #expect(action(status: nil, requested: true) == .unsupported)
        #expect(action(status: nil, canAsk: true) == .leaveStopped)
    }
}
