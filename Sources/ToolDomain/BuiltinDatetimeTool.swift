import Foundation

/// Builtin `current_datetime` tool that returns the current local date, time, day-of-week, and timezone.
public enum BuiltinDatetimeTool: BuiltinTool {
    public static let tool = MCPTool(
        name: "current_datetime",
        description: """
        Return the current local date, time, day-of-week, and timezone. \
        Local LLM training data lags by months or years, so DO NOT guess \
        the date — always call this tool when the user asks about today, \
        the current week, "this year", or anything time-relative. No \
        arguments required.
        """,
        inputSchema: [
            "type": "object",
            "properties": [:]
        ]
    )

    public static var tools: [MCPTool] {
        [tool]
    }

    public static func minimumSessionMode(for name: String) -> SessionMode? {
        handles(name) ? .explore : nil
    }

    public static func isMutating(name _: String) -> Bool {
        false
    }

    public static func isSerial(name _: String) -> Bool {
        false
    }

    public static func needsApproval(name _: String) -> Bool {
        false
    }

    public static func callTool(name _: String, arguments _: [String: Any]) async -> String {
        currentDatetimeOutput()
    }

    public static func currentDatetimeOutput(now: Date = Date(), timeZone: TimeZone = TimeZone.current) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        iso.timeZone = timeZone
        let isoString = iso.string(from: now)

        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = timeZone
        dayFormatter.dateFormat = "EEEE"
        let dayOfWeek = dayFormatter.string(from: now)

        let tzLabel = timeZone.localizedName(for: .shortStandard, locale: Locale(identifier: "en_US_POSIX")) ?? timeZone.identifier
        return "\(isoString)  \(dayOfWeek)  \(timeZone.identifier) (\(tzLabel))"
    }
}
