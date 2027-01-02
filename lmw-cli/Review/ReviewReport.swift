import Foundation

/// The outcome of `lmw review`, printed as it is for `--format json`.
struct ReviewReport: Codable {
    var base: String?
    var head: String?
    var reason: String
    var findings: [ReviewFinding] = []
    var files = 0
    var skipped: [ReviewSkipped] = []
    var parts = 0
    /// 1-based.
    var incompleteParts: [Int] = []
    var acrossFilesIncomplete: Bool?
    var unparsed: [String] = []
    var elapsedMs: Int?
    var mode = "explore"
    var targets: [String] = []
    var error: String?

    var succeeded: Bool {
        ["completed", "no_changes", "nothing_to_review"].contains(reason)
    }

    func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard let data = try? encoder.encode(self),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }

    /// stdout of `--format plain`: the findings and nothing else. Only a
    /// completed review may say that there are none.
    var plainOutput: String {
        if findings.isEmpty {
            return reason == "completed" ? "No findings.\n" : ""
        }
        return findings.map { Repl.printable($0.text) + "\n" }.joined()
    }

    /// What was left out of the review, and why it stopped.
    var notes: [String] {
        var notes: [String] = []
        if reason == "no_changes" {
            notes.append("No changes to review")
        } else if reason == "nothing_to_review" {
            notes.append("Nothing to review: every changed file was skipped")
        }
        if !skipped.isEmpty {
            notes.append("Skipped: " + skipped.map { "\(Repl.printable($0.file)) (\($0.reason))" }.joined(separator: ", "))
        }
        if !incompleteParts.isEmpty {
            let numbers = incompleteParts.map(String.init).joined(separator: ", ")
            notes.append("Incomplete parts (not reviewed, or the reply could not be fully read): \(numbers) of \(parts)")
        }
        if acrossFilesIncomplete == true {
            notes.append("The check across files is incomplete")
        }
        notes += unparsed.map { "Could not read: " + Repl.printable($0) }
        if let error {
            notes.append(ServerStarter.printableLines(error))
        }
        return notes
    }

    /// The end of a pretty run. The replies were shown as they arrived, so the
    /// findings are listed again only when there were several.
    func summary(turns: Int) -> String {
        var lines: [String] = []
        if turns > 0 {
            let counts = ReviewFinding.Severity.allCases.map { severity in
                "\(findings.count { $0.severity == severity }) \(severity.rawValue)"
            }
            let state = succeeded ? "Review done" : "Review incomplete (\(reason))"
            lines.append("\(state): \(counts.joined(separator: ", "))")
        }
        if turns > 1 {
            lines += findings.map { Repl.printable($0.text) }
        }
        lines += notes
        return lines.map { $0 + "\n" }.joined()
    }
}
