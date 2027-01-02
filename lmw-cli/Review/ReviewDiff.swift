import Foundation

/// One changed file of a patch, with its hunks already rendered for the prompt.
struct ReviewFile: Equatable {
    enum Status: String {
        case modified
        case added
        case deleted
        case renamed
        case copied
        case modeChanged = "mode changed"
        case typeChanged = "type changed"
    }

    struct Hunk: Equatable {
        var header: String
        var lines: [String]
    }

    var path: String
    var oldPath: String?
    var status: Status = .modified
    /// Set when the mode of the file changed.
    var oldMode: String?
    var newMode: String?
    var isBinary = false
    var additions = 0
    var deletions = 0
    var hunks: [Hunk] = []
}

struct ReviewSkipped: Codable, Equatable {
    var file: String
    var reason: String
}

/// Parses `git diff` output. Lines are split on the byte 0x0A: "\r\n" is a
/// single Character, so splitting a String would miss CRLF line ends.
enum ReviewDiff {
    static let maxLineCharacters = 500
    static let cutMarker = "… (cut)"

    private static let lockFiles: Set<String> = [
        "Package.resolved", "package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml",
        "bun.lock", "Cargo.lock", "Gemfile.lock", "Podfile.lock", "composer.lock", "poetry.lock",
        "uv.lock", "go.sum", "gradle.lockfile"
    ]

    static func isLockFile(_ path: String) -> Bool {
        lockFiles.contains((path as NSString).lastPathComponent)
    }

    static func lines(_ data: Data) -> [String] {
        var parts = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        if parts.last?.isEmpty == true {
            parts.removeLast()
        }
        return parts.map { part in
            // Invalid bytes are replaced rather than dropping the line.
            // swiftlint:disable:next optional_data_string_conversion
            String(decoding: part.last == 0x0D ? part.dropLast() : part, as: UTF8.self)
        }
    }

    static func parse(_ data: Data) -> [ReviewFile] {
        var parser = Parser()
        for line in lines(data) {
            parser.feed(line)
        }
        return parser.finish()
    }

    /// Takes out what is never sent to the model.
    static func filter(_ files: [ReviewFile]) -> (files: [ReviewFile], skipped: [ReviewSkipped]) {
        var kept: [ReviewFile] = []
        var skipped: [ReviewSkipped] = []
        for file in files {
            if file.isBinary {
                skipped.append(.init(file: file.path, reason: "binary"))
            } else if isLockFile(file.path) {
                skipped.append(.init(file: file.path, reason: "lock file"))
            } else {
                kept.append(file)
            }
        }
        return (kept, skipped)
    }

    /// A whole untracked file, shown as added.
    static func addedFile(path: String, content: Data) -> ReviewFile {
        let text = lines(content)
        var file = ReviewFile(path: path, status: .added, additions: text.count)
        if !text.isEmpty {
            file.hunks = [.init(
                header: "@@ -0,0 +1,\(text.count) @@",
                lines: text.enumerated().map { render(number: $0.offset + 1, sign: "+", code: $0.element) }
            )]
        }
        return file
    }

    static func render(number: Int?, sign: Character, code: String) -> String {
        let column = number.map(String.init) ?? ""
        let padding = String(repeating: " ", count: max(0, 5 - column.count))
        var code = code
        if code.count > maxLineCharacters {
            code = String(code.prefix(maxLineCharacters)) + cutMarker
        }
        return "\(padding)\(column) \(sign) \(code)"
    }

    // MARK: - Paths

