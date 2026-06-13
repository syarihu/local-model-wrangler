import Foundation

/// Streaming Markdown-to-ANSI renderer for the terminal.
///
/// The agent streams tokens, but Markdown is line-oriented, so deltas are
/// buffered and rendered one complete line at a time (the line appears the
/// moment its newline arrives). Block structure — headings, lists, block
/// quotes, fenced code, tables, rules — is decided per line; inline spans
/// (`**bold**`, `` `code` ``) are styled within a line. State that spans
/// lines (code fence, blank-line collapsing) lives in the struct.
///
/// Confined to the Repl actor; the sink writes through TerminalUI.emit, whose
/// width tracking already ignores ANSI escapes.
struct MarkdownRenderer {
    private var buffer = ""
    private var inCodeFence = false
    /// True when the last emitted line was blank, to collapse runs of blank
    /// lines and to know whether a heading needs a blank line before it.
    private var lastEmittedBlank = true
    /// Terminal width and the left indent every emitted line carries (so agent
    /// output aligns under the user's typed text). Set per turn in `reset`.
    private var width = 80
    private var baseIndent = "  "
    /// Right margin so wrapped text doesn't run to the very edge.
    private static let rightMargin = 2

    /// Start a fresh assistant message (clears code-fence / spacing state) and
    /// capture the wrap geometry for this turn.
    mutating func reset(width: Int = 80, baseIndent: String = "  ") {
        buffer = ""
        inCodeFence = false
        lastEmittedBlank = true
        self.width = width
        self.baseIndent = baseIndent
    }

