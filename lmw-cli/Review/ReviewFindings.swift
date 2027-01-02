import Foundation

struct ReviewFinding: Codable, Equatable {
    enum Severity: String, Codable, CaseIterable {
        case high
        case medium
        case low

        init?(word: String) {
            switch word.lowercased() {
            case "high", "critical": self = .high
            case "medium", "moderate", "warning": self = .medium
            case "low", "minor", "info", "nit": self = .low
            default: return nil
            }
        }
    }

    var file: String
    var line: Int?
    var severity: Severity
    var reason: String

    /// The finding in the reply format.
    var text: String {
        let location = line.map { "\(file):\($0)" } ?? file
        return "- [\(severity.rawValue)] \(location) — \(reason)"
    }

    /// Duplicates removed, most severe first and otherwise as found.
    static func sorted(_ findings: [ReviewFinding]) -> [ReviewFinding] {
        var unique: [ReviewFinding] = []
        for finding in findings where !unique.contains(finding) {
            unique.append(finding)
        }
        return Severity.allCases.flatMap { severity in unique.filter { $0.severity == severity } }
    }
}

/// What one reply says. The parsing is tolerant: local models vary in how they
/// follow a format.
struct ReviewReply {
    var findings: [ReviewFinding] = []
    /// Lines that look like findings but could not be read.
    var unparsed: [String] = []
    var saidNoFindings = false
    /// Only as the last line.
    var saidDone = false

    /// A reply that fails this may have lost findings, so it never counts as clean.
    var isComplete: Bool {
        saidDone && (!findings.isEmpty || saidNoFindings) && unparsed.isEmpty
    }

    /// `messages` are the assistant messages of a turn. Only the last one says
    /// that the reply is finished: the model writes the others before tool calls.
    init(messages: [String]) {
        let replies = messages
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { ReviewReply($0) }
        findings = replies.flatMap(\.findings)
        unparsed = replies.flatMap(\.unparsed)
        saidNoFindings = replies.last?.saidNoFindings ?? false
        saidDone = replies.last?.saidDone ?? false
    }

    init(_ text: String) {
        var inFence = false
        var open: (line: String, finding: ReviewFinding)?
        func close() {
            guard let (line, finding) = open else { return }
            open = nil
            if finding.reason.isEmpty {
                unparsed.append(line)
            } else {
                findings.append(finding)
            }
        }
        for line in ReviewDiff.lines(Data(text.utf8)) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                saidDone = false
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                close()
                inFence.toggle()
                continue
            }
            if inFence {
                continue
            }
            switch Self.marker(trimmed) {
            case "NO FINDINGS":
                close()
                saidNoFindings = true
            case "REVIEW DONE":
                close()
                saidDone = true
            default:
                if let (word, rest) = Self.findingStart(trimmed) {
                    close()
                    if let finding = Self.finding(severity: word, rest: rest) {
                        open = (trimmed, finding)
                    } else {
                        unparsed.append(trimmed)
                    }
                } else if !trimmed.isEmpty, line.first?.isWhitespace == true, var current = open {
                    current.finding.reason += (current.finding.reason.isEmpty ? "" : " ") + trimmed
                    open = current
                } else {
                    close()
                }
            }
        }
        close()
    }

    private static func marker(_ line: String) -> String {
        line.trimmingCharacters(in: CharacterSet(charactersIn: "*_`#>-•.:! "))
            .replacingOccurrences(of: "*", with: "")
            .uppercased()
    }

    /// The bracketed word and what follows, for a line that starts like a finding.
    /// Without a bullet the word must be a severity.
    private static func findingStart(_ line: String) -> (word: String, rest: String)? {
        // A bullet with the severity but no brackets, if it names a location.
        let plain = /^(?:[-*•]|\d+[.)])\s+[*_`]*([A-Za-z]+)[*_`:]*\s+(\S.*:\d+.*)$/
        if let match = line.wholeMatch(of: plain), ReviewFinding.Severity(word: String(match.1)) != nil {
            return (String(match.1), String(match.2))
        }
        let pattern = /^((?:[-*•]|\d+[.)])\s+)?[*_`]*\[[*_`]*([A-Za-z]+)[*_`]*\](.*)$/
        guard let match = line.wholeMatch(of: pattern) else { return nil }
        let word = String(match.2)
        guard match.1 != nil || ReviewFinding.Severity(word: word) != nil else { return nil }
        return (word, String(match.3))
    }

    private static func finding(severity word: String, rest: String) -> ReviewFinding? {
        guard let severity = ReviewFinding.Severity(word: word) else { return nil }
        // Closing decoration of the severity. A path may start with `_`.
        let rest = String(rest.trimmingPrefix(/(?:[*:\s]|_+(?=\s))*/))
        let numbered = /^(.+?):(\d+)(?:[-–]\d+)?(?::\d+)?[`*_]*\s*(?:(?:—|–|:|-(?=\s))\s*(.*))?$/
        let unnumbered = /^(.+?)(?:\s*[—–]|\s+-(?=\s)|:(?=\s))\s*(.*)$/
        let path: Substring
        let line: Int?
        let reason: Substring
        // A dash with space around it separates; without, it is part of a name.
        if let match = rest.wholeMatch(of: numbered), !match.1.contains(/\s[-—–]|[-—–]\s/) {
            (path, line, reason) = (match.1, Int(match.2), match.3 ?? "")
        } else if let match = rest.wholeMatch(of: unnumbered), !match.1.contains(/:\d/) {
            (path, line, reason) = (match.1, nil, match.2)
        } else {
            return nil
        }
        let file = path.trimmingCharacters(in: CharacterSet(charactersIn: "*` "))
        guard !file.isEmpty else { return nil }
        return ReviewFinding(
            file: file,
            line: line,
            severity: severity,
            reason: reason.trimmingCharacters(in: CharacterSet(charactersIn: "* "))
        )
    }
}
