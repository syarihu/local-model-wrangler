import Foundation

/// A Swift reimplementation of `bench/analyze.sh`. Returns the aggregated
/// result as a string and also writes it to a file. By not depending on
/// jq + bash, it is self-contained in the app (= works even where the
/// distribution target has no jq). The output format matches analyze.sh so
/// that aggregating via either the CLI or the button path yields the same
/// report.
///
/// The methods are deliberately `nonisolated` (no actor isolation), so when
/// `BenchRunnerService` calls them with `await` they automatically run off the
/// MainActor. Even when `agent.jsonl` has grown to several to tens of MB, the
/// file I/O + aggregation can run in the background without stalling the UI
/// thread.
enum BenchAnalyzer {
    struct RunSummary {
        let turnID: String
        let rounds: Int
        let medianTTFTms: Int
        let p95TTFTms: Int
        let maxTTFTms: Int
        let spikeRoundsOver30s: Int
        let firstByteMissingCount: Int
        let finalPromptBytes: Int
        let finalToolResultBytesTotal: Int
        let payloadHashCount: Int
        let nudgeRounds: Int
    }

    /// The result of `analyzeAndWrite`. Returns the output file URL and whether
    /// there was a mismatch against `expectedRuns`. The caller
    /// (BenchRunnerService) notifies the UI on mismatch not only via the report
    /// text (`WARNING: ...`) but also through the `lastError` path.
    struct Result {
        let outURL: URL
        let observedRuns: Int
        let expectedRuns: Int?
        var hasMismatch: Bool {
            if let expected = expectedRuns { return expected != observedRuns }
            return false
        }
    }

