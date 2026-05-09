import AppKit
import SwiftUI

/// Renders LLM-style markdown for chat messages without a SPM dependency.
///
/// Splits the source on triple-backtick fences and renders:
/// - **code blocks** with monospaced text, an optional language label, and a
///   copy button
/// - **everything else** through `AttributedString(markdown:)` so inline
///   markdown (bold, italic, inline code, links) renders while preserving
///   paragraph whitespace
///
/// Tolerates partial input from a streaming response: an unterminated code
/// fence renders the trailing text as code so live-typed code looks right
/// before the closing fence arrives.
struct MarkdownText: View {
    let content: String
    @Environment(\.chatZoom) private var chatZoom

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(MarkdownText.cachedBlocks(content).enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 既定の本文フォントを `chatZoom` 経由でスケール。`renderInlineMarkdown`
        // の `Text(AttributedString(markdown:))` はこの環境フォントを採用する。
        // `renderHeading` の明示 `.font(...)` は子側で上書きされるので問題ない。
        .chatFont(.body)
    }

    @ViewBuilder
    private func blockView(_ block: Block) -> some View {
        switch block {
        case let .text(text):
            renderInlineMarkdown(text)
        case let .codeBlock(language, code):
            CodeBlockView(language: language, code: code)
        case let .list(items, ordered):
            listView(items: items, ordered: ordered)
        case let .heading(level, text):
            renderHeading(level: level, text: text)
        case let .table(headers, rows, alignments):
            tableView(headers: headers, rows: rows, alignments: alignments)
        }
    }

    private func renderInlineMarkdown(_ text: String) -> Text {
        Text(MarkdownText.cachedInlineAttributed(text))
    }

