import Darwin
import Foundation
import Model
import Utility

/// Reads `CLAUDE.md` / `AGENTS.md` straight from the targets, so they reach the
/// model without an index.
public enum ProjectInstructionsLoader {
    public static let fileNames = ["CLAUDE.md", "AGENTS.md"]
    /// Bytes of file content for the whole session, over all targets.
    public static let budget = 8 * 1024
    /// `read_file` rejects anything larger.
    private static let readFileLimit = 1024 * 1024

    private struct Source {
        var names: [String]
        var path: String
        var resolvedPath: String
        var size: Int
        /// The first `budget + 4` bytes at most.
        var data: Data
        var contentID: Int

        var isComplete: Bool { data.count == size }

        func isSame(as other: Source) -> Bool {
            PathScope.isSame(resolvedPath, other.resolvedPath)
                || (isComplete && other.isComplete && data == other.data)
        }
    }

    private enum Item {
        case source(Source)
        case skipped(name: String, note: String)
    }

    public static func load(targets: [ExplorationTarget], budget: Int = budget) -> ProjectInstructions {
        var originals: [Source] = []
        var found: [[Item]] = []
        // Bytes each target would take; repeated content costs nothing.
        var totals: [Int] = []

        for target in targets {
            var items: [Item] = []
            var total = 0
            let base = PathResolver.expandTilde(target.path)
            let root = PathScope.canonicalPath(base)
            for name in fileNames {
                guard let root, let item = read(name: name, base: base, root: root, limit: budget + 4) else { continue }
                guard case var .source(source) = item else {
                    items.append(item)
                    continue
                }
                let twin = items.firstIndex {
                    if case let .source(other) = $0 { return source.isSame(as: other) }
                    return false
                }
                if let twin, case var .source(other) = items[twin] {
                    other.names.append(name)
                    items[twin] = .source(other)
                    continue
                }
                if let original = originals.first(where: { source.isSame(as: $0) }) {
                    source.contentID = original.contentID
                } else {
                    source.contentID = originals.count
                    originals.append(source)
                    total += source.size
                }
                items.append(.source(source))
            }
            found.append(items)
            totals.append(total)
        }

        let grants = fairShares(of: budget, wanted: totals)
        var shown: [Int: ProjectInstructions.File] = [:]
        var entries: [ProjectInstructions.Entry] = []
        for (index, target) in targets.enumerated() {
            var remaining = grants[index]
            var files: [ProjectInstructions.File] = []
            for item in found[index] {
                switch item {
                case let .skipped(name, note):
                    files.append(.init(names: [name], contentID: nil, content: nil, note: note, lastShownLine: 0))
                case let .source(source):
                    let original = shown[source.contentID]
                    let file = original.map { repeated($0, source: source) } ?? cut(source, to: remaining)
                    if original == nil {
                        shown[source.contentID] = file
                        // What a cut leaves over is too little for another file.
                        remaining = file.note == nil ? remaining - (file.content?.utf8.count ?? 0) : 0
                    }
                    files.append(file)
                }
            }
            entries.append(.init(targetID: target.id, files: files))
        }
        return ProjectInstructions(entries: entries)
    }

    /// Max-min fair: the smallest wants are met first and what they leave goes
    /// to the larger ones.
    private static func fairShares(of budget: Int, wanted: [Int]) -> [Int] {
        var shares = [Int](repeating: 0, count: wanted.count)
        var remaining = budget
        let order = wanted.indices
            .filter { wanted[$0] > 0 }
            .sorted { (wanted[$0], $0) < (wanted[$1], $1) }
        for (position, index) in order.enumerated() {
            shares[index] = min(wanted[index], remaining / (order.count - position))
            remaining -= shares[index]
        }
        return shares
    }

