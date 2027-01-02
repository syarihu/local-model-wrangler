@testable import lmw
import LMWProtocol
import Testing

@Suite("Review REPL")
struct ReviewReplTests {
    /// The client is never connected, so nothing reaches the app.
    private func reviewingRepl() async -> Repl {
        let repl = Repl(client: LMWClient(), ui: TerminalUI(forcePlain: true), initialMode: nil, trust: "explore_only")
        await repl.setReviewing(true)
        return repl
    }

    @Test("Ctrl+D during a review cancels it")
    func quitting() async {
        let repl = await reviewingRepl()
        await repl.markQuitting()
        #expect(await repl.reviewStop == .cancelled)
        await repl.markQuitting()
        #expect(await repl.reviewStop == .cancelled)
    }

    @Test("The mode is set until a turn has started in the session")
    func modeReset() async {
        let repl = await reviewingRepl()
        #expect(await repl.reviewNeedsModeReset)
        await repl.handle(.turnStarted)
        #expect(await !repl.reviewNeedsModeReset)
        await repl.setReviewing(false)
        #expect(await !repl.reviewNeedsModeReset)

        var state = ReviewState(targetNote: "explore_only", turnStarted: true)
        state.newSession()
        #expect(!state.turnStarted)
        #expect(state.targetNote == nil)
    }
}