    private func renderHeading(level: Int, text: String) -> some View {
        // chatZoom.scale を反映した system font を直接構築。`.title2.bold()` 等の
        // SwiftUI Font shorthand は scale を乗算する API が無いので、pt を計算
        // して `.system(size:weight:)` を使う。pt は macOS 既定値。
        let basePts: CGFloat
        let weight: Font.Weight
        switch level {
        case 1:
            basePts = 17 // .title2 相当
            weight = .bold
        case 2:
            basePts = 15 // .title3 相当
            weight = .bold
        default:
            basePts = 13 // .headline 相当
            weight = .bold
        }
        let scaled = Font.system(size: basePts * chatZoom.scale, weight: weight)
        return renderInlineMarkdown(text)
            .font(scaled)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func listView(items: [String], ordered: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(ordered ? "\(idx + 1)." : "•")
                        .foregroundColor(.secondary)
                        .frame(minWidth: 16, alignment: .trailing)
                    renderInlineMarkdown(item)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func tableView(headers: [String], rows: [[String]], alignments: [TableAlignment]) -> some View {
        let columnCount = max(headers.count, rows.map(\.count).max() ?? 0)
        return VStack(alignment: .leading, spacing: 0) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(0..<columnCount, id: \.self) { col in
                        tableCell(
                            text: col < headers.count ? headers[col] : "",
                            alignment: alignment(at: col, in: alignments),
                            isHeader: true
                        )
                    }
                }
                Divider().gridCellColumns(columnCount)
                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    GridRow {
                        ForEach(0..<columnCount, id: \.self) { col in
                            tableCell(
                                text: col < row.count ? row[col] : "",
                                alignment: alignment(at: col, in: alignments),
                                isHeader: false
                            )
                        }
                    }
                    if rowIdx < rows.count - 1 {
                        Divider().gridCellColumns(columnCount)
                    }
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
            )
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func alignment(at col: Int, in alignments: [TableAlignment]) -> TableAlignment {
        col < alignments.count ? alignments[col] : .leading
    }

    @ViewBuilder
    private func tableCell(text: String, alignment: TableAlignment, isHeader: Bool) -> some View {
        let swiftUIAlignment: SwiftUI.Alignment = {
            switch alignment {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }()
        let textAlignment: TextAlignment = {
            switch alignment {
            case .leading: return .leading
            case .center: return .center
            case .trailing: return .trailing
            }
        }()
        renderInlineMarkdown(text)
            .multilineTextAlignment(textAlignment)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: swiftUIAlignment)
            .background(isHeader ? Color.secondary.opacity(0.12) : Color.clear)
            .fontWeight(isHeader ? .semibold : .regular)
    }

    // MARK: - Block parsing

    enum Block {
        case text(String)
        case codeBlock(language: String?, code: String)
        case list(items: [String], ordered: Bool)
        case heading(level: Int, text: String)
        case table(headers: [String], rows: [[String]], alignments: [TableAlignment])
    }

    enum TableAlignment {
        case leading
        case center
        case trailing
    }

    // MARK: - Cache

    /// ストリーミング中に他メッセージの body 再評価が走っても、内容が変わっていない
    /// メッセージは parse / Markdown 解析をスキップできるようにするキャッシュ。
    /// NSCache はメモリ圧で自動退避され、countLimit / totalCostLimit で上限も決まる。
    ///
    /// 旧設定 (countLimit 256 / 1024) では、長い会話で `scrollTo` が古い行を
    /// realize した時に entry が evict されてその場で `parseBlocks` /
    /// `AttributedString(markdown:)` が同期再実行され、スクロールジャンプ時の
    /// 一時停止 (= 「最新へ」押下フリーズの一因) になっていた。
    /// 1 メッセージ内の各 text block が 1 entry を消費する関係で inline 側は
    /// 数十倍のオーダーで膨らむため、count を桁違いに広げ、合算メモリ上限も
    /// `totalCostLimit` で押さえる構造に変えた (NSCache はメモリ圧でも evict する
    /// ので過大設定にはならない)。
    private nonisolated(unsafe) static let blocksCache: NSCache<NSString, CachedBlocks> = {
        let cache = NSCache<NSString, CachedBlocks>()
        cache.countLimit = 4096
        // ~50MB を上限に、各 entry の cost は元 source の文字数で近似する。
        cache.totalCostLimit = 50 * 1024 * 1024
        return cache
    }()

    private nonisolated(unsafe) static let inlineCache: NSCache<NSString, CachedAttributed> = {
        let cache = NSCache<NSString, CachedAttributed>()
        cache.countLimit = 16384
        cache.totalCostLimit = 50 * 1024 * 1024
        return cache
    }()

    fileprivate nonisolated static func cachedBlocks(_ source: String) -> [Block] {
        let key = source as NSString
        if let hit = blocksCache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = parseBlocks(source)
        blocksCache.setObject(CachedBlocks(parsed), forKey: key, cost: source.utf8.count)
        return parsed
    }

    fileprivate nonisolated static func cachedInlineAttributed(_ text: String) -> AttributedString {
        let key = text as NSString
        if let hit = inlineCache.object(forKey: key) {
            return hit.value
        }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        let value = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        inlineCache.setObject(CachedAttributed(value), forKey: key, cost: text.utf8.count)
        return value
    }

    /// assistant メッセージ完了時に呼ばれる前処理。バックグラウンドで `parseBlocks`
    /// と `AttributedString(markdown:)` を走らせてキャッシュに載せておく。
    /// ユーザーが履歴を上にスクロールして久しぶりにその行が realize された時、
    /// すでにキャッシュヒット状態になっていて MainActor 上での同期パースが
    /// 走らないようにするための事前ウォームアップ。`NSCache` は thread-safe で、
    /// `parseBlocks` / `AttributedString(markdown:)` も非 MainActor で安全。
    nonisolated static func prewarm(content: String) {
        // 軽量化: 既にキャッシュにあるならスキップ。
        let key = content as NSString
        if blocksCache.object(forKey: key) != nil {
            return
        }
        Task.detached(priority: .utility) {
            let blocks = cachedBlocks(content)
            // text block / heading の中身を inlineCache にも詰めておく。
            // 巨大 message でもまとめて 1 度パースするだけ。
            for block in blocks {
                switch block {
                case let .text(text):
                    _ = cachedInlineAttributed(text)
                case let .heading(_, text):
                    _ = cachedInlineAttributed(text)
                case let .list(items, _):
                    for item in items {
                        _ = cachedInlineAttributed(item)
                    }
                case let .table(headers, rows, _):
                    for cell in headers {
                        _ = cachedInlineAttributed(cell)
                    }
                    for row in rows {
                        for cell in row {
                            _ = cachedInlineAttributed(cell)
                        }
                    }
                case let .codeBlock(_, code):
                    // コード多めの履歴で「履歴を上にスクロール → コードブロック
                    // が realize される瞬間の `NSAttributedString` 構築」が同期で
                    // 走るのを避けるため、ここでも事前にキャッシュを温める。
                    // prewarm は `scale = 1.0` の既定倍率で温める。倍率変更後は
                    // 該当 scale 用の cache miss が起きるが、それは初回描画時に
                    // 同期で生成するので動作には影響しない。
                    _ = CodeBlockView.codeAttributed(code, scale: 1.0)
                }
            }
        }
    }

    private nonisolated static func parseBlocks(_ source: String) -> [Block] {
        var blocks: [Block] = []
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var idx = 0
        var textBuffer: [String] = []

        func flushText() {
            if !textBuffer.isEmpty {
                let joined = textBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty {
                    blocks.append(.text(joined))
                }
                textBuffer.removeAll()
            }
        }

        while idx < lines.count {
            let line = lines[idx]

            if line.hasPrefix("```") {
                flushText()
                let language = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                idx += 1
                var codeLines: [String] = []
                while idx < lines.count, !lines[idx].hasPrefix("```") {
                    codeLines.append(lines[idx])
                    idx += 1
                }
                blocks.append(.codeBlock(
                    language: language.isEmpty ? nil : language,
                    code: codeLines.joined(separator: "\n")
                ))
                if idx < lines.count { idx += 1 } // skip closing fence
                continue
            }

            if let (level, headingText) = parseHeading(line) {
                flushText()
                blocks.append(.heading(level: level, text: headingText))
                idx += 1
                continue
            }

            // Table: header row + separator row (e.g. `|---|:--:|`) + 0+ body rows.
            // GFM 仕様: header と delimiter の列数一致が必須。一致しないなら table
            // ではなく通常段落として扱う (列の黙殺/穴埋めはデータ破壊なので避ける)。
            // body 行は `padCells` で列数に揃える (足りなければ空セル、多ければ末尾切捨)
            // — これは GFM が許容している body 側の挙動。
            if idx + 1 < lines.count,
               line.contains("|"),
               let alignments = parseTableSeparator(lines[idx + 1]),
               let headerCells = parseTableRow(line),
               headerCells.count == alignments.count
            {
                flushText()
                var rows: [[String]] = []
                var rowIdx = idx + 2
                while rowIdx < lines.count, let cells = parseTableRow(lines[rowIdx]) {
                    rows.append(padCells(cells, to: alignments.count))
                    rowIdx += 1
                }
                blocks.append(.table(headers: headerCells, rows: rows, alignments: alignments))
                idx = rowIdx
                continue
            }

            if let firstItem = parseListItem(line) {
                flushText()
                var items: [String] = [firstItem.text]
                let ordered = firstItem.ordered
                idx += 1
                while idx < lines.count, let next = parseListItem(lines[idx]), next.ordered == ordered {
                    items.append(next.text)
                    idx += 1
                }
                blocks.append(.list(items: items, ordered: ordered))
                continue
            }

            textBuffer.append(line)
            idx += 1
        }
        flushText()
        return blocks
    }

    private nonisolated static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        guard line.hasPrefix("#") else { return nil }
        var level = 0
        for char in line {
            if char == "#" { level += 1 } else { break }
            if level > 6 { return nil }
        }
        guard level >= 1, level <= 6 else { return nil }
        let rest = line.dropFirst(level)
        guard rest.first == " " else { return nil }
        return (level, String(rest.dropFirst()).trimmingCharacters(in: .whitespaces))
    }

