import Foundation
import Model

/// Call rejected before execution (e.g. unadvertised tool or duplicate call),
/// bundled with its immediate outcome and logging reason.
public struct SuppressedCall: Sendable, Equatable {
    public let call: ToolInvocation
    public let outcome: ToolOutcome
    public let reason: String

    public init(call: ToolInvocation, outcome: ToolOutcome, reason: String) {
        self.call = call
        self.outcome = outcome
        self.reason = reason
    }
}

/// Result of planning a batch of tool calls before execution.
public struct ToolCallPlan: Sendable, Equatable {
    /// Calls rejected as unadvertised or duplicate, paired with immediate outcomes and logging reasons.
    public let suppressedOutcomes: [SuppressedCall]
    /// Calls partitioned into the parallel execution lane.
    public let parallelCalls: [ToolInvocation]
    /// Calls partitioned into the serial execution lane (mutating or approval-requiring).
    public let serialCalls: [ToolInvocation]
    /// Whether any call in `parallelCalls` or `serialCalls` is mutating.
    public let batchHasMutation: Bool
    /// Map of callID to canonical signature.
    public let signatureByCallID: [String: String]
    /// Map of callID to tool name.
    public let nameByCallID: [String: String]

    public init(
        suppressedOutcomes: [SuppressedCall],
        parallelCalls: [ToolInvocation],
        serialCalls: [ToolInvocation],
        batchHasMutation: Bool,
        signatureByCallID: [String: String],
        nameByCallID: [String: String]
    ) {
        self.suppressedOutcomes = suppressedOutcomes
        self.parallelCalls = parallelCalls
        self.serialCalls = serialCalls
        self.batchHasMutation = batchHasMutation
        self.signatureByCallID = signatureByCallID
        self.nameByCallID = nameByCallID
    }
}

/// Pre-execution planning, allowlist gating, and deduplication for conversational tool calls.
public enum ToolCallPlanner {
    /// Builds a canonical signature for deduplication.
    /// Dict keys in `argumentsJSON` are deterministically sorted via `[.sortedKeys]`
    /// to guarantee KV cache and hash stability.
    public static func canonicalSignature(name: String, argumentsJSON: String) -> String {
        if let data = argumentsJSON.data(using: .utf8),
           var parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            parsed.removeValue(forKey: "_turn_id")
            parsed.removeValue(forKey: "_target_ids")
            if let canon = try? JSONSerialization.data(withJSONObject: parsed, options: [.sortedKeys]),
               let str = String(data: canon, encoding: .utf8) {
                return "\(name)::\(str)"
            }
        }
        return "\(name)::\(argumentsJSON)"
    }

    /// Default deduplication guidance suggesting offset/limit pagination for `read_file`
    /// or general non-repetition advice for other tools.
    public static func defaultDedupGuidance(name: String, argumentsJSON: String) -> String {
        if name == "read_file" {
            let path = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)))
                .flatMap { ($0 as? [String: Any])?["path"] as? String } ?? "<path>"
            return "To read MORE of this file you MUST add `offset` (1-indexed start line) "
                + "and `limit` (line count) to the arguments — the same args without `offset` "
                + "always return the same chunk. Example: "
                + "{\"path\":\"\(path)\",\"offset\":201,\"limit\":200}. "
                + "The prior result's header shows which lines you already have."
        }
        return "Do NOT repeat — refer to the prior tool result above. "
            + "If you need different information, change the arguments or pick a different tool."
    }

    /// Plans a batch of tool invocations: enforces the advertised tool allowlist,
    /// performs intra-batch and cross-round deduplication, and partitions into parallel and serial lanes.
    public static func plan(
        calls: [ToolInvocation],
        advertisedToolNames: Set<String>,
        sessionMode: SessionMode,
        historyForTurn: [String: String],
        isSerial: @Sendable (String) -> Bool,
        isMutating: @Sendable (String) -> Bool,
        dedupGuidance: (@Sendable (String, String) -> String)? = nil
    ) -> ToolCallPlan {
        let guidanceProvider = dedupGuidance ?? defaultDedupGuidance
        var signatureByCallID: [String: String] = [:]
        var nameByCallID: [String: String] = [:]
        var seenThisBatch: Set<String> = []
        var suppressed: [SuppressedCall] = []
        var toExecute: [ToolInvocation] = []

        for call in calls {
            let signature = canonicalSignature(name: call.name, argumentsJSON: call.arguments)
            signatureByCallID[call.id] = signature
            nameByCallID[call.id] = call.name

            // First line of defense: reject tools not advertised this turn.
            if !advertisedToolNames.contains(call.name) {
                let modeLabel = sessionMode.rawValue.uppercased()
                let msg = "Error: tool '\(call.name)' is not available in this session "
                    + "(mode = \(modeLabel)). Available tools were provided in this turn's "
                    + "function-calling list — use only those names. Do NOT invent or guess "
                    + "tool names that are not in that list."
                let outcome = ToolOutcome(callID: call.id, text: msg, isError: true)
                suppressed.append(SuppressedCall(call: call, outcome: outcome, reason: "tool_not_advertised"))
                continue
            }

            // Deduplication: check prior rounds in this turn, or earlier in the same batch.
            let priorFromHistory = historyForTurn[signature]
            let inSameBatch = seenThisBatch.contains(signature)
            if priorFromHistory != nil || inSameBatch {
                let scope = inSameBatch
                    ? "earlier in this same parallel batch"
                    : "earlier in this turn"
                let priorChars = priorFromHistory?.count ?? 0
                let priorChunk = priorChars > 0 ? " (prior result was \(priorChars) chars)" : ""
                let guidance = guidanceProvider(call.name, call.arguments)
                let msg = "Error: this exact \(call.name) call was already issued \(scope)"
                    + "\(priorChunk). Repeating the identical call returns the same result. "
                    + guidance
                let outcome = ToolOutcome(callID: call.id, text: msg, isError: true)
                suppressed.append(SuppressedCall(call: call, outcome: outcome, reason: "duplicate_tool_call"))
            } else {
                seenThisBatch.insert(signature)
                toExecute.append(call)
            }
        }

        let batchHasMutation = toExecute.contains { isMutating($0.name) }
        let parallelCalls = toExecute.filter { !isSerial($0.name) }
        let serialCalls = toExecute.filter { isSerial($0.name) }

        return ToolCallPlan(
            suppressedOutcomes: suppressed,
            parallelCalls: parallelCalls,
            serialCalls: serialCalls,
            batchHasMutation: batchHasMutation,
            signatureByCallID: signatureByCallID,
            nameByCallID: nameByCallID
        )
    }
}
