import Foundation
import Model

/// Policy and algorithms for budgeting `read_file` results across a single conversational round.
public enum RoundReadBudget {
    /// Combined byte budget for `read_file` results landing in the SAME round.
    /// A single read_file is already capped at 16KB, but several parallel reads
    /// pile their bytes into one prefill and spike that round's TTFT. Kept above
    /// one full 16KB read so a lone read is never trimmed — shrinking single
    /// reads regressed badly in bench (the model can't reliably re-target on a
    /// weak local model); this only flattens the concentration of a read burst.
    public static let defaultRoundBudget: Int = 24 * 1024

    /// Smallest body a trimmed read is allowed to keep. Guarantees `trimReadResult`
    /// always has room for its header + footer (so the result stays ≤ its
    /// allocation) and that a trimmed read still carries useful content even in a
    /// dense burst — at the cost of slightly overshooting the budget when many
    /// large reads land at once (an acceptable trade vs. emitting useless stubs).
    public static let defaultMinTrimmedBytes: Int = 4 * 1024

    /// Max-min fair trim of a round's successful `read_file` outcomes to
    /// `roundReadResultBudget`: smallest results are kept whole and the largest
    /// are head-truncated. Caller passes ONLY successful read_file outcomes.
    /// No-op unless ≥2 of them combine past the budget, so the model's read
    /// decisions and single reads are untouched — only a multi-read burst's
    /// prefill spike is flattened. The trimmed text is brand-new this round, so
    /// this never rewrites an existing message (the KV cache prefix stays intact).
    public static func apply(
        reads: [ToolOutcome],
        budget: Int = defaultRoundBudget,
        minTrimmedBytes: Int = defaultMinTrimmedBytes
    ) -> [ToolOutcome] {
        let total = reads.reduce(0) { $0 + $1.text.utf8.count }
        guard reads.count >= 2, total > budget else { return reads }

        var result = reads
        var remaining = budget
        var left = reads.count
        // Allocate to the smallest results first so they stay whole and the
        // budget concentrates on trimming the large ones.
        for idx in reads.indices.sorted(by: { reads[$0].text.utf8.count < reads[$1].text.utf8.count }) {
            let size = reads[idx].text.utf8.count
            let alloc = min(size, max(remaining / left, minTrimmedBytes))
            if size > alloc {
                result[idx] = ToolOutcome(
                    callID: reads[idx].callID,
                    text: trimReadResult(reads[idx].text, toBytes: alloc),
                    isError: false
                )
            }
            remaining -= alloc
            left -= 1
        }
        return result
    }

    /// Parse a `read_file` slice header line like
    /// `[read_file slice: lines 12–45 of 800 ...]` into (startLine, totalLines?).
    public static func parseSliceHeader(_ line: String) -> (start: Int, total: Int?)? {
        guard let lr = line.range(of: "lines ") else { return nil }
        guard let start = Int(line[lr.upperBound...].prefix(while: \.isNumber)) else { return nil }
        let total = line.range(of: " of ").flatMap {
            Int(line[$0.upperBound...].prefix(while: \.isNumber))
        }
        return (start, total)
    }

    /// Head-truncate a `read_file` result to ~`maxBytes`, keeping whole lines and
    /// re-emitting an ACCURATE slice header + a concrete next-offset hint. The
    /// original chunk's "lines 1–X" header / trailing hint are dropped and
    /// regenerated against the lines actually kept, so a follow-up offset/limit
    /// read continues from the right line (not the pre-trim X). `maxBytes` is
    /// guaranteed ≥ `minTrimmedBytes` by the caller, leaving room for the
    /// header + footer.
    public static func trimReadResult(_ text: String, toBytes maxBytes: Int) -> String {
        if text.utf8.count <= maxBytes { return text }
        var lines = text.components(separatedBy: "\n")
        var start = 1
        var total: Int?
        if let first = lines.first, first.hasPrefix("[read_file slice:"),
           let parsed = parseSliceHeader(first) {
            start = parsed.start
            total = parsed.total
            lines.removeFirst()
        }
        // Drop the original chunk's trailing hint + blank lines so they aren't
        // counted as body — otherwise endLine/nextOffset would run past the real
        // last line and reintroduce the offset-skip the header fix prevents.
        while let last = lines.last, last.isEmpty || last.hasPrefix("... (truncated") {
            lines.removeLast()
        }

        let reserve = 280 // room for the regenerated header + footer
        let bodyBudget = max(0, maxBytes - reserve)
        var used = 0
        var kept = 0
        for line in lines {
            let len = line.utf8.count + 1 // +1 for the newline
            if kept > 0, used + len > bodyBudget { break }
            used += len
            kept += 1
        }
        var body = lines[0 ..< kept].joined(separator: "\n")
        // A single pathological long line is kept (kept >= 1) even if it alone
        // exceeds the budget; hard-cap it at a UTF-8 boundary so the result still
        // honors maxBytes. offset/limit can't sub-line, so the model re-reads the
        // same line next time (with a full 16KB budget it usually then fits).
        var lineTruncated = false
        if body.utf8.count > bodyBudget {
            body = String(decoding: Array(body.utf8.prefix(bodyBudget)), as: UTF8.self)
            lineTruncated = true
        }
        let endLine = max(start, start + kept - 1)
        // If the last kept line was cut mid-line, point back at it rather than the
        // next line so its tail isn't skipped.
        let nextOffset = lineTruncated ? endLine : endLine + 1
        let totalDesc = total.map(String.init) ?? "?"
        let truncNote = lineTruncated ? "; last line truncated" : ""
        let header = "[read_file slice: lines \(start)–\(endLine) of \(totalDesc) "
            + "(trimmed to fit this round's combined read_file budget\(truncNote))]\n"
        let footer = "\n\n... (truncated for the round read budget. Continue with read_file "
            + "offset/limit, e.g. {\"offset\":\(nextOffset),\"limit\":200}.)"
        return header + body + footer
    }
}
