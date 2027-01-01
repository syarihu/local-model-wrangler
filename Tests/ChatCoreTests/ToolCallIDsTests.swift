@testable import ChatCore
import Foundation
import Model
import Testing

private func calls(_ ids: [String]) -> [ToolInvocation] {
    ids.enumerated().map { offset, id in
        ToolInvocation(id: id, name: "read_file", arguments: "{\"path\":\"\(offset)\"}")
    }
}

private func assignedIDs(_ ids: [String], used: Set<String> = []) -> [String] {
    ToolCallIDs.assigningUniqueIDs(to: calls(ids), usedIDs: used).map(\.id)
}

@Suite("ToolCallIDs")
struct ToolCallIDsTests {
    @Test("Unique IDs are unchanged")
    func uniqueUnchanged() {
        #expect(assignedIDs(["a", "b", "c"], used: ["z"]) == ["a", "b", "c"])
    }

    @Test("Only the first of a repeated ID in a batch is kept")
    func duplicatesInBatch() {
        #expect(assignedIDs(["a", "a", "a"]) == ["a", "call00001", "call00002"])
    }

    @Test("Empty IDs are replaced")
    func emptyIDs() {
        #expect(assignedIDs(["", ""]) == ["call00001", "call00002"])
    }

    @Test("An ID from an earlier round is replaced")
    func reusedFromEarlierRound() {
        #expect(assignedIDs(["call_0", "b"], used: ["call_0"]) == ["call00001", "b"])
    }

    @Test("A generated ID skips used IDs and later IDs of the batch")
    func generatedCollision() {
        #expect(assignedIDs(["", "call00002"], used: ["call00001"]) == ["call00003", "call00002"])
    }

    @Test("Everything but the ID is preserved, in order")
    func otherFieldsPreserved() {
        let input = [
            ToolInvocation(id: "a", name: "grep", arguments: "{}"),
            ToolInvocation(id: "a", name: "git", arguments: "{\"x\":1}", resultText: "r", isError: true)
        ]
        let output = ToolCallIDs.assigningUniqueIDs(to: input, usedIDs: [])
        var renamed = input[1]
        renamed.id = "call00001"
        #expect(output == [input[0], renamed])
    }

    @Test("A call written as text without an ID gets one that is free in the batch")
    func textCallWithoutID() {
        let text = """
        ```json
        [{"name": "grep"}, {"id": "call00001", "name": "git"}]
        ```
        """
        let parsed = ToolCallParser.extractToolCallsFromText(text)
        #expect(parsed.map(\.id) == ["", "call00001"])
        let assigned = ToolCallIDs.assigningUniqueIDs(to: parsed, usedIDs: [])
        #expect(assigned.map(\.id) == ["call00002", "call00001"])
    }

    @Test("The planner tells repeated and empty IDs apart afterwards")
    func plannerSeesDistinctCalls() {
        let assigned = ToolCallIDs.assigningUniqueIDs(to: calls(["a", "a", "", ""]), usedIDs: [])
        let plan = ToolCallPlanner.plan(
            calls: assigned,
            advertisedToolNames: ["read_file"],
            sessionMode: .explore,
            historyForTurn: [:],
            isSerial: { _ in false },
            isMutating: { _ in false }
        )
        #expect(plan.nameByCallID.count == assigned.count)
        #expect(plan.parallelCalls.count == assigned.count)
        #expect(Set(plan.parallelCalls.map(\.id)).count == assigned.count)
    }
}
