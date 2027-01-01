import Foundation
import Model

/// Joins the fragments of streamed tool calls, keyed by their index in the response.
public struct ToolCallAccumulator: Sendable {
    private var callsByIndex: [Int: ToolInvocation] = [:]

    public init() {}

    public mutating func apply(index: Int, id: String?, name: String?, argumentsFragment: String?) {
        var call = callsByIndex[index] ?? ToolInvocation(id: "", name: "", arguments: "")
        // Later fragments may carry an empty ID, which must not erase the real one.
        if let id, !id.isEmpty { call.id = id }
        if let name { call.name = name }
        if let argumentsFragment { call.arguments += argumentsFragment }
        callsByIndex[index] = call
    }

    /// Calls in index order. One without an ID stays, as `ToolCallIDs` gives it
    /// one; one without a name cannot be run.
    public var finishedCalls: [ToolInvocation] {
        callsByIndex.keys.sorted()
            .compactMap { callsByIndex[$0] }
            .filter { !$0.name.isEmpty }
    }
}
