import Foundation

/// Claude-code-style terminal front-end: output scrolls in the normal
/// scrollback while a bordered input box and a dim status line stay pinned at
/// the bottom. No alternate screen — the conversation stays in the terminal's
/// scrollback after exit.
///
/// Rendering model: the box always occupies the last `totalRows` rows. Every
/// output write is "erase box → append output at its anchor → redraw box".
/// `outputColumn` tracks the display column where a partial output line (a
/// streaming token flush that didn't end in a newline) stopped, so the next
/// delta continues exactly there; the box sits one row below that line.
///
/// Concurrency: state is guarded by `lock` — render calls come from the Repl
/// actor, keystrokes from the key-reader thread, and resize redraws from a
/// signal queue. Hence @unchecked Sendable.
final class TerminalUI: @unchecked Sendable {
    let interactive: Bool
    /// Submitted input lines. The stream finishing means stdin EOF (Ctrl+D).
    let lines: AsyncStream<String>
    private let lineContinuation: AsyncStream<String>.Continuation

    /// One slash-command candidate shown in the suggestion panel.
    struct Suggestion {
        let name: String
        let argumentHint: String
        let description: String
    }

    private let lock = NSLock()
    private var buffer: [Character] = []
    private var cursor = 0
    private var status = ""
    /// A live one-line activity indicator drawn just above the input box (e.g.
    /// the streaming spinner + elapsed timer). Empty = no line drawn.
    private var activity = ""
    private var boxDrawn = false
    /// Absolute display width of the current partial output line (everything
    /// since the last newline) — NOT a column. The column is derived modulo
    /// the *current* terminal width at use time, so a resize that rewraps the
    /// partial line doesn't break the continuation anchor.
    private var outputLineWidth = 0
    private var termWidth = 80
    /// Display width of every row drawn in the last box repaint, in order.
    /// Erasing recomputes each row's physical row count against the current
    /// terminal width, so the box is removed cleanly even after the terminal
    /// rewrapped it during a resize.
    private var drawnRowWidths: [Int] = []
    /// Index into `drawnRowWidths` of the row holding the parked cursor.
    private var parkedLogicalRow = 0
    /// 0-based display column of the parked cursor within that row.
    private var parkedColumn = 0
    private var savedTermios: termios?
    private var winchSource: DispatchSourceSignal?
    private let winchQueue = DispatchQueue(label: "lmw-winch")
    private var pendingResizeRepaint: DispatchWorkItem?
    /// All registered slash commands; the visible subset is derived from the
    /// current buffer on every redraw.
    private var suggestionSource: [Suggestion] = []
    private var suggestionHighlight = 0

    private static let prompt = "❯ "
    private static let promptWidth = 2
    private static let maxVisibleSuggestions = 8
    /// LMW_UI_DEBUG=1 appends clear-geometry traces to /tmp/lmw-ui.log —
    /// the tool that pinned down the iTerm2 reflow/scrollback interaction.
    private static let uiDebug = ProcessInfo.processInfo.environment["LMW_UI_DEBUG"] != nil

    /// `forcePlain` pins the UI to the non-interactive output path (plain
    /// `fputs`, no raw mode, no input box) even when attached to a TTY — used
    /// by `lmw -p` one-shot mode so its output isn't wrapped in the input box.
    init(forcePlain: Bool = false) {
        interactive = !forcePlain && isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        var continuation: AsyncStream<String>.Continuation!
        lines = AsyncStream { continuation = $0 }
        lineContinuation = continuation
    }

    func start() {
        if interactive {
            enableRawMode()
            watchResize()
            lock.lock()
            // Anchor the box at the BOTTOM of the viewport from the start
            // (output then stacks above it, claude-code style). This is also
            // load-bearing for resize correctness: narrowing wraps rows and
            // the terminal pushes the overflow out of the grid TOP into
            // scrollback, beyond the reach of any escape sequence. With the
            // box at the bottom there is always a screenful of absorbing rows
            // above it, so a push can never swallow the box's own top rows.
            let box = boxSequenceLocked()
            let startRow = max(1, queryTerminalRows() - drawnRowWidths.count + 1)
            writeRaw("\u{1B}[?25l\u{1B}[\(startRow);1H\u{1B}[0J" + box + "\u{1B}[?25h")
            boxDrawn = true
            lock.unlock()
            Thread { [weak self] in
                self?.keyLoop()
            }.start()
        } else {
            Thread { [weak self] in
                while let line = readLine(strippingNewline: true) {
                    self?.lineContinuation.yield(line)
                }
                self?.lineContinuation.finish()
            }.start()
        }
    }

