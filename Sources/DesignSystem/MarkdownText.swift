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
public struct MarkdownText: View {
    public let content: String
    @Environment(\.chatZoom) private var chatZoom

    @MainActor public static var copyLabelProvider: () -> String = { "Copy" }
    @MainActor public static var copiedLabelProvider: () -> String = { "Copied" }

    public init(content: String) {
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(MarkdownText.cachedBlocks(content).enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Scale the default body font via `chatZoom`. `renderInlineMarkdown`'s
        // `Text(AttributedString(markdown:))` adopts this environment font.
        // `renderHeading`'s explicit `.font(...)` overrides it on the child side,
        // so it is fine.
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
        // Build a system font directly that reflects chatZoom.scale. SwiftUI Font
        // shorthands like `.title2.bold()` have no API to multiply by scale, so
        // compute pt and use `.system(size:weight:)`. pt values are macOS
        // defaults.
        let basePts: CGFloat
        let weight: Font.Weight
        switch level {
        case 1:
            basePts = 17 // equivalent to .title2
            weight = .bold
        case 2:
            basePts = 15 // equivalent to .title3
            weight = .bold
        default:
            basePts = 13 // equivalent to .headline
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
                    ForEach(0 ..< columnCount, id: \.self) { col in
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
                        ForEach(0 ..< columnCount, id: \.self) { col in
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

    /// Cache that lets unchanged messages skip parse / Markdown analysis even
    /// when another message's body is re-evaluated during streaming. NSCache
    /// auto-evicts under memory pressure and is bounded by countLimit /
    /// totalCostLimit.
    ///
    /// Under the old settings (countLimit 256 / 1024), in a long conversation
    /// when `scrollTo` realized an old row the entry was evicted and
    /// `parseBlocks` / `AttributedString(markdown:)` re-ran synchronously on the
    /// spot, causing a pause on scroll jumps (= one cause of the "jump to
    /// latest" freeze). Since each text block within a message consumes one
    /// entry, the inline side balloons by tens of times, so we widened count by
    /// an order of magnitude and switched to bounding total memory via
    /// `totalCostLimit` (not an over-spec since NSCache evicts under memory
    /// pressure too).
    private nonisolated(unsafe) static let blocksCache: NSCache<NSString, CachedBlocks> = {
        let cache = NSCache<NSString, CachedBlocks>()
        cache.countLimit = 4096
        // Cap at ~50MB; approximate each entry's cost by the source's char count.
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

    /// Preprocessing called when an assistant message completes. Runs
    /// `parseBlocks` and `AttributedString(markdown:)` in the background and
    /// loads the cache ahead of time. A warmup so that when the user scrolls up
    /// in history and that row is realized after a long while, it is already a
    /// cache hit and no synchronous parse runs on the MainActor. `NSCache` is
    /// thread-safe, and `parseBlocks` / `AttributedString(markdown:)` are also
    /// safe off the MainActor.
    public nonisolated static func prewarm(content: String) {
        // Skip if already cached.
        let key = content as NSString
        if blocksCache.object(forKey: key) != nil {
            return
        }
        Task.detached(priority: .utility) {
            let blocks = cachedBlocks(content)
            // Also stuff the contents of text blocks / headings into
            // inlineCache. Even a huge message is parsed only once in bulk.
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
                    // Warm the cache here too, to avoid the synchronous
                    // `NSAttributedString` construction "at the moment a code
                    // block is realized when scrolling up in history" in
                    // code-heavy histories. prewarm warms at the default scale
                    // `scale = 1.0`. After a scale change there is a cache miss
                    // for that scale, but it is generated synchronously on first
                    // draw, so behavior is unaffected.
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
            // GFM spec: header and delimiter column counts must match. If they
            // do not, treat it as a normal paragraph rather than a table
            // (silently dropping/filling columns is data corruption, so avoid
            // it). Body rows are aligned to the column count via `padCells`
            // (empty cells if short, tail-truncated if too many) — this is the
            // body-side behavior GFM permits.
            if idx + 1 < lines.count,
               line.contains("|"),
               let alignments = parseTableSeparator(lines[idx + 1]),
               let headerCells = parseTableRow(line),
               headerCells.count == alignments.count {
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

    /// Splits a pipe-delimited table row into a cell array. Removes surplus
    /// leading/trailing pipes and keeps escaped `\|` as a literal `|`. Rows not
    /// containing `|` return `nil`.
    /// A backslash escapes the single following char (`\\|` = literal `\` +
    /// delimiter `|`, `\|` = literal `|`). The surplus leading/trailing pipe
    /// check also uses "parity of the preceding run of backslashes", unifying
    /// the judgement criterion with the scanning body.
    private nonisolated static func parseTableRow(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }

        // Remove a leading `|` simply (a line-head `|` is at a position that
        // cannot be backslash-escaped).
        var work = Substring(trimmed)
        if work.first == "|" { work = work.dropFirst() }
        // If the run of backslashes before the trailing `|` is even (incl. 0),
        // it is a delimiter, so remove it.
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

    /// Returns whether the char at the given position is backslash-escaped
    /// (= whether the preceding run of backslashes is odd).
    private nonisolated static func isCharEscaped(in s: Substring, at idx: Substring.Index) -> Bool {
        var count = 0
        var i = idx
        while i > s.startIndex {
            i = s.index(before: i)
            if s[i] == "\\" { count += 1 } else { break }
        }
        return count % 2 == 1
    }

    /// Parses a table separator row (e.g. `|:---|---:|:-:|`) and returns the
    /// per-column alignment. On syntax error, returns `nil` to fall back to
    /// normal-text handling.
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

/// Both AttributedString and the Block array are value types, so wrap them in a
/// class to put them on NSCache.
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

/// Lightweight rendering for assistant messages during streaming. Unlike
/// `MarkdownText`, it does not interpret inline Markdown (bold/italic/list/
/// heading); it detects only code fences (` ```...``` `) and emits the prose
/// part as `Text` (plain string). After the message completes, the caller
/// switches to `MarkdownText` and full formatting like headings and lists is
/// reflected (two-stage rendering).
///
/// The parser itself is incremental, with one instance per message row via
/// `@StateObject`. `update(to:)` looks at the prefix-extension relationship
/// between the previous and new content and processes only the added delta.
/// This lowers the cost of the old impl that re-split O(whole text) even when
/// just one trailing token was appended on a long answer to O(delta).
public struct StreamingMarkdownText: View {
    public let content: String
    @StateObject private var parser = StreamingFenceParser()

    public init(content: String) {
        self.content = content
    }

    public var body: some View {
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
        // As with `MarkdownText`, the prose Text applies the body size as the
        // environment font. Code blocks take a separate path since `CodeBlockView`
        // reads `chatZoom` and scales the NSFont size.
        .chatFont(.body)
    }
}

/// Incremental parser that processes only the delta for streaming-Markdown
/// fence detection. Since it is held one-per-row via `@StateObject`, it does not
/// use `@Published` and returns segments via `update(to:)`'s return value. On
/// the SwiftUI side, `update(to:)` is called via the parent's body re-evaluation
/// (= a change in the `content` prop).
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
    /// The last partial line with no newline yet (for the case where the delta
    /// was cut off mid-line).
    private var pendingPartialLine: String = ""

    /// Receives new content, processes the diff, and returns the current segment
    /// array.
    func update(to content: String) -> [Segment] {
        if content == lastContent {
            return currentSegments()
        }
        if !lastContent.isEmpty, content.hasPrefix(lastContent) {
            // append-only (= ordinary streaming token increase)
            let delta = String(content.dropFirst(lastContent.count))
            ingest(delta)
        } else {
            // Equivalent to a message replacement / reset. Rebuild from scratch.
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
            // Carry the tail over as a partial line that has not reached a
            // newline yet.
            pendingPartialLine = pieces.removeLast()
        } else if endsWithNewline, pieces.last == "" {
            // Discard the empty piece produced by a trailing newline (genuine
            // blank lines remain only for those in the middle).
            pieces.removeLast()
        }
        for line in pieces {
            handleLine(line)
        }
    }

    private func handleLine(_ line: String) {
        if line.hasPrefix("```") {
            // Fence boundary: commit the current in-flight and flip the state.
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

    /// Returns "committed + current in-flight (incl. partial line)" for
    /// rendering.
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
                        Text(copied ? MarkdownText.copiedLabelProvider() : MarkdownText.copyLabelProvider())
                    }
                    .chatFont(.caption2)
                    .foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.12))

            // Rendering a long streaming code block with SwiftUI `Text` makes
            // re-layout a linear cost and stalls the main thread. Offload to
            // `BoundedMonospacedTextView`, word-wrapping the code body at the
            // container width while capping height at 600pt. Reading long code
            // via inner scroll avoids the full-text TextKit layout on a
            // jump-to-bottom (= a many-cell-at-once realize blocking the main
            // thread for seconds). It drops the old horizontal scroll, but
            // wrapping is more readable at chat width.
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

    /// Caches the code body's `NSAttributedString`. The `MonospacedTextView`
    /// side compares identity via `Coordinator.lastApplied === attributedText`,
    /// so returning the same instance for the same `code` suppresses
    /// `setAttributedString` on every parent View re-evaluation.
    /// Kept `fileprivate` + `nonisolated` so it can also be called from
    /// `MarkdownText.prewarm` (for the path that pre-builds code blocks in the
    /// background). Multiplies `scale` (= `chatZoom.scale`) into the NSFont size
    /// to align with the font-scale feature. The cache key includes scale to
    /// make different scales separate entries (scale is ~14 values in 0.7–2.0,
    /// so memory growth is acceptable).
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
