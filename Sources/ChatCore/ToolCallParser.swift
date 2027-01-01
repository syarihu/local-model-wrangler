import Foundation
import Model

/// Parses tool calls that a model wrote as plain text (markdown JSON / <tool_call> XML tags)
/// instead of using the structured tool_calls API field.
public enum ToolCallParser: Sendable {
    /// Parse tool calls that the model wrote as plain text (markdown JSON / <tool_call> tags)
    /// instead of using the tool_calls API field.
    public static func extractToolCallsFromText(_ text: String) -> [ToolInvocation] {
        var calls: [ToolInvocation] = []

        // Markdown code fences: ```json ... ``` or ``` ... ```
        let fencePattern = "```(?:json|tool_call|tool_calls)?\\s*\\n([\\s\\S]*?)```"
        if let regex = try? NSRegularExpression(pattern: fencePattern) {
            let nsText = text as NSString
            let range = NSRange(location: 0, length: nsText.length)
            for match in regex.matches(in: text, range: range) where match.numberOfRanges >= 2 {
                let block = nsText.substring(with: match.range(at: 1))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let data = block.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) {
                    calls.append(contentsOf: extractCalls(from: parsed))
                }
            }
        }

        // <tool_call>{...}</tool_call> tags
        let xmlPattern = "<tool_call>\\s*([\\s\\S]*?)\\s*</tool_call>"
        if let regex = try? NSRegularExpression(pattern: xmlPattern) {
            let nsText = text as NSString
            let range = NSRange(location: 0, length: nsText.length)
            for match in regex.matches(in: text, range: range) where match.numberOfRanges >= 2 {
                let inner = nsText.substring(with: match.range(at: 1))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let data = inner.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) {
                    calls.append(contentsOf: extractCalls(from: parsed))
                }
            }
        }

        return calls
    }

    private static func extractCalls(from object: Any) -> [ToolInvocation] {
        if let array = object as? [[String: Any]] {
            return array.compactMap { makeToolInvocation(from: $0) }
        }
        if let dict = object as? [String: Any] {
            if let toolCalls = dict["tool_calls"] as? [[String: Any]] {
                return toolCalls.compactMap { makeToolInvocation(from: $0) }
            }
            if let call = makeToolInvocation(from: dict) {
                return [call]
            }
        }
        return []
    }

    private static func makeToolInvocation(from dict: [String: Any]) -> ToolInvocation? {
        // Names appear under several different keys depending on the model.
        let nestedFunction = dict["function"] as? [String: Any]
        guard let name = (dict["name"] as? String)
            ?? (dict["tool"] as? String)
            ?? (nestedFunction?["name"] as? String)
        else { return nil }

        var argsJSON = "{}"
        let argsValue = dict["arguments"] ?? dict["parameters"] ?? dict["args"] ?? nestedFunction?["arguments"]
        if let argsDict = argsValue as? [String: Any] {
            // CLAUDE.md convention: JSONSerialization must always use
            // `.sortedKeys`. If key order varies for the same arguments, the
            // `assistant.toolCalls[].arguments` history bytes aren't stable
            // across turns and break the prompt cache prefix.
            if let data = try? JSONSerialization.data(withJSONObject: argsDict, options: [.sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                argsJSON = str
            }
        } else if let argsStr = argsValue as? String {
            argsJSON = argsStr
        }

        // Left empty when missing: `ToolCallIDs` assigns one that is free in the session.
        let id = (dict["id"] as? String) ?? ""
        return ToolInvocation(
            id: id,
            name: name,
            arguments: argsJSON,
            resultText: nil,
            isError: false
        )
    }
}