    /// パイプ区切りテーブル行をセル配列に分解する。先頭・末尾の余剰パイプは
    /// 取り除き、エスケープされた `\|` はリテラル `|` として残す。`|` を含まない
    /// 行は `nil`。
    /// バックスラッシュは直前 1 文字をエスケープする (`\\|` = リテラル `\` + 区切り `|`、
    /// `\|` = リテラル `|`)。先頭/末尾の余剰パイプ判定も「直前の連続バックスラッシュ
    /// 本数の偶奇」で行い、走査本体と判定基準を統一している。
    private nonisolated static func parseTableRow(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }

        // 先頭は単純に `|` なら除去 (行頭の `|` はバックスラッシュで escape できない位置)。
        var work = Substring(trimmed)
        if work.first == "|" { work = work.dropFirst() }
        // 末尾 `|` の直前バックスラッシュ本数が偶数 (0 含む) なら delimiter なので除去。
        if work.last == "|", !isCharEscaped(in: work, at: work.index(before: work.endIndex)) {
            work = work.dropLast()
        }

        var cells: [String] = []
        var current = ""
        var iter = work.makeIterator()
        while let ch = iter.next() {
            if ch == "\\" {
                if let next = iter.next() {
                    if next == "|" {
                        current.append("|")
                    } else {
                        current.append(ch)
                        current.append(next)
                    }
                } else {
                    current.append(ch)
                }
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    /// 指定位置の文字がバックスラッシュでエスケープされているか
    /// (= 直前の連続バックスラッシュ本数が奇数か) を返す。
    private nonisolated static func isCharEscaped(in s: Substring, at idx: Substring.Index) -> Bool {
        var count = 0
        var i = idx
        while i > s.startIndex {
            i = s.index(before: i)
            if s[i] == "\\" { count += 1 } else { break }
        }
        return count % 2 == 1
    }

    /// テーブルのセパレータ行 (e.g. `|:---|---:|:-:|`) を解析して列ごとの
    /// alignment を返す。構文不正なら `nil` を返して通常テキスト扱いに戻す。
    private nonisolated static func parseTableSeparator(_ line: String) -> [TableAlignment]? {
        guard let cells = parseTableRow(line), !cells.isEmpty else { return nil }
        var alignments: [TableAlignment] = []
        for raw in cells {
            let cell = raw.trimmingCharacters(in: .whitespaces)
            guard !cell.isEmpty else { return nil }
            let leadingColon = cell.hasPrefix(":")
            let trailingColon = cell.hasSuffix(":")
            let dashes = cell.dropFirst(leadingColon ? 1 : 0).dropLast(trailingColon ? 1 : 0)
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            switch (leadingColon, trailingColon) {
            case (true, true): alignments.append(.center)
            case (false, true): alignments.append(.trailing)
            default: alignments.append(.leading)
            }
        }
        return alignments
    }

    private nonisolated static func padCells(_ cells: [String], to count: Int) -> [String] {
        if cells.count >= count { return Array(cells.prefix(count)) }
        return cells + Array(repeating: "", count: count - cells.count)
    }

    private nonisolated static func parseListItem(_ line: String) -> (text: String, ordered: Bool)? {
        // Tolerate up to 3 leading spaces (markdown allows this without making it a sub-list).
        let stripped = line.drop(while: { $0 == " " })
        guard line.count - stripped.count <= 3 else { return nil }

        // Unordered: "- ", "* ", "+ "
        if let first = stripped.first, "-*+".contains(first) {
            let rest = stripped.dropFirst()
            if rest.first == " " {
                return (String(rest.dropFirst()), false)
            }
        }

        // Ordered: "12. " or "12) "
        var digitCount = 0
        for char in stripped {
            if char.isNumber { digitCount += 1 } else { break }
            if digitCount > 9 { return nil }
        }
        if digitCount > 0 {
            let afterDigits = stripped.dropFirst(digitCount)
            if let marker = afterDigits.first, marker == "." || marker == ")" {
                let afterMarker = afterDigits.dropFirst()
                if afterMarker.first == " " {
                    return (String(afterMarker.dropFirst()), true)
                }
            }
        }
        return nil
    }
}

/// AttributedString と Block 配列はどちらも値型なので、NSCache に載せるために
/// クラスでラップする。
private final class CachedBlocks {
    let blocks: [MarkdownText.Block]
    init(_ blocks: [MarkdownText.Block]) {
        self.blocks = blocks
    }
}

private final class CachedAttributed {
    let value: AttributedString
    init(_ value: AttributedString) {
        self.value = value
    }
}

// MARK: - Streaming-time renderer

/// ストリーミング中の assistant メッセージ向けの軽量描画。`MarkdownText` と違い、
/// インライン Markdown (太字・斜体・リスト・見出し) は解釈せず、コードフェンス
/// (` ```...``` `) だけを検出してプロセ部分は `Text` (プレーン文字列) で出す。
/// メッセージ完了後に呼び出し側が `MarkdownText` に切り替えると、見出しやリスト
/// などのフル整形が反映される (二段階描画)。
///
/// パーサ自体は incremental で、`@StateObject` 経由で各メッセージ row ごとに
/// 1 つだけインスタンスを持つ。`update(to:)` は前回 content と新 content の
/// prefix-extension 関係を見て、追加された delta 部分だけを処理する。長文回答
/// で末尾 1 トークンが追加されただけでも O(全文) で再 split していた旧実装の
/// コストを O(delta) に落とす。
struct StreamingMarkdownText: View {
    let content: String
    @StateObject private var parser = StreamingFenceParser()

    var body: some View {
        let segments = parser.update(to: content)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case let .text(text):
                    Text(text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case let .code(language, code):
                    CodeBlockView(language: language, code: code)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // `MarkdownText` と同じく、本文 Text は環境フォントとして body サイズを
        // 適用する。code block は `CodeBlockView` 側で `chatZoom` を読んで
        // NSFont サイズを scale 倍するので別経路。
        .chatFont(.body)
    }
}

/// streaming Markdown のフェンス検出を delta だけ処理する incremental パーサ。
/// `@StateObject` で row ごとに 1 つ持つ前提なので、`@Published` は使わずに
/// `update(to:)` の戻り値で segments を返す。SwiftUI 側は親の body 再評価
/// (= `content` prop の変化) で `update(to:)` が呼ばれる流れ。
@MainActor
final class StreamingFenceParser: ObservableObject {
    enum Segment: Hashable {
        case text(String)
        case code(language: String?, code: String)
    }

    private enum InFlight {
        case text
        case code(language: String?)
    }

    private var lastContent: String = ""
    private var committedSegments: [Segment] = []
    private var inFlight: InFlight = .text
    private var inFlightLines: [String] = []
    /// 改行が来てない最後の partial 行 (delta が行途中で切れたケース用)。
    private var pendingPartialLine: String = ""

    /// 新 content を受け取って差分を処理し、現在のセグメント配列を返す。
    func update(to content: String) -> [Segment] {
        if content == lastContent {
            return currentSegments()
        }
        if !lastContent.isEmpty, content.hasPrefix(lastContent) {
            // append-only (= 普通のストリーミング token 増加)
            let delta = String(content.dropFirst(lastContent.count))
            ingest(delta)
        } else {
            // メッセージ差し替え / リセット相当。一から構築。
            reset()
            ingest(content)
        }
        lastContent = content
        return currentSegments()
    }

    private func reset() {
        committedSegments.removeAll(keepingCapacity: true)
        inFlight = .text
        inFlightLines.removeAll(keepingCapacity: true)
        pendingPartialLine = ""
    }

    private func ingest(_ delta: String) {
        let combined = pendingPartialLine + delta
        pendingPartialLine = ""
        var pieces = combined.components(separatedBy: "\n")
        let endsWithNewline = combined.hasSuffix("\n")
        if !endsWithNewline, !pieces.isEmpty {
            // 末尾は改行未到達の partial 行として持ち越す。
            pendingPartialLine = pieces.removeLast()
        } else if endsWithNewline, pieces.last == "" {
            // 末尾改行で生じる空 piece は捨てる (本物の空行は中間に居る分だけ残る)。
            pieces.removeLast()
        }
        for line in pieces {
            handleLine(line)
        }
    }

    private func handleLine(_ line: String) {
        if line.hasPrefix("```") {
            // フェンス境界: 現在 in-flight をコミットして state を反転。
            flushInFlight()
            switch inFlight {
            case .text:
                let lang = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                inFlight = .code(language: lang.isEmpty ? nil : lang)
            case .code:
                inFlight = .text
            }
        } else {
            inFlightLines.append(line)
        }
    }

    private func flushInFlight() {
        switch inFlight {
        case .text:
            let joined = inFlightLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                committedSegments.append(.text(joined))
            }
        case let .code(language):
            let code = inFlightLines.joined(separator: "\n")
            committedSegments.append(.code(language: language, code: code))
        }
        inFlightLines.removeAll(keepingCapacity: true)
    }

    /// 描画用に「committed + 現在の in-flight (partial 行込み)」を返す。
    private func currentSegments() -> [Segment] {
        var result = committedSegments
        var lines = inFlightLines
        if !pendingPartialLine.isEmpty {
            lines.append(pendingPartialLine)
        }
        switch inFlight {
        case .text:
            let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.text(joined))
            }
        case let .code(language):
            let code = lines.joined(separator: "\n")
            if !code.isEmpty {
                result.append(.code(language: language, code: code))
            }
        }
        return result
    }
}

