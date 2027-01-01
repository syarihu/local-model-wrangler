@testable import ChatCore
import Foundation
import Model
import Testing

private let assistantID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A0")!
private let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
private let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
private let third = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

private func tracker(_ calls: [(String, UUID)]) -> ToolRoundTracker {
    var round = ToolRoundTracker(assistantID: assistantID)
    for (callID, messageID) in calls {
        round.register(callID: callID, messageID: messageID)
    }
    return round
}

@Suite("ToolRoundTracker")
struct ToolRoundTrackerTests {
    @Test("Closes open calls in call order as errors")
    func callOrder() {
        var round = tracker([("call_2", first), ("call_0", second), ("call_1", third)])
        let results = round.closeOpenCalls()
        #expect(results.map(\.messageID) == [first, second, third])
        #expect(results.map(\.outcome.callID) == ["call_2", "call_0", "call_1"])
        #expect(results.allSatisfy { $0.outcome.isError })
        #expect(results.allSatisfy { $0.outcome.text.hasPrefix(ToolRoundTracker.cancelledPrefix) })
    }

    @Test("Closed calls are left alone")
    func closedUntouched() {
        var round = tracker([("a", first), ("b", second)])
        round.markClosed(callID: "a")
        #expect(round.closeOpenCalls().map(\.messageID) == [second])
    }

    @Test("Text tells whether the call had started")
    func startedText() {
        var round = tracker([("a", first), ("b", second)])
        round.markStarted(callID: "a")
        #expect(round.closeOpenCalls().map(\.outcome.text) == [
            ToolRoundTracker.startedText,
            ToolRoundTracker.notStartedText
        ])
    }

    @Test("A second close returns nothing")
    func secondClose() {
        var round = tracker([("a", first)])
        #expect(round.closeOpenCalls().count == 1)
        #expect(round.closeOpenCalls().isEmpty)
    }

    @Test("Every message of a repeated call ID is closed")
    func duplicateIDs() {
        var round = tracker([("call_0", first), ("call_0", second), ("call_0", third)])
        round.markStarted(callID: "call_0")
        let results = round.closeOpenCalls()
        #expect(results.map(\.messageID) == [first, second, third])
        #expect(results.allSatisfy { $0.outcome.text == ToolRoundTracker.startedText })
    }

    @Test("A result for a repeated call ID closes only the latest message")
    func duplicateIDClosed() {
        var round = tracker([("call_0", first), ("call_0", second)])
        round.markClosed(callID: "call_0")
        #expect(round.closeOpenCalls().map(\.messageID) == [first])
    }

    private func invocation(_ id: String, result: String? = nil) -> ToolInvocation {
        ToolInvocation(id: id, name: "Write", arguments: "{}", resultText: result)
    }

    @Test("A repeated call ID keeps the completed result and settles the other")
    func settlingRepeatedID() {
        var round = tracker([("call_0", first), ("call_0", second)])
        round.markStarted(callID: "call_0")
        round.markClosed(callID: "call_0")
        round.markStarted(callID: "call_0")
        let calls = ToolRoundTracker.settling(
            [invocation("call_0", result: "done"), invocation("call_0")],
            with: round.closeOpenCalls()
        )
        #expect(calls.map(\.resultText) == ["done", ToolRoundTracker.startedText])
        #expect(calls.map(\.isError) == [false, true])
    }

    @Test("Each unfinished call gets the text of its own closing result")
    func settlingDistinctIDs() {
        var round = tracker([("a", first), ("b", second)])
        round.markStarted(callID: "a")
        let calls = ToolRoundTracker.settling([invocation("a"), invocation("b")], with: round.closeOpenCalls())
        #expect(calls.map(\.resultText) == [ToolRoundTracker.startedText, ToolRoundTracker.notStartedText])
        #expect(calls.allSatisfy { $0.isError })
    }

    @Test("Calls with results are unchanged")
    func settlingFinishedCalls() {
        let calls = [invocation("a", result: "one"), invocation("b", result: "two")]
        var round = tracker([("a", first), ("b", second)])
        #expect(ToolRoundTracker.settling(calls, with: round.closeOpenCalls()) == calls)
    }

    @Test("Empty round")
    func empty() {
        var round = ToolRoundTracker(assistantID: assistantID)
        #expect(round.closeOpenCalls().isEmpty)
    }
}