    /// Aggregates and saves to a text file. Returns the output file URL +
    /// observed run count. Passing `benchRunID` restricts aggregation to events
    /// matching that run_id (= a boundary that cuts off the accumulation of
    /// past benches even under the same slug). Passing `expectedRuns` records
    /// any mismatch against the actual run count as a warning header in the
    /// report. `baseDirectoryURL` is resolved by the caller on the MainActor
    /// and passed in.
    @discardableResult
    static func analyzeAndWrite(
        slug: String,
        benchRunID: UUID? = nil,
        baseDirectoryURL: URL,
        expectedRuns: Int? = nil
    ) async throws -> Result {
        try Task.checkCancellation()
        let logURL = baseDirectoryURL
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("agent.jsonl")
        let runs = try analyze(slug: slug, benchRunID: benchRunID, logURL: logURL)
        // parseEvents returns `[]` when it detects cancellation, but turning
        // that into a "0 targets" error would make the UI show a "failure"
        // alert. Re-check the cancellation state before the empty check so the
        // cancel path propagates cleanly to the parent Task as a
        // CancellationError.
        try Task.checkCancellation()
        if runs.isEmpty {
            throw NSError(
                domain: "BenchAnalyzer",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: L10n.benchErrorNoRunsFound(slug)]
            )
        }
        let report = formatReport(
            slug: slug,
            logURL: logURL,
            runs: runs,
            expectedRuns: expectedRuns
        )
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let outURL = logURL.deletingLastPathComponent()
            .appendingPathComponent("bench-results-\(slug)-\(stamp).txt")
        try report.write(to: outURL, atomically: true, encoding: .utf8)
        return Result(outURL: outURL, observedRuns: runs.count, expectedRuns: expectedRuns)
    }

    static func analyze(
        slug: String,
        benchRunID: UUID? = nil,
        logURL: URL
    ) throws -> [RunSummary] {
        guard FileManager.default.fileExists(atPath: logURL.path) else {
            throw NSError(
                domain: "BenchAnalyzer",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: L10n.benchErrorLogNotFound(logURL.path)]
            )
        }
        let data = try Data(contentsOf: logURL)
        guard let text = String(data: data, encoding: .utf8) else {
            throw NSError(
                domain: "BenchAnalyzer",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: L10n.benchErrorLogReadFailed]
            )
        }
        let events = parseEvents(text, slug: slug, benchRunID: benchRunID)
        try Task.checkCancellation()
        return summarize(events: events)
    }

    // MARK: - Parsing

    private static func parseEvents(
        _ text: String,
        slug: String,
        benchRunID: UUID?
    ) -> [[String: Any]] {
        var out: [[String: Any]] = []
        let runIDString = benchRunID?.uuidString
        // Check `Task.isCancelled` every so many lines so a bench cancel can
        // break out mid-loop even over a huge jsonl. `enumerateLines`' closure
        // can't throw, so we bail via a boolean flag. The 1024-line interval is
        // a trade-off that keeps overhead low in this I/O-bound loop while
        // preserving cancel responsiveness (= tens-of-ms granularity).
        var lineIndex = 0
        var cancelled = false
        text.enumerateLines { line, stop in
            lineIndex &+= 1
            if lineIndex & 0x3FF == 0, Task.isCancelled {
                cancelled = true
                stop = true
                return
            }
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            guard (obj["kind"] as? String) == "stream_round",
                  (obj["bench_slug"] as? String) == slug else { return }
            // If a run_id is specified, keep only matching ones. Without one,
            // fall back to slug-only filtering (= the legacy analyze.sh behavior).
            if let want = runIDString {
                guard (obj["bench_run_id"] as? String) == want else { return }
            }
            out.append(obj)
        }
        if cancelled { return [] }
        return out
    }

    // MARK: - Summarize

    private static func summarize(events: [[String: Any]]) -> [RunSummary] {
        let groups = Dictionary(grouping: events) { ($0["turn_id"] as? String) ?? "" }
        // analyze.sh orders by turn_id sorted via jq's `group_by(.turn_id)`.
        // To keep BenchAnalyzer's output diffable against the script version,
        // sort the same way: ascending by turn_id (= UUID string).
        let sortedKeys = groups.keys.sorted()
        return sortedKeys.compactMap { key -> RunSummary? in
            guard let group = groups[key], !group.isEmpty else { return nil }
            let ttfts: [Int] = group.compactMap { ($0["first_byte_ms"] as? NSNumber)?.intValue }
            let missing = group.count - ttfts.count
            let sorted = ttfts.sorted()
            let count = sorted.count
            let median = count >= 1 ? sorted[count / 2] : 0
            // p95 = ceil(0.95 * count) - 1: for count<10 this lands near max (no sample size to interpolate).
            let p95: Int = count >= 1 ? sorted[((count * 95 + 99) / 100) - 1] : 0
            let maxValue = sorted.last ?? 0
            let spikes = ttfts.filter { $0 > 30000 }.count
            let last = group.last ?? [:]
            let finalPromptBytes = (last["prompt_bytes"] as? NSNumber)?.intValue ?? 0
            let finalToolBytes = (last["tool_result_bytes_total"] as? NSNumber)?.intValue ?? 0
            let payloadHashes = Set(group.compactMap { $0["payload_hash"] as? String })
            let nudge = group.filter { ($0["nudge_present"] as? Bool) == true }.count
            return RunSummary(
                turnID: key,
                rounds: group.count,
                medianTTFTms: median,
                p95TTFTms: p95,
                maxTTFTms: maxValue,
                spikeRoundsOver30s: spikes,
                firstByteMissingCount: missing,
                finalPromptBytes: finalPromptBytes,
                finalToolResultBytesTotal: finalToolBytes,
                payloadHashCount: payloadHashes.count,
                nudgeRounds: nudge
            )
        }
    }

    // MARK: - Format

    static func formatReport(
        slug: String,
        logURL: URL,
        runs: [RunSummary],
        expectedRuns: Int? = nil
    ) -> String {
        var lines: [String] = []
        lines.append("== bench_slug: \(slug) ==")
        lines.append("log: \(logURL.path)")
        if let expected = expectedRuns, expected != runs.count {
            // A dropped run causes a "silently skewed aggregate" accident, so
            // leave a prominent warning at the top of the report. The UI also
            // signals it via a separate path (lastError).
            lines.append("WARNING: expected \(expected) runs, observed \(runs.count) (some runs may not have been written to the JSONL)")
        }
        lines.append("")
        for run in runs {
            let head = String(run.turnID.prefix(8)) + "…"
            lines.append([
                head,
                "rounds=\(run.rounds)",
                "median=\(run.medianTTFTms)ms",
                "p95=\(run.p95TTFTms)ms",
                "max=\(run.maxTTFTms)ms",
                "spikes>30s=\(run.spikeRoundsOver30s)",
                "missing_first_byte=\(run.firstByteMissingCount)",
                "final_prompt=\(run.finalPromptBytes)B",
                "final_tool=\(run.finalToolResultBytesTotal)B",
                "nudge=\(run.nudgeRounds)"
            ].joined(separator: "  "))
        }
        lines.append("")
        lines.append("== aggregate across runs ==")
        let runCount = runs.count
        let totalRounds = runs.map(\.rounds).reduce(0, +)
        let medians = runs.map(\.medianTTFTms).sorted()
        let maxes = runs.map(\.maxTTFTms).sorted()
        let roundDist = runs.map(\.rounds).sorted()
        let totalSpikes = runs.map(\.spikeRoundsOver30s).reduce(0, +)
        let totalMissing = runs.map(\.firstByteMissingCount).reduce(0, +)
        let emptyRuns = runs.filter { $0.firstByteMissingCount > 0 }.count
        let avgRounds = runCount > 0 ? Double(totalRounds) / Double(runCount) : 0.0
        let medianMedian = medians[runCount / 2]
        let medianMax = maxes[runCount / 2]
        let spikePct = totalRounds > 0 ? (totalSpikes * 100) / totalRounds : 0
        let emptyPct = runCount > 0 ? (emptyRuns * 100) / runCount : 0

        lines.append("runs:                \(runCount)")
        lines.append("-- core metrics --")
        lines.append("median(median TTFT): \(medianMedian)ms")
        lines.append("median(max TTFT):    \(medianMax)ms")
        lines.append("avg rounds/run:      \(formatJqNumber(avgRounds))")
        lines.append("rounds (min..max):   \(roundDist.first ?? 0)..\(roundDist.last ?? 0)")
        lines.append("-- pathology metrics --")
        lines.append("spike>30s rate:      \(totalSpikes)/\(totalRounds) rounds (\(spikePct)%)")
        lines.append("empty-response rate: \(emptyRuns)/\(runCount) runs (\(emptyPct)%)")
        lines.append("missing first byte:  \(totalMissing) rounds total")
        return lines.joined(separator: "\n") + "\n"
    }

    /// jq-compatible number stringification. jq prints integer values without
    /// a fraction (like `5`), but Swift's `String(Double)` defaults to `5.0`,
    /// which would diff against analyze.sh. Use integer notation when the value
    /// is integral, otherwise the most compact decimal notation (`%g`).
    private static func formatJqNumber(_ value: Double) -> String {
        if value == value.rounded() {
            return String(Int(value))
        }
        return String(format: "%g", value)
    }
}