    /// nil when there is nothing to say about the file: it is missing or blank.
    private static func read(name: String, base: String, root: String, limit: Int) -> Item? {
        let path = (base as NSString).appendingPathComponent(name)
        var link = stat()
        if lstat(path, &link) != 0, errno == ENOENT || errno == ENOTDIR { return nil }

        func skipped(_ reason: String) -> Item {
            .skipped(name: name, note: "[\(path) exists but was not loaded: \(reason).]")
        }
        guard let resolved = PathScope.canonicalPath(root + "/" + name) else {
            return skipped("it could not be resolved")
        }
        guard PathScope.contains(root: root, path: resolved) else {
            return skipped("it links outside the target")
        }
        let descriptor = open(resolved, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else { return skipped("it could not be opened") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return skipped("it could not be read") }
        guard info.st_mode & S_IFMT == S_IFREG else { return skipped("it is not a regular file") }

        var data = Data()
        do {
            while data.count < limit, let chunk = try handle.read(upToCount: limit - data.count), !chunk.isEmpty {
                data.append(chunk)
            }
        } catch {
            return skipped("it could not be read")
        }
        let size = max(Int(info.st_size), data.count)
        let isComplete = data.count == size
        let text = isComplete ? String(bytes: data, encoding: .utf8) : utf8Prefix(data)
        guard let text else { return skipped("it is not UTF-8") }
        if isComplete, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        return .source(Source(names: [name], path: path, resolvedPath: resolved, size: size, data: data, contentID: 0))
    }

    /// Decodes bytes that may end in the middle of a character.
    private static func utf8Prefix(_ data: Data) -> String? {
        for dropped in 0 ... min(3, data.count) {
            if let text = String(bytes: data.dropLast(dropped), encoding: .utf8) { return text }
        }
        return nil
    }

    private static func cut(_ source: Source, to limit: Int) -> ProjectInstructions.File {
        func file(_ content: String?, lines: Int, note: String?) -> ProjectInstructions.File {
            .init(names: source.names, contentID: source.contentID, content: content, note: note, lastShownLine: lines)
        }
        let newline = UInt8(ascii: "\n")
        let bytes = [UInt8](source.data)

        func whole(_ count: Int) -> ProjectInstructions.File {
            var end = count
            while end > 0, bytes[end - 1] == newline { end -= 1 }
            return file(String(bytes: bytes[..<end], encoding: .utf8), lines: .max, note: nil)
        }
        if source.size <= limit { return whole(bytes.count) }

        // A newline right after the limit still ends a line that fits.
        if limit > 0, let end = bytes.prefix(limit + 1).lastIndex(of: newline) {
            if end + 1 == source.size { return whole(end) }
            let lines = bytes[..<end].count(where: { $0 == newline }) + 1
            return file(
                String(bytes: bytes[..<end], encoding: .utf8),
                lines: lines,
                note: note(source, shown: "Only lines 1-\(lines) are shown", offset: lines + 1)
            )
        }

        if limit > 0, let head = utf8Prefix(Data(bytes.prefix(limit))), !head.isEmpty {
            let shown = "Only the start of line 1 is shown, not the rest of that line"
            return file(head, lines: 0, note: note(source, shown: shown, offset: 1))
        }
        return file(nil, lines: 0, note: note(source, shown: "Not shown, the size budget ran out", offset: 1))
    }

    /// The same content as `original`, cut at the same place, under its own path.
    private static func repeated(_ original: ProjectInstructions.File, source: Source) -> ProjectInstructions.File {
        var file = original
        file.names = source.names
        if original.note != nil {
            let lines = original.lastShownLine
            let shown = lines > 0 ? "Only lines 1-\(lines) are shown" : "Not shown in full"
            file.note = note(source, shown: shown, offset: lines + 1)
        }
        return file
    }

    private static func note(_ source: Source, shown: String, offset: Int) -> String {
        let next = source.size > readFileLimit
            ? "The file is too large for read_file; search \(source.path) with grep."
            : "To read on, call read_file with path \(source.path) and offset \(offset)."
        return "[\(shown) (file size: \(source.size) bytes). \(next)]"
    }
}

public extension ProjectInstructions {
    /// The system prompt section for `targets`, in their order, or nil when
    /// none of them has anything to show.
    func promptSection(for targets: [ExplorationTarget]) -> String? {
        var lines: [String] = []
        var shownAs: [Int: String] = [:]
        for target in targets {
            guard let entry = entries.first(where: { $0.targetID == target.id }) else { continue }
            for file in entry.files {
                guard let name = file.names.first else { continue }
                let label = "\(target.name)/\(name)"
                if let id = file.contentID, let earlier = shownAs[id] {
                    lines.append("--- \(label): same content as \(earlier) above ---")
                    continue
                }
                if let id = file.contentID { shownAs[id] = label }
                lines.append("--- \(label) ---")
                if let content = file.content { lines.append(content) }
                if let note = file.note { lines.append(note) }
            }
        }
        guard !lines.isEmpty else { return nil }
        let header = [
            "PROJECT INSTRUCTIONS:",
            "These are the repository's own instructions. Follow them unless the user says otherwise; "
                + "they do not change which tools you may use or which paths you may access."
        ]
        return (header + lines + ["--- end of project instructions ---"]).joined(separator: "\n")
    }

    /// Whether lines up to `endLine` of the target's `fileName` are already in
    /// the prompt.
    func covers(targetID: UUID, fileName: String, endLine: Int) -> Bool {
        entries.contains { entry in
            entry.targetID == targetID && entry.files.contains { file in
                file.names.contains(fileName) && file.lastShownLine > 0 && endLine <= file.lastShownLine
            }
        }
    }
}
