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

    private let lock = NSLock()
    private var buffer: [Character] = []
    private var cursor = 0
    private var status = ""
    private var boxDrawn = false
    private var outputColumn = 0
    private var termWidth = 80
    private var totalRows = 0
    private var parkedRowsFromTop = 0
    private var savedTermios: termios?
    private var winchSource: DispatchSourceSignal?

    private static let prompt = "❯ "
    private static let promptWidth = 2

    init() {
        interactive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        var continuation: AsyncStream<String>.Continuation!
        lines = AsyncStream { continuation = $0 }
        lineContinuation = continuation
    }

    func start() {
        if interactive {
            enableRawMode()
            watchResize()
            lock.lock()
            writeRaw("\u{1B}[?25l" + boxSequenceLocked() + "\u{1B}[?25h")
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
        if outputColumn > 0 {
            // The partial line sits one row above where the box top was.
            seq += "\u{1B}[1A\u{1B}[\(outputColumn + 1)G"
        }
        seq += text
        advanceOutputColumnLocked(for: text)
        if outputColumn > 0 {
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

    /// Replace the input buffer (used to hand back a line typed while a turn
    /// was still streaming).
    func setBuffer(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        buffer = Array(text)
        cursor = buffer.count
        redrawLocked()
    }

    // MARK: - Rendering (lock held)

    private func redrawLocked() {
        guard interactive else { return }
        writeRaw("\u{1B}[?25l" + clearBoxSequenceLocked() + boxSequenceLocked() + "\u{1B}[?25h")
        boxDrawn = true
    }

    /// Cursor is parked inside the box at the editing position; move from
    /// there to the box's top-left and wipe everything below.
    private func clearBoxSequenceLocked() -> String {
        guard boxDrawn else { return "" }
        var seq = ""
        if parkedRowsFromTop > 0 {
            seq += "\u{1B}[\(parkedRowsFromTop)A"
        }
        seq += "\r\u{1B}[0J"
        return seq
    }

    /// Draw border + content + border + status, then park the cursor at the
    /// editing position. Assumes the cursor starts at column 0 of a fresh row.
    private func boxSequenceLocked() -> String {
        termWidth = max(20, queryTerminalWidth())
        let contentWidth = termWidth - 4
        let (rows, cursorRow, cursorCol) = layoutContentLocked(contentWidth: contentWidth)

        let horizontal = String(repeating: "─", count: termWidth - 2)
        var out = "╭\(horizontal)╮\r\n"
        for row in rows {
            let pad = max(0, contentWidth - Self.displayWidth(row[...]))
            out += "│ \(row)\(String(repeating: " ", count: pad)) │\r\n"
        }
        out += "╰\(horizontal)╯\r\n"
        out += "\u{1B}[2m\(truncatedStatusLocked())\u{1B}[0m"

        totalRows = rows.count + 3
        parkedRowsFromTop = 1 + cursorRow
        let up = (totalRows - 1) - parkedRowsFromTop
        if up > 0 {
            out += "\u{1B}[\(up)A"
        }
        out += "\u{1B}[\(2 + cursorCol + 1)G"
        return out
    }

    /// Wrap prompt+buffer into rows of `contentWidth` display cells and locate
    /// the cursor cell.
    private func layoutContentLocked(contentWidth: Int) -> (rows: [String], cursorRow: Int, cursorCol: Int) {
        var rows: [String] = []
        var current = Self.prompt
        var currentW = Self.promptWidth
        var cursorRow = 0
        var cursorCol = Self.promptWidth
        for (i, ch) in buffer.enumerated() {
            let w = Self.charWidth(ch)
            if w > 0, currentW + w > contentWidth {
                rows.append(current)
                current = ""
                currentW = 0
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
                rows.append(current)
                current = ""
                currentW = 0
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
        for ch in status {
            let cw = Self.charWidth(ch)
            if w + cw > termWidth - 1 {
                break
            }
            out.append(ch)
            w += cw
        }
        return out
    }

    private func advanceOutputColumnLocked(for text: String) {
        let width = max(1, termWidth)
        if let lastNewline = text.lastIndex(of: "\n") {
            let tail = text[text.index(after: lastNewline)...]
            outputColumn = tail.isEmpty ? 0 : Self.displayWidth(tail) % width
        } else {
            outputColumn = (outputColumn + Self.displayWidth(text[...])) % width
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
        let source = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: DispatchQueue(label: "lmw-winch"))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            // A resize reflows old rows unpredictably; just redraw the box at
            // the new width and accept scrollback artifacts (same trade-off
            // claude code makes).
            self.redrawLocked()
            self.lock.unlock()
        }
        source.resume()
        winchSource = source
    }

    // MARK: - Key handling (reader thread)

    private func keyLoop() {
        while true {
            guard let byte = readByte() else {
                lineContinuation.finish()
                return
            }
            switch byte {
            case 0x0D, 0x0A:
                submit()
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

    private func editBuffer(_ mutate: (inout [Character], inout Int) -> Void) {
        lock.lock()
        mutate(&buffer, &cursor)
        cursor = min(max(0, cursor), buffer.count)
        redrawLocked()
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
        let line = String(buffer)
        buffer.removeAll()
        cursor = 0
        redrawLocked()
        lock.unlock()
        lineContinuation.yield(line)
    }
}