    /// Feed streamed text; `sink` is called once per completed line (no
    /// trailing newline — the caller adds it).
    mutating func feed(_ text: String, _ sink: (String) -> Void) {
        buffer += text
        while let nl = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<nl])
            buffer.removeSubrange(buffer.startIndex ... nl)
            renderLine(line, sink)
        }
    }

    /// Emit any buffered partial line (call at message end / before
    /// interleaving non-Markdown output like tool-call lines).
    mutating func flush(_ sink: (String) -> Void) {
        guard !buffer.isEmpty else { return }
        let line = buffer
        buffer = ""
        renderLine(line, sink)
    }

    /// End the current assistant message: flush and close any dangling code
    /// fence so it can't bleed into a later message in the same turn (e.g.
    /// across a tool round).
    mutating func endMessage(_ sink: (String) -> Void) {
        flush(sink)
        inCodeFence = false
    }

    // MARK: - Block rendering

    /// Emit a non-wrapping block line (code, table, quote, rule) with the base
    /// indent. `spaceAfter` adds a trailing blank; the blank-collapse keeps it
    /// from doubling.
    private mutating func emitContent(_ line: String, spaceAfter: Bool, _ sink: (String) -> Void) {
        sink(baseIndent + line)
        finishBlock(spaceAfter: spaceAfter, sink)
    }

    /// Emit a wrappable block: `prefix` (e.g. `"• "` / `"1. "` / `""`) leads
    /// the first physical line, and `body` is word-wrapped to the remaining
    /// width with a hanging indent so continuation lines align under the body
    /// rather than collapsing back to column 0.
    private mutating func emitWrapped(prefix: String, prefixWidth: Int, body: String, spaceAfter: Bool, _ sink: (String) -> Void) {
        let avail = max(8, width - baseIndent.count - prefixWidth - Self.rightMargin)
        let hang = baseIndent + String(repeating: " ", count: prefixWidth)
        let chunks = Self.wrap(body, avail: avail)
        for (i, chunk) in chunks.enumerated() {
            sink(i == 0 ? baseIndent + prefix + chunk : hang + chunk)
        }
        finishBlock(spaceAfter: spaceAfter, sink)
    }

    private mutating func finishBlock(spaceAfter: Bool, _ sink: (String) -> Void) {
        if spaceAfter {
            sink("")
            lastEmittedBlank = true
        } else {
            lastEmittedBlank = false
        }
    }

    private mutating func renderLine(_ raw: String, _ sink: (String) -> Void) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)

        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            inCodeFence.toggle()
            let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            sink(ANSI.dim(inCodeFence && !lang.isEmpty ? "  ┌─ \(lang)" : "  └─"))
            lastEmittedBlank = false
            return
        }
        if inCodeFence {
            sink(ANSI.dim("  │ ") + ANSI.code(raw))
            lastEmittedBlank = false
            return
        }

        if trimmed.isEmpty {
            if !lastEmittedBlank {
                sink("")
                lastEmittedBlank = true
            }
            return
        }

        if let level = headingLevel(trimmed) {
            if !lastEmittedBlank {
                sink("")
            }
            let title = String(trimmed.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
            // Blank after the heading so it reads as a section break.
            emitWrapped(prefix: "", prefixWidth: 0, body: styledHeading(renderInline(title), level: level), spaceAfter: true, sink)
            return
        }

        if isHorizontalRule(trimmed) {
            emitContent(ANSI.dim(String(repeating: "─", count: 32)), spaceAfter: false, sink)
            return
        }

        // Table rows stay tight — a blank between them would break the grid.
        if isTableRow(trimmed) {
            emitContent(renderTableRow(trimmed), spaceAfter: false, sink)
            return
        }

        // Quote lines stay tight so a multi-line quote reads as one block.
        if trimmed.hasPrefix(">") {
            let content = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            emitContent(ANSI.dim("┃ ") + ANSI.dim(renderInline(content)), spaceAfter: false, sink)
            return
        }

        if let (indent, marker, rest) = bulletParts(raw) {
            // Separate top-level items (each often a small section with nested
            // bullets); keep nested items tight under their parent.
            blankBeforeTopLevelItem(indent: indent, sink)
            let prefix = "\(indent)\(ANSI.cyan(marker)) "
            emitWrapped(prefix: prefix, prefixWidth: indent.count + 2, body: renderInline(rest), spaceAfter: false, sink)
            return
        }

        if let (indent, number, rest) = numberedParts(raw) {
            blankBeforeTopLevelItem(indent: indent, sink)
            let prefix = "\(indent)\(ANSI.cyan(number)) "
            emitWrapped(prefix: prefix, prefixWidth: indent.count + number.count + 1, body: renderInline(rest), spaceAfter: false, sink)
            return
        }

        emitWrapped(prefix: "", prefixWidth: 0, body: renderInline(raw), spaceAfter: false, sink)
    }

    /// Insert a blank before a non-indented list item so consecutive
    /// top-level items (and the sub-bullets grouped under each) read as
    /// distinct sections. Indented items stay tight; the blank-collapse keeps
    /// it from doubling.
    private mutating func blankBeforeTopLevelItem(indent: String, _ sink: (String) -> Void) {
        guard indent.isEmpty, !lastEmittedBlank else { return }
        sink("")
        lastEmittedBlank = true
    }

    // MARK: - Block classifiers

    private func headingLevel(_ trimmed: String) -> Int? {
        var level = 0
        for ch in trimmed {
            if ch == "#" { level += 1 } else { break }
        }
        guard level >= 1, level <= 6 else { return nil }
        let after = trimmed.dropFirst(level).first
        return after == " " ? level : nil
    }

    private func isHorizontalRule(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        return stripped.allSatisfy { $0 == "-" } || stripped.allSatisfy { $0 == "*" } || stripped.allSatisfy { $0 == "_" }
    }

    private func isTableRow(_ trimmed: String) -> Bool {
        // Real table rows are fenced by pipes on both ends AND carry actual
        // cell content (or are a separator). A pipe-and-space-only line — e.g.
        // a small model looping `| | | |` — must NOT be treated as a table,
        // or the grid rebuild amplifies it into ever more separators.
        guard trimmed.hasPrefix("|"), trimmed.hasSuffix("|"), trimmed.count >= 3 else { return false }
        if isTableSeparator(trimmed) { return true }
        let content = trimmed.filter { $0 != "|" && $0 != " " }
        return !content.isEmpty
    }

    /// A Markdown table separator row is only dashes/colons/pipes/space.
    private func isTableSeparator(_ trimmed: String) -> Bool {
        let body = trimmed.filter { $0 != "|" && $0 != " " }
        return !body.isEmpty && body.allSatisfy { $0 == "-" || $0 == ":" }
    }

    /// Render a table row by dimming the pipe delimiters in place. Deliberately
    /// does NOT split into cells and rejoin: that rebuild changed the
    /// delimiter count (empty cells multiplied separators), so any pipe-heavy
    /// input ballooned. Keeping the pipes 1:1 is robust to malformed rows.
    private func renderTableRow(_ trimmed: String) -> String {
        if isTableSeparator(trimmed) {
            return ANSI.dim(String(repeating: "─", count: min(trimmed.count, 48)))
        }
        var out = ""
        for ch in trimmed {
            out += ch == "|" ? ANSI.dim("│") : String(ch)
        }
        return out
    }

    private func bulletParts(_ raw: String) -> (indent: String, marker: String, rest: String)? {
        let indent = String(raw.prefix(while: { $0 == " " }))
        let body = raw.dropFirst(indent.count)
        for prefix in ["- ", "* ", "+ "] where body.hasPrefix(prefix) {
            return (indent, "•", String(body.dropFirst(prefix.count)))
        }
        return nil
    }

    private func numberedParts(_ raw: String) -> (indent: String, number: String, rest: String)? {
        let indent = String(raw.prefix(while: { $0 == " " }))
        let body = raw.dropFirst(indent.count)
        let digits = body.prefix(while: { $0.isNumber })
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        let after = body.dropFirst(digits.count)
        guard after.hasPrefix(". ") || after.hasPrefix(") ") else { return nil }
        return (indent, "\(digits).", String(after.dropFirst(2)))
    }

    // MARK: - Word wrap

    /// One display cell: a visible character with any ANSI escapes that
    /// immediately precede it (`prefix`) and any trailing escapes that follow
    /// the very last glyph (`suffix`), so styling never gets split off.
    private struct Cell {
        let prefix: String
        let ch: Character
        let width: Int
        var suffix = ""
    }

    private static func cells(of s: String) -> [Cell] {
        var result: [Cell] = []
        var pendingEscapes = ""
        let scalars = Array(s.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i].value == 0x1B {
                pendingEscapes.unicodeScalars.append(scalars[i])
                i += 1
                if i < scalars.count, scalars[i] == "[" {
                    pendingEscapes.unicodeScalars.append(scalars[i])
                    i += 1
                    while i < scalars.count {
                        pendingEscapes.unicodeScalars.append(scalars[i])
                        let v = scalars[i].value
                        i += 1
                        if v >= 0x40, v <= 0x7E { break }
                    }
                }
                continue
            }
            let ch = Character(scalars[i])
            result.append(Cell(prefix: pendingEscapes, ch: ch, width: TerminalUI.charWidth(ch)))
            pendingEscapes = ""
            i += 1
        }
        // Trailing escapes (e.g. a closing reset) ride the last glyph as a
        // suffix — no phantom space cell, so display width stays correct.
        if !pendingEscapes.isEmpty, !result.isEmpty {
            result[result.count - 1].suffix += pendingEscapes
        }
        return result
    }

    private static func escapeRuns(in s: String) -> [String] {
        guard s.contains("\u{1B}") else { return [] }
        var runs: [String] = []
        let scalars = Array(s.unicodeScalars)
        var i = 0
        while i < scalars.count {
            guard scalars[i].value == 0x1B else { i += 1; continue }
            var esc = "\u{1B}"
            i += 1
            if i < scalars.count, scalars[i] == "[" {
                esc.append("[")
                i += 1
                while i < scalars.count {
                    esc.unicodeScalars.append(scalars[i])
                    let v = scalars[i].value
                    i += 1
                    if v >= 0x40, v <= 0x7E { break }
                }
            }
            runs.append(esc)
        }
        return runs
    }

    private static func isReset(_ esc: String) -> Bool {
        esc == "\u{1B}[0m" || esc == "\u{1B}[m"
    }

    /// Word-wrap a styled string to `avail` display columns. Breaks at the
    /// last space that fits. ANSI escapes are zero-width and never split; the
    /// SGR state open at a break is closed with a reset on the emitted line
    /// and re-opened at the start of the continuation, so a style spanning the
    /// break (or a reset that rode the dropped space) never bleeds into later
    /// lines.
    static func wrap(_ s: String, avail: Int) -> [String] {
        guard avail >= 2 else { return [s] }
        let all = cells(of: s)
        var lines: [String] = []
        var line: [Cell] = []
        var lineWidth = 0
        // SGR codes open at the start of the line currently being built
        // (carried from the previous break), re-applied as its leading prefix.
        var carryOpen: [String] = []

        func advance(_ open: inout [String], over text: String) {
            for esc in escapeRuns(in: text) {
                if isReset(esc) { open.removeAll() } else { open.append(esc) }
            }
        }
        func emit(_ slice: [Cell]) {
            let body = slice.map { $0.prefix + String($0.ch) + $0.suffix }.joined()
            var open = carryOpen
            for cell in slice {
                advance(&open, over: cell.prefix)
                advance(&open, over: cell.suffix)
            }
            var out = carryOpen.joined() + body
            if !open.isEmpty { out += "\u{1B}[0m" }
            lines.append(out)
            carryOpen = open
        }

        for cell in all {
            if lineWidth + cell.width > avail, !line.isEmpty {
                if let spaceIdx = line.lastIndex(where: { $0.ch == " " }), spaceIdx > 0 {
                    let carry = Array(line[(spaceIdx + 1)...])
                    emit(Array(line[..<spaceIdx]))
                    // The dropped space's escapes still affect open state.
                    advance(&carryOpen, over: line[spaceIdx].prefix + line[spaceIdx].suffix)
                    line = carry
                    lineWidth = carry.reduce(0) { $0 + $1.width }
                } else {
                    emit(line)
                    line = []
                    lineWidth = 0
                }
            }
            // Drop a space that would otherwise lead a continuation line (after
            // a hard break with no breakable space), keeping its escapes so
            // style state stays correct.
            if line.isEmpty, cell.ch == " " {
                advance(&carryOpen, over: cell.prefix + cell.suffix)
                continue
            }
            line.append(cell)
            lineWidth += cell.width
        }
        if !line.isEmpty || lines.isEmpty {
            emit(line)
        }
        return lines
    }

    // MARK: - Inline rendering

    private func renderInline(_ s: String) -> String {
        // Split on backticks: odd segments are code spans, even are normal
        // text that may still carry bold spans. An odd backtick count leaves
        // the final segment unmatched — render it as literal text (keeping the
        // stray backtick) rather than an open-ended code span.
        let parts = s.components(separatedBy: "`")
        guard parts.count > 1 else { return renderBold(s) }
        let lastUnmatched = parts.count.isMultiple(of: 2)
        var out = ""
        for (i, part) in parts.enumerated() {
            if i.isMultiple(of: 2) {
                out += renderBold(part)
            } else if lastUnmatched, i == parts.count - 1 {
                out += "`" + renderBold(part)
            } else {
                out += ANSI.code(part)
            }
        }
        return out
    }

    private func renderBold(_ s: String) -> String {
        guard s.contains("**") else { return s }
        var out = ""
        var rest = Substring(s)
        while let start = rest.range(of: "**") {
            out += rest[..<start.lowerBound]
            let after = rest[start.upperBound...]
            if let end = after.range(of: "**") {
                out += ANSI.bold(String(after[..<end.lowerBound]))
                rest = after[end.upperBound...]
            } else {
                out += "**" + after
                return out
            }
        }
        out += rest
        return out
    }

    // MARK: - Heading style

    private func styledHeading(_ title: String, level: Int) -> String {
        switch level {
        case 1: return ANSI.bold(ANSI.cyan("█ \(title)"))
        case 2: return ANSI.bold(ANSI.cyan(title))
        default: return ANSI.bold(title)
        }
    }
}