    /// Undoes git's C-style quoting of a path. `text` starts at the opening
    /// quote; anything after the closing one is ignored.
    static func unquote(_ text: String) -> String {
        guard text.hasPrefix("\"") else { return text }
        let escapes: [UInt8: UInt8] = [
            UInt8(ascii: "a"): 7, UInt8(ascii: "b"): 8, UInt8(ascii: "t"): 9, UInt8(ascii: "n"): 10,
            UInt8(ascii: "v"): 11, UInt8(ascii: "f"): 12, UInt8(ascii: "r"): 13
        ]
        var bytes: [UInt8] = []
        var input = Array(text.utf8.dropFirst())[...]
        while let byte = input.popFirst(), byte != UInt8(ascii: "\"") {
            guard byte == UInt8(ascii: "\\"), let next = input.popFirst() else {
                bytes.append(byte)
                continue
            }
            // git writes other bytes as exactly three octal digits.
            let digits = [next] + input.prefix(2)
            if digits.count == 3, digits.allSatisfy((UInt8(ascii: "0") ... UInt8(ascii: "7")).contains) {
                let value = digits.reduce(0) { $0 * 8 + Int($1 - UInt8(ascii: "0")) }
                bytes.append(UInt8(truncatingIfNeeded: value))
                input.removeFirst(2)
            } else {
                bytes.append(escapes[next] ?? next)
            }
        }
        // swiftlint:disable:next optional_data_string_conversion
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The path of a `---` / `+++` line without its `a/` or `b/` prefix.
    private static func sidePath(_ text: String) -> String {
        var text = text
        if text.hasPrefix("\"") {
            text = unquote(text)
        } else if text.hasSuffix("\t") {
            // git ends a path that has spaces with a tab.
            text.removeLast()
        }
        return String(text.dropFirst(2))
    }

    /// The path of `diff --git a/P b/P`, for entries with no other path line.
    /// Renames and copies name their paths on lines of their own.
    private static func headerPath(_ rest: String) -> String {
        if rest.hasPrefix("\"") {
            return String(unquote(rest).dropFirst(2))
        }
        let bytes = Array(rest.utf8)
        let length = max(0, (bytes.count - 5) / 2)
        // swiftlint:disable:next optional_data_string_conversion
        return String(decoding: bytes.dropFirst(2).prefix(length), as: UTF8.self)
    }

    // MARK: - Parser

    private struct Parser {
        private var files: [ReviewFile] = []
        private var file: ReviewFile?
        private var oldLeft = 0
        private var newLeft = 0
        private var newNumber = 0

        mutating func feed(_ line: String) {
            // The counts of the hunk header say where a hunk ends: its content
            // can look like any header.
            if oldLeft > 0 || newLeft > 0 {
                content(line)
            } else if line.hasPrefix("diff --git ") {
                close()
                file = ReviewFile(path: ReviewDiff.headerPath(String(line.dropFirst(11))))
            } else if line.hasPrefix("@@ ") {
                hunk(line)
            } else if line.hasPrefix("\\") {
                append(line)
            } else {
                header(line)
            }
        }

        mutating func finish() -> [ReviewFile] {
            close()
            return files
        }

        private mutating func close() {
            guard var done = file else { return }
            file = nil
            oldLeft = 0
            newLeft = 0
            // A type change is written as a deletion followed by an addition.
            if done.status == .added, let previous = files.last, previous.status == .deleted,
               previous.path == done.path {
                files.removeLast()
                done.status = .typeChanged
                done.deletions = previous.deletions
            }
            files.append(done)
        }

        private mutating func header(_ line: String) {
            guard file != nil else { return }
            if line.hasPrefix("new file mode") {
                file?.status = .added
            } else if line.hasPrefix("deleted file mode") {
                file?.status = .deleted
            } else if line.hasPrefix("old mode ") {
                file?.oldMode = String(line.dropFirst(9))
            } else if line.hasPrefix("new mode ") {
                file?.newMode = String(line.dropFirst(9))
                file?.status = .modeChanged
            } else if line.hasPrefix("rename from ") {
                file?.oldPath = ReviewDiff.unquote(String(line.dropFirst(12)))
            } else if line.hasPrefix("rename to ") {
                file?.path = ReviewDiff.unquote(String(line.dropFirst(10)))
                file?.status = .renamed
            } else if line.hasPrefix("copy from ") {
                file?.oldPath = ReviewDiff.unquote(String(line.dropFirst(10)))
            } else if line.hasPrefix("copy to ") {
                file?.path = ReviewDiff.unquote(String(line.dropFirst(8)))
                file?.status = .copied
            } else if line.hasPrefix("+++ "), line != "+++ /dev/null" {
                file?.path = ReviewDiff.sidePath(String(line.dropFirst(4)))
            } else if line.hasPrefix("--- "), line != "--- /dev/null", file?.status == .deleted {
                file?.path = ReviewDiff.sidePath(String(line.dropFirst(4)))
            } else if line.hasPrefix("Binary files ") || line == "GIT binary patch" {
                file?.isBinary = true
            }
        }

        private mutating func hunk(_ line: String) {
            let fields = line.split(separator: " ")
            guard fields.count >= 3 else { return }
            func range(_ field: Substring) -> (start: Int, count: Int) {
                let numbers = field.dropFirst().split(separator: ",")
                let start = numbers.first.flatMap { Int($0) } ?? 0
                return (start, numbers.count > 1 ? Int(numbers[1]) ?? 0 : 1)
            }
            oldLeft = range(fields[1]).count
            (newNumber, newLeft) = range(fields[2])
            // A mode change with edits is an ordinary modification.
            if file?.status == .modeChanged {
                file?.status = .modified
            }
            file?.hunks.append(.init(header: line, lines: []))
        }

        private mutating func content(_ line: String) {
            let code = String(line.unicodeScalars.dropFirst())
            switch line.unicodeScalars.first {
            case "+":
                append(ReviewDiff.render(number: newNumber, sign: "+", code: code))
                file?.additions += 1
                newNumber += 1
                newLeft -= 1
            case "-":
                append(ReviewDiff.render(number: nil, sign: "-", code: code))
                file?.deletions += 1
                oldLeft -= 1
            case "\\":
                append(line)
            default:
                append(ReviewDiff.render(number: newNumber, sign: " ", code: code))
                newNumber += 1
                oldLeft -= 1
                newLeft -= 1
            }
        }

        private mutating func append(_ line: String) {
            guard let index = file?.hunks.indices.last else { return }
            file?.hunks[index].lines.append(line)
        }
    }
}
