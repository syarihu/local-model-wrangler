@testable import lmw
import LMWProtocol
import Testing

@Suite("REPL turn_done")
struct ReplTurnDoneTests {
    /// The client is never connected, so nothing reaches the app.
    private func repl(maxContinuations: Int = 0) -> Repl {
        Repl(
            client: LMWClient(), ui: TerminalUI(forcePlain: true), initialMode: nil, trust: "explore_only",
            maxContinuations: maxContinuations
        )
    }

    private func turnDone(_ reason: String, pendingContinuation: Bool = false) -> CLIServerMessage {
        .turnDone(.init(reason: reason, pendingContinuation: pendingContinuation, elapsedMs: nil))
    }

    @Test("A cancelled one-shot turn fails and is not continued", arguments: [false, true])
    func cancelled(pendingContinuation: Bool) async {
        let repl = repl(maxContinuations: 3)
        await repl.handle(turnDone("cancelled", pendingContinuation: pendingContinuation))
        #expect(await !repl.oneShotSucceeded)
        #expect(await repl.failureReason == "cancelled")
        #expect(await repl.continuationsUsed == 0)
        #expect(await !repl.didStartTurn)
    }

    @Test("A completed one-shot turn succeeds")
    func completed() async {
        let repl = repl()
        await repl.handle(turnDone("completed"))
        #expect(await repl.oneShotSucceeded)
    }

    @Test("A cancelled turn fails the review turn")
    func cancelledReview() async {
        let repl = repl()
        await repl.setReviewing(true)
        await repl.handle(turnDone("cancelled"))
        guard case let .failed(failure) = await repl.reviewTurn.outcome else {
            Issue.record("The turn must fail")
            return
        }
        #expect(failure.reason == "cancelled")
    }
}