// MARK: - Code block

private struct CodeBlockView: View {
    let language: String?
    let code: String
    @State private var copied: Bool = false
    @Environment(\.chatZoom) private var chatZoom

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if let language, !language.isEmpty {
                    Text(language)
                        .chatFont(.caption2, weight: .bold)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    copyToPasteboard()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        Text(copied ? "コピー済" : "コピー")
                    }
                    .chatFont(.caption2)
                    .foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.12))

            // ストリーミング中の長いコードブロックを SwiftUI `Text` で描画すると
            // 再レイアウトが線形コストになりメインスレッドが詰まる。
            // `BoundedMonospacedTextView` に逃がして、コード本体はコンテナ幅で
            // word-wrap させつつ高さは 600pt で打ち切る。長大なコードは内側
            // スクロールで読むことで、最下部ジャンプ時の TextKit 全文 layout
            // (= 巨大セル一斉 realize でメインスレッドが秒単位ブロック) を回避。
            // 旧来の横スクロールは捨てるが、チャット幅では折り返しの方が読みやすい。
            BoundedMonospacedTextView(
                attributedText: Self.codeAttributed(code, scale: chatZoom.scale),
                maxHeight: 600
            )
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
        )
    }

    fileprivate nonisolated(unsafe) static let codeCache: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 4096
        cache.totalCostLimit = 50 * 1024 * 1024
        return cache
    }()

    /// コード本文の `NSAttributedString` をキャッシュする。`MonospacedTextView`
    /// 側は `Coordinator.lastApplied === attributedText` で identity 比較するので、
    /// 同一 `code` に対して同一インスタンスを返すことで親 View の再評価ごとの
    /// `setAttributedString` を抑える。
    /// `MarkdownText.prewarm` からも呼べるよう `fileprivate` + `nonisolated` に
    /// しておく (バックグラウンドでコードブロックも事前ビルドする経路用)。
    /// `scale` (= `chatZoom.scale`) を NSFont サイズに乗算してフォントスケール
    /// 機能と整合させる。キャッシュキーには scale を含めて、倍率違いを別エントリ
    /// 化する (倍率は 0.7〜2.0 の 14 値程度なのでメモリ膨張は許容範囲)。
    fileprivate nonisolated static func codeAttributed(_ source: String, scale: CGFloat) -> NSAttributedString {
        let key = "\(scale)|\(source)" as NSString
        if let hit = codeCache.object(forKey: key) {
            return hit
        }
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize * scale, weight: .regular)
        let attr = NSAttributedString(
            string: source,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.labelColor
            ]
        )
        codeCache.setObject(attr, forKey: key, cost: source.utf8.count)
        return attr
    }

    private func copyToPasteboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(code, forType: .string)
        withAnimation(.easeInOut(duration: 0.15)) { copied = true }
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.15)) { copied = false }
            }
        }
    }
}