    /// Erase the box and restore the terminal. Safe to call more than once.
    func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        guard interactive else { return }
        if boxDrawn {
            writeRaw("\u{1B}[?25l" + clearBoxSequenceLocked() + "\u{1B}[?25h")
            boxDrawn = false
        }
        if var saved = savedTermios {
            tcsetattr(STDIN_FILENO, TCSANOW, &saved)
            savedTermios = nil
        }
    }

    // MARK: - Output

    /// Write `text` into the scrollback above the box. Partial lines (no
    /// trailing newline) are continued by the next call — that is how
    /// streaming tokens append to the same paragraph.
    func emit(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        guard interactive else {
            fputs(text, stdout)
            fflush(stdout)
            return
        }
        var seq = "\u{1B}[?25l" + clearBoxSequenceLocked()
        let currentWidth = max(20, queryTerminalWidth())
        if outputLineWidth > 0, outputLineWidth % currentWidth != 0 {
            // Continue the partial line: its last physical row sits one row
            // above the (just cleared) box top. When the width is an exact
            // multiple, the next cell belongs on a fresh row — which is the
            // box-top position we are already at.
            seq += "\u{1B}[1A\u{1B}[\(outputLineWidth % currentWidth + 1)G"
        }
        seq += text
        advanceOutputLineWidthLocked(for: text)
        if outputLineWidth > 0 {
            seq += "\r\n"
        }
        seq += boxSequenceLocked()
        seq += "\u{1B}[?25h"
        writeRaw(seq)
        boxDrawn = true
    }

    func setStatus(_ newStatus: String) {
        lock.lock()
        defer { lock.unlock() }
        guard status != newStatus else { return }
        status = newStatus
        redrawLocked()
    }

    /// Set the activity line drawn just above the input box (streaming spinner
    /// + elapsed timer). Pass "" to clear it.
    func setActivity(_ newActivity: String) {
        lock.lock()
        defer { lock.unlock() }
        guard activity != newActivity else { return }
        activity = newActivity
        redrawLocked()
    }

    /// Replace the input buffer (used to hand back a line typed while a turn
    /// was still streaming).
    func setBuffer(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        buffer = Array(text)
        cursor = buffer.count
        suggestionHighlight = 0
        redrawLocked()
    }

    /// Register the slash commands available for completion (builtins + the
    /// app-defined ones delivered in session_started).
    func setSuggestionSource(_ suggestions: [Suggestion]) {
        lock.lock()
        defer { lock.unlock() }
        suggestionSource = suggestions
        suggestionHighlight = 0
        redrawLocked()
    }

    // MARK: - Suggestions (lock held)

    /// Visible candidates for the current buffer. Mirrors the app UI: shown
    /// while typing `/name`; hidden once arguments begin after an exact match
    /// (the user finished selecting and is typing arguments).
    private func visibleSuggestionsLocked() -> [Suggestion] {
        guard !suggestionSource.isEmpty, buffer.first == "/" else { return [] }
        let text = String(buffer.dropFirst())
        let name: String
        let hasSpace: Bool
        if let firstSpace = text.firstIndex(where: { $0.isWhitespace }) {
            name = String(text[..<firstSpace])
            hasSpace = true
        } else {
            name = text
            hasSpace = false
        }
        if hasSpace, suggestionSource.contains(where: { $0.name == name }) {
            return []
        }
        let query = name.lowercased()
        let matches = suggestionSource.filter { query.isEmpty || $0.name.lowercased().hasPrefix(query) }
        return Array(matches.prefix(Self.maxVisibleSuggestions))
    }

    // MARK: - Rendering (lock held)

    private func redrawLocked() {
        guard interactive else { return }
        writeRaw("\u{1B}[?25l" + clearBoxSequenceLocked() + boxSequenceLocked() + "\u{1B}[?25h")
        boxDrawn = true
    }

    /// Cursor is parked inside the box at the editing position; move from
    /// there to the box's top-left and wipe everything below.
    ///
    /// The move distance is recomputed against the *current* terminal width:
    /// after a resize the terminal rewraps each drawn row to
    /// ceil(rowWidth / newWidth) physical rows and the cursor tracks its cell,
    /// so counting logical rows (the pre-resize geometry) would land short and
    /// leave stripes of stale border lines behind.
    private func clearBoxSequenceLocked() -> String {
        guard boxDrawn else { return "" }
        let currentWidth = max(20, queryTerminalWidth())
        var up = 0
        for width in drawnRowWidths.prefix(parkedLogicalRow) {
            up += max(1, (width + currentWidth - 1) / currentWidth)
        }
        up += parkedColumn / currentWidth
        if Self.uiDebug {
            let line = "clear w=\(currentWidth) drawn=\(drawnRowWidths) parkedRow=\(parkedLogicalRow) parkedCol=\(parkedColumn) up=\(up)\n"
            if let data = line.data(using: .utf8), let fh = FileHandle(forWritingAtPath: "/tmp/lmw-ui.log") {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            }
        }
        var seq = ""
        if up > 0 {
            seq += "\u{1B}[\(up)A"
        }
        seq += "\r\u{1B}[0J"
        return seq
    }

    /// Margin between the terminal width and every drawn row. Load-bearing:
    /// a row that exactly fills the terminal wraps on a one-column narrow,
    /// and measured against real iTerm2, redrawing while rows wrap during a
    /// continuous drag races the reflow and strands one stale box copy per
    /// step. Mouse drags deliver SIGWINCH every column or two, so 4 columns
    /// of slack keeps every smooth-drag step wrap-free; only multi-column
    /// jumps (window snap, coalesced flicks) cross it, and those settle
    /// through the wrap-aware erase.
    private static let drawSlack = 4

    /// Draw border + content + border + status, then park the cursor at the
    /// editing position. Assumes the cursor starts at column 0 of a fresh row.
    /// Records each row's display width so a later erase can recompute the
    /// physical geometry under whatever terminal width is current then.
    private func boxSequenceLocked() -> String {
        termWidth = max(20, queryTerminalWidth())
        let drawWidth = max(20, termWidth - Self.drawSlack)
        let contentWidth = drawWidth - 4
        let (rows, cursorRow, cursorCol) = layoutContentLocked(contentWidth: contentWidth)

        var rowWidths: [Int] = []
        var out = ""
        // Activity line (streaming spinner/timer) sits just above the box.
        // Truncate to drawWidth (ANSI-aware, via the wrapper) so it can't wrap
        // and throw off the erase geometry on a narrow terminal.
        var topOffset = 0
        if !activity.isEmpty {
            let line = MarkdownRenderer.wrap(activity, avail: drawWidth).first ?? activity
            out += line + "\r\n"
            rowWidths.append(Self.displayWidth(line[...]))
            topOffset = 1
        }
        let horizontal = String(repeating: "─", count: drawWidth - 2)
        out += "╭\(horizontal)╮\r\n"
        rowWidths.append(drawWidth)
        for row in rows {
            let pad = max(0, contentWidth - Self.displayWidth(row[...]))
            out += "│ \(row)\(String(repeating: " ", count: pad)) │\r\n"
            rowWidths.append(drawWidth)
        }
        out += "╰\(horizontal)╯\r\n"
        rowWidths.append(drawWidth)

        let suggestions = visibleSuggestionsLocked()
        if !suggestions.isEmpty {
            suggestionHighlight = min(max(0, suggestionHighlight), suggestions.count - 1)
            let nameColumn = suggestions.map { Self.displayWidth($0.name[...]) }.max() ?? 0
            for (index, suggestion) in suggestions.enumerated() {
                let (text, width) = suggestionRowLocked(
                    suggestion,
                    nameColumn: nameColumn,
                    highlighted: index == suggestionHighlight
                )
                out += text + "\r\n"
                rowWidths.append(width)
            }
        }

        let statusText = truncatedStatusLocked()
        out += "\u{1B}[2m\(statusText)\u{1B}[0m"
        rowWidths.append(Self.displayWidth(statusText[...]))

        drawnRowWidths = rowWidths
        // Activity row (if any) + top border precede the content rows.
        parkedLogicalRow = topOffset + 1 + cursorRow
        parkedColumn = 2 + cursorCol
        let up = (rowWidths.count - 1) - parkedLogicalRow
        if up > 0 {
            out += "\u{1B}[\(up)A"
        }
        out += "\u{1B}[\(parkedColumn + 1)G"
        return out
    }

    /// One suggestion panel row: ` /name <hint>  description`, truncated to
    /// the terminal width; the highlighted row is drawn in inverse video.
    /// Returns the rendered text and its display width.
    private func suggestionRowLocked(_ suggestion: Suggestion, nameColumn: Int, highlighted: Bool) -> (String, Int) {
        let namePad = String(repeating: " ", count: max(0, nameColumn - Self.displayWidth(suggestion.name[...])))
        var plain = "  /\(suggestion.name)\(namePad)"
        if !suggestion.argumentHint.isEmpty {
            plain += "  \(suggestion.argumentHint)"
        }
        if !suggestion.description.isEmpty {
            plain += "  \(suggestion.description)"
        }
        let drawWidth = max(20, termWidth - Self.drawSlack)
        var truncated = ""
        var width = 0
        for ch in plain {
            let cw = Self.charWidth(ch)
            if width + cw > drawWidth {
                break
            }
            truncated.append(ch)
            width += cw
        }
        if highlighted {
            let pad = String(repeating: " ", count: max(0, drawWidth - width))
            return ("\u{1B}[7m\(truncated)\(pad)\u{1B}[0m", drawWidth)
        }
        return ("\u{1B}[2m\(truncated)\u{1B}[0m", width)
    }

    /// Lay the prompt+buffer out into rows of `contentWidth` display cells and
    /// locate the cursor cell. Explicit newlines in the buffer break rows;
    /// every row after the first starts with a prompt-width indent so the text
    /// column stays aligned under the first line.
    private func layoutContentLocked(contentWidth: Int) -> (rows: [String], cursorRow: Int, cursorCol: Int) {
        let indent = String(repeating: " ", count: Self.promptWidth)
        var rows: [String] = []
        var current = Self.prompt
        var currentW = Self.promptWidth
        var cursorRow = 0
        var cursorCol = Self.promptWidth

        func newRow() {
            rows.append(current)
            current = indent
            currentW = Self.promptWidth
        }

        for (i, ch) in buffer.enumerated() {
            if ch == "\n" {
                // Cursor before the newline sits at the end of the current row.
                if i == cursor {
                    cursorRow = rows.count
                    cursorCol = currentW
                }
                newRow()
                continue
            }
            let w = Self.charWidth(ch)
            if w > 0, currentW + w > contentWidth {
                newRow()
            }
            if i == cursor {
                cursorRow = rows.count
                cursorCol = currentW
            }
            current.append(ch)
            currentW += w
        }
        if cursor == buffer.count {
            if currentW >= contentWidth {
                newRow()
            }
            cursorRow = rows.count
            cursorCol = currentW
        }
        rows.append(current)
        return (rows, cursorRow, cursorCol)
    }

    private func truncatedStatusLocked() -> String {
        var out = ""
        var w = 0
        let drawWidth = max(20, termWidth - Self.drawSlack)
        for ch in status {
            let cw = Self.charWidth(ch)
            if w + cw > drawWidth - 1 {
                break
            }
            out.append(ch)
            w += cw
        }
        return out
    }

    private func advanceOutputLineWidthLocked(for text: String) {
        if let lastNewline = text.lastIndex(of: "\n") {
            let tail = text[text.index(after: lastNewline)...]
            outputLineWidth = tail.isEmpty ? 0 : Self.displayWidth(tail)
        } else {
            outputLineWidth += Self.displayWidth(text[...])
        }
    }

    private func writeRaw(_ s: String) {
        let bytes = Array(s.utf8)
        _ = bytes.withUnsafeBytes { raw in
            write(STDOUT_FILENO, raw.baseAddress, raw.count)
        }
    }

    private func queryTerminalWidth() -> Int {
        var ws = winsize()
        if ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0, ws.ws_col > 0 {
            return Int(ws.ws_col)
        }
        return 80
    }

    /// Current terminal width in columns, for wrapping scrollback output.
    /// Thread-safe (a bare ioctl); callable off the render path.
    func outputColumns() -> Int {
        max(20, queryTerminalWidth())
    }

    // MARK: - Display width

    /// Display width; CSI escape sequences count as zero.
    ///
    /// Deliberately not wcwidth(): that is locale-dependent and returns -1 for
    /// every non-ASCII scalar in the default C locale, which collapsed all
    /// box-drawing/Japanese widths to 0, overflowed every padded row past the
    /// terminal width, and shifted the whole repaint geometry by one row per
    /// wrap (stale border lines piling up in the scrollback).
    static func displayWidth(_ s: Substring) -> Int {
        let scalars = Array(s.unicodeScalars)
        var width = 0
        var i = 0
        while i < scalars.count {
            if scalars[i].value == 0x1B {
                i += 1
                if i < scalars.count, scalars[i] == "[" {
                    i += 1
                    while i < scalars.count {
                        let v = scalars[i].value
                        i += 1
                        if v >= 0x40, v <= 0x7E {
                            break
                        }
                    }
                }
                continue
            }
            width += scalarWidth(scalars[i])
            i += 1
        }
        return width
    }

    static func charWidth(_ ch: Character) -> Int {
        var width = 0
        for scalar in ch.unicodeScalars {
            width += scalarWidth(scalar)
        }
        return width
    }

    /// Locale-independent cell width: East Asian Wide/Fullwidth ranges and
    /// emoji are 2, combining marks and zero-width formats are 0, everything
    /// else (including East Asian Ambiguous like box drawing, which iTerm2 and
    /// Terminal.app render narrow by default) is 1.
    private static func scalarWidth(_ scalar: Unicode.Scalar) -> Int {
        let v = scalar.value
        if v < 0x20 {
            return 0
        }
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format:
            return 0
        default:
            break
        }
        switch v {
        case 0x1100 ... 0x115F, // Hangul Jamo
             0x2E80 ... 0x303E, // CJK radicals / punctuation
             0x3041 ... 0x33FF, // kana, CJK symbols
             0x3400 ... 0x4DBF, // CJK ext A
             0x4E00 ... 0x9FFF, // CJK unified
             0xA000 ... 0xA4CF, // Yi
             0xAC00 ... 0xD7A3, // Hangul syllables
             0xF900 ... 0xFAFF, // CJK compatibility
             0xFE30 ... 0xFE4F, // CJK compatibility forms
             0xFF00 ... 0xFF60, // fullwidth forms
             0xFFE0 ... 0xFFE6,
             0x1F300 ... 0x1FAFF, // emoji
             0x20000 ... 0x3FFFD: // CJK ext B+
            return 2
        default:
            return 1
        }
    }

    // MARK: - Raw mode & resize

    private func enableRawMode() {
        var t = termios()
        guard tcgetattr(STDIN_FILENO, &t) == 0 else { return }
        savedTermios = t
        cfmakeraw(&t)
        // Keep signal generation (Ctrl+C → SIGINT handler) and output
        // post-processing ("\n" → CRLF) — we only want byte-wise input.
        t.c_lflag |= tcflag_t(ISIG)
        t.c_oflag |= tcflag_t(OPOST)
        tcsetattr(STDIN_FILENO, TCSANOW, &t)
    }

    private func watchResize() {
        signal(SIGWINCH, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: winchQueue)
        source.setEventHandler { [weak self] in
            self?.scheduleResizeRepaint()
        }
        source.resume()
        winchSource = source
    }

    /// Redraw immediately on every SIGWINCH — the rewrap-aware relative erase
    /// (clearBoxSequenceLocked counts each drawn row's physical rows at the
    /// CURRENT width) lands exactly on the box top at any narrowing speed,
    /// because the bottom-anchored box always has a screenful of rows above
    /// it to absorb the terminal's scrollback push. A trailing pass catches
    /// the final geometry after a coalesced burst.
    private func scheduleResizeRepaint() {
        lock.lock()
        if boxDrawn {
            redrawLocked()
        }
        lock.unlock()

        pendingResizeRepaint?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.boxDrawn {
                self.redrawLocked()
            }
            self.lock.unlock()
        }
        pendingResizeRepaint = work
        winchQueue.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func queryTerminalRows() -> Int {
        var ws = winsize()
        if ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0, ws.ws_row > 0 {
            return Int(ws.ws_row)
        }
        return 24
    }

    // MARK: - Key handling (reader thread)

    private func keyLoop() {
        while true {
            guard let byte = readByte() else {
                lineContinuation.finish()
                return
            }
            switch byte {
            case 0x0D: // CR — Return key in raw mode (ICRNL off) submits.
                // Backslash-continuation: a trailing `\` turns Enter into a
                // newline (works on every terminal). Otherwise Enter submits.
                if endsWithPendingBackslash() {
                    replaceTrailingBackslashWithNewline()
                } else {
                    submit()
                }
            case 0x0A:
                // LF — never produced by the Return key in raw mode, so it's a
                // dedicated newline: Ctrl+J, or Shift+Enter once mapped to send
                // LF (the claude-code `/terminal-setup` trick).
                // Backslash-continuation still applies.
                if endsWithPendingBackslash() {
                    replaceTrailingBackslashWithNewline()
                } else {
                    insertNewline()
                }
            case 0x09: // Tab — complete the highlighted suggestion
                completeSuggestion()
            case 0x7F, 0x08:
                backspace()
            case 0x04: // Ctrl+D on an empty line = EOF
                var isEmpty = false
                lock.lock()
                isEmpty = buffer.isEmpty
                lock.unlock()
                if isEmpty {
                    lineContinuation.finish()
                    return
                }
            case 0x01: // Ctrl+A
                moveCursor(to: 0)
            case 0x05: // Ctrl+E
                moveCursorToEnd()
            case 0x15: // Ctrl+U — kill to start
                editBuffer { buf, cur in
                    buf.removeSubrange(0 ..< cur)
                    cur = 0
                }
            case 0x0B: // Ctrl+K — kill to end
                editBuffer { buf, cur in
                    buf.removeSubrange(cur ..< buf.count)
                }
            case 0x17: // Ctrl+W — kill word backwards
                editBuffer { buf, cur in
                    var i = cur
                    while i > 0, buf[i - 1] == " " {
                        i -= 1
                    }
                    while i > 0, buf[i - 1] != " " {
                        i -= 1
                    }
                    buf.removeSubrange(i ..< cur)
                    cur = i
                }
            case 0x1B:
                handleEscape()
            default:
                if byte >= 0x20 {
                    insert(byte: byte)
                }
            }
        }
    }

    private func readByte() -> UInt8? {
        var byte: UInt8 = 0
        let n = read(STDIN_FILENO, &byte, 1)
        return n == 1 ? byte : nil
    }

    /// Distinguish a bare Esc keypress (clears the input, claude-code-style)
    /// from the start of a CSI/SS3 sequence by peeking with a short timeout.
    private func handleEscape() {
        var fds = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&fds, 1, 50) > 0, let second = readByte() else {
            editBuffer { buf, cur in
                buf.removeAll()
                cur = 0
            }
            return
        }
        if second == UInt8(ascii: "[") {
            var params: [UInt8] = []
            while let b = readByte() {
                if b >= 0x40, b <= 0x7E {
                    handleCSI(final: b, params: params)
                    return
                }
                params.append(b)
            }
        } else if second == UInt8(ascii: "O") {
            if let b = readByte() {
                handleCSI(final: b, params: [])
            }
        }
        // Other Alt-combos: swallow.
    }

    private func handleCSI(final: UInt8, params: [UInt8]) {
        switch final {
        case UInt8(ascii: "A"): // up — suggestion highlight only (no history)
            moveSuggestionHighlight(by: -1)
        case UInt8(ascii: "B"): // down
            moveSuggestionHighlight(by: 1)
        case UInt8(ascii: "C"):
            moveCursor(by: 1)
        case UInt8(ascii: "D"):
            moveCursor(by: -1)
        case UInt8(ascii: "H"):
            moveCursor(to: 0)
        case UInt8(ascii: "F"):
            moveCursorToEnd()
        case UInt8(ascii: "~") where params == [UInt8(ascii: "3")]: // delete forward
            editBuffer { buf, cur in
                if cur < buf.count {
                    buf.remove(at: cur)
                }
            }
        case UInt8(ascii: "~") where params == [UInt8(ascii: "1")]:
            moveCursor(to: 0)
        case UInt8(ascii: "~") where params == [UInt8(ascii: "4")]:
            moveCursorToEnd()
        default:
            break
        }
    }

    private func insert(byte: UInt8) {
        // Assemble one UTF-8 scalar (reads continuation bytes inline).
        var bytes = [byte]
        let continuations: Int
        switch byte {
        case 0xC0 ... 0xDF: continuations = 1
        case 0xE0 ... 0xEF: continuations = 2
        case 0xF0 ... 0xF7: continuations = 3
        default: continuations = 0
        }
        for _ in 0 ..< continuations {
            guard let b = readByte() else { return }
            bytes.append(b)
        }
        guard let s = String(bytes: bytes, encoding: .utf8), !s.isEmpty else { return }
        editBuffer { buf, cur in
            for ch in s {
                buf.insert(ch, at: cur)
                cur += 1
            }
        }
    }

    private func backspace() {
        editBuffer { buf, cur in
            if cur > 0 {
                buf.remove(at: cur - 1)
                cur -= 1
            }
        }
    }

    private func insertNewline() {
        editBuffer { buf, cur in
            buf.insert("\n", at: cur)
            cur += 1
        }
    }

    /// True when the character right before the cursor is a literal backslash
    /// (the backslash-continuation trigger for Enter).
    private func endsWithPendingBackslash() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cursor > 0 && buffer[cursor - 1] == "\\"
    }

    /// Turn a trailing `\` + Enter into a newline: drop the backslash and
    /// insert a newline in its place.
    private func replaceTrailingBackslashWithNewline() {
        editBuffer { buf, cur in
            guard cur > 0, buf[cur - 1] == "\\" else { return }
            buf[cur - 1] = "\n"
        }
    }

    private func editBuffer(_ mutate: (inout [Character], inout Int) -> Void) {
        lock.lock()
        mutate(&buffer, &cursor)
        cursor = min(max(0, cursor), buffer.count)
        suggestionHighlight = 0
        redrawLocked()
        lock.unlock()
    }

    private func moveSuggestionHighlight(by delta: Int) {
        lock.lock()
        let count = visibleSuggestionsLocked().count
        if count > 0 {
            suggestionHighlight = ((suggestionHighlight + delta) % count + count) % count
            redrawLocked()
        }
        lock.unlock()
    }

    /// Tab: put the highlighted command name into the buffer (with a trailing
    /// space, ready for arguments) without submitting.
    private func completeSuggestion() {
        lock.lock()
        let suggestions = visibleSuggestionsLocked()
        if !suggestions.isEmpty {
            let chosen = suggestions[min(suggestionHighlight, suggestions.count - 1)]
            buffer = Array("/\(chosen.name) ")
            cursor = buffer.count
            suggestionHighlight = 0
            redrawLocked()
        }
        lock.unlock()
    }

    private func moveCursor(by delta: Int) {
        lock.lock()
        cursor = min(max(0, cursor + delta), buffer.count)
        redrawLocked()
        lock.unlock()
    }

    private func moveCursor(to index: Int) {
        lock.lock()
        cursor = min(max(0, index), buffer.count)
        redrawLocked()
        lock.unlock()
    }

    private func moveCursorToEnd() {
        lock.lock()
        cursor = buffer.count
        redrawLocked()
        lock.unlock()
    }

    private func submit() {
        lock.lock()
        var line = String(buffer)
        // Enter with the suggestion panel open submits the highlighted command
        // (same as the app UI). Once arguments are being typed the panel is
        // already hidden and the raw line goes through.
        let suggestions = visibleSuggestionsLocked()
        if !suggestions.isEmpty, !line.contains(" ") {
            line = "/\(suggestions[min(suggestionHighlight, suggestions.count - 1)].name)"
        }
        buffer.removeAll()
        cursor = 0
        suggestionHighlight = 0
        redrawLocked()
        lock.unlock()
        lineContinuation.yield(line)
    }
}
