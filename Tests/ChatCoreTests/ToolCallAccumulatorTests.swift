@testable import ChatCore
import Foundation
import Model
import Testing

@Suite("ToolCallAccumulator")
struct ToolCallAccumulatorTests {
    @Test("A call whose ID never arrives is kept")
    func missingID() {
        var accumulator = ToolCallAccumulator()
        accumulator.apply(index: 0, id: nil, name: "grep", argumentsFragment: "{}")
        #expect(accumulator.finishedCalls == [ToolInvocation(id: "", name: "grep", arguments: "{}")])
    }

    @Test("A call with an empty ID is kept")
    func emptyID() {
        var accumulator = ToolCallAccumulator()
        accumulator.apply(index: 0, id: "", name: "grep", argumentsFragment: "{}")
        #expect(accumulator.finishedCalls.map(\.id) == [""])
    }

    @Test("An empty ID does not overwrite a received one")
    func emptyAfterReal() {
        var accumulator = ToolCallAccumulator()
        accumulator.apply(index: 0, id: "a", name: "grep", argumentsFragment: nil)
        accumulator.apply(index: 0, id: "", name: nil, argumentsFragment: "{}")
        #expect(accumulator.finishedCalls.map(\.id) == ["a"])
    }

    @Test("A call without a name is dropped")
    func emptyName() {
        var accumulator = ToolCallAccumulator()
        accumulator.apply(index: 0, id: "a", name: nil, argumentsFragment: "{}")
        accumulator.apply(index: 1, id: "b", name: "", argumentsFragment: "{}")
        #expect(accumulator.finishedCalls.isEmpty)
    }

    @Test("Fragments are merged per index")
    func merging() {
        var accumulator = ToolCallAccumulator()
        accumulator.apply(index: 0, id: "a", name: "grep", argumentsFragment: "{\"q\":")
        accumulator.apply(index: 0, id: nil, name: nil, argumentsFragment: "1}")
        #expect(accumulator.finishedCalls == [ToolInvocation(id: "a", name: "grep", arguments: "{\"q\":1}")])
    }

    @Test("Calls come out in index order")
    func indexOrder() {
        var accumulator = ToolCallAccumulator()
        accumulator.apply(index: 2, id: "c", name: "git", argumentsFragment: nil)
        accumulator.apply(index: 0, id: "a", name: "grep", argumentsFragment: nil)
        accumulator.apply(index: 1, id: "b", name: "gh", argumentsFragment: nil)
        #expect(accumulator.finishedCalls.map(\.id) == ["a", "b", "c"])
    }
}
