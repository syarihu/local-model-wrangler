import Foundation

/// `bench/analyze.sh` を Swift で再実装したもの。集計結果を文字列で返し、ファイル
/// にも書き出す。jq + bash に依存しない分、アプリ単体で完結する利点がある (= 配布先
/// 環境に jq がなくても動く)。出力フォーマットは analyze.sh と一致させて、CLI と
/// ボタン経路のどちらで集計しても同じレポートが得られるようにしてある。
///
/// メソッドはあえて `nonisolated` (actor isolation を持たない) にしてあり、
/// `BenchRunnerService` が `await` で呼ぶと自動的に MainActor の外へ逃げる。
/// `agent.jsonl` が数 MB〜十数 MB に育っているケースでも、UI スレッドを止めずに
/// ファイル I/O + 集計を裏で回せる。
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

    /// `analyzeAndWrite` の結果。出力ファイル URL と、`expectedRuns` との不一致が
    /// あったかどうかを返す。呼び出し側 (BenchRunnerService) は不一致時にレポート
    /// 文面 (`WARNING: ...`) だけでなく `lastError` 経路でも UI に通知する。
    struct Result {
        let outURL: URL
        let observedRuns: Int
        let expectedRuns: Int?
        var hasMismatch: Bool {
            if let expected = expectedRuns { return expected != observedRuns }
            return false
        }
    }

    /// 集計してテキストファイルに保存。戻り値は出力ファイルの URL + 観測 run 数。
    /// `benchRunID` を渡すとその run_id 一致のイベントだけを集計対象にする
    /// (= 同じ slug でも過去ベンチの累積を切り落とす境界)。`expectedRuns` を
    /// 渡すと、実 run 数との不一致を warning ヘッダとしてレポートに記録する。
    /// `baseDirectoryURL` は呼び出し側で MainActor から resolve して渡す。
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
        // parseEvents は cancel を検知すると `[]` を返してくるが、それを「対象
        // 0 件」エラーに変換すると UI が「失敗」alert を出してしまう。empty
        // 判定より先に cancel 状態を再確認して、cancel 経路は CancellationError
        // で親 Task に素直に伝播させる。
        try Task.checkCancellation()
        if runs.isEmpty {
            throw NSError(
                domain: "BenchAnalyzer",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "対象 run が見つからない (slug=\(slug))"]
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
                userInfo: [NSLocalizedDescriptionKey: "ログが見つからない: \(logURL.path)"]
            )
        }
        let data = try Data(contentsOf: logURL)
        guard let text = String(data: data, encoding: .utf8) else {
            throw NSError(
                domain: "BenchAnalyzer",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "ログ読み込み失敗"]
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
        // ベンチを cancel した時に巨大 jsonl の行ループ途中でも抜けられるように、
        // 一定行ごとに `Task.isCancelled` を見る。`enumerateLines` の closure からは
        // throw できないので boolean フラグで抜ける。1024 行間隔は I/O bound な
        // ループ内のオーバーヘッドを意識しつつ、cancel 応答性 (= 数十 ms 単位) を
        // 保つトレードオフ。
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
            // run_id 指定があれば一致するもののみ。指定無しの場合は slug 単独
            // フィルタ (= 旧来の analyze.sh 互換動作) にフォールバック。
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
        // analyze.sh は jq の `group_by(.turn_id)` でソートされた turn_id 順に並ぶ。
        // BenchAnalyzer の出力をスクリプト版と diff 可能にするため、同じく
        // turn_id (= UUID 文字列) の昇順で並べる。
        let sortedKeys = groups.keys.sorted()
        return sortedKeys.compactMap { key -> RunSummary? in
            guard let group = groups[key], !group.isEmpty else { return nil }
            let ttfts: [Int] = group.compactMap { ($0["first_byte_ms"] as? NSNumber)?.intValue }
            let missing = group.count - ttfts.count
            let sorted = ttfts.sorted()
            let count = sorted.count
            let median = count >= 1 ? sorted[count / 2] : 0
            // p95 = ceil(0.95 * count) - 1: count<10 では実質 max 付近 (補間する母数が無い)。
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
            // run の取りこぼしは「集計が静かにずれる」事故を生むので、レポート
            // 冒頭で目立つ警告として残す。UI 側は別経路 (lastError) でも知らせる。
            lines.append("WARNING: expected \(expected) runs, observed \(runs.count) (一部 run が JSONL に書かれていない可能性)")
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
                "nudge=\(run.nudgeRounds)",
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

    /// jq 互換の数値文字列化。jq は整数値を `5` のように小数なしで出力するが、
    /// Swift の `String(Double)` はデフォルト `5.0` を出すのでそのままだと
    /// analyze.sh と diff が出る。値が整数なら整数表記、そうでなければ最大限
    /// 簡潔な小数表記 (`%g`) を使う。
    private static func formatJqNumber(_ value: Double) -> String {
        if value == value.rounded() {
            return String(Int(value))
        }
        return String(format: "%g", value)
    }
}
