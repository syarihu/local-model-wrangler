/// Packs files, in order, into parts of at most `limit` UTF-8 bytes.
enum ReviewSplitter {
    static func split(_ files: [ReviewFile], limit: Int) -> [String] {
        var packer = Packer(limit: limit)
        for file in files {
            packer.add(file)
        }
        packer.flush()
        return packer.parts
    }

    static func heading(_ file: ReviewFile) -> String {
        var name = file.path
        if let old = file.oldPath {
            name = "\(old) -> \(file.path)"
        }
        var detail = file.status.rawValue
        if let old = file.oldMode, let new = file.newMode {
            detail += ", mode \(old) -> \(new)"
        }
        if file.status == .deleted {
            detail += ", \(file.deletions) lines removed"
        }
        return "### \(Repl.printable(name)) (\(detail))"
    }

    /// `text` cut to at most `bytes` UTF-8 bytes, between characters.
    static func cut(_ text: String, toBytes bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        let marker = ReviewDiff.cutMarker
        let room = bytes - marker.utf8.count
        var result = ""
        var used = 0
        for scalar in text.unicodeScalars {
            let width = String(scalar).utf8.count
            guard used + width <= max(room, 0) else { break }
            result.unicodeScalars.append(scalar)
            used += width
        }
        return room >= 0 ? result + marker : result
    }

    private struct Packer {
        let limit: Int
        var parts: [String] = []
        private var current = ""

        init(limit: Int) {
            self.limit = limit
        }

        mutating func flush() {
            if !current.isEmpty {
                parts.append(current)
            }
            current = ""
        }

        /// A file header, a hunk header and one line always fit together.
        mutating func add(_ file: ReviewFile) {
            let title = ReviewSplitter.cut(ReviewSplitter.heading(file), toBytes: limit / 4 - 1) + "\n"
            // A deleted file is only named: its old content needs no review.
            let hunks = file.status == .deleted ? [] : file.hunks.map { hunk in
                (
                    header: ReviewSplitter.cut(hunk.header, toBytes: limit / 4 - 1) + "\n",
                    lines: hunk.lines.map { ReviewSplitter.cut($0, toBytes: limit / 2 - 1) + "\n" }
                )
            }
            let whole = title + hunks.map { $0.header + $0.lines.joined() }.joined()
            if fits(whole) {
                current += whole
                return
            }
            if whole.utf8.count <= limit {
                flush()
                current = whole
                return
            }
            var needsTitle = true
            for hunk in hunks {
                let block = hunk.header + hunk.lines.joined()
                if fits((needsTitle ? title : "") + block) {
                    current += (needsTitle ? title : "") + block
                    needsTitle = false
                } else if (title + block).utf8.count <= limit {
                    flush()
                    current = title + block
                    needsTitle = false
                } else {
                    var needsHeader = true
                    for line in hunk.lines {
                        let piece = (needsTitle ? title : "") + (needsHeader ? hunk.header : "") + line
                        if fits(piece) {
                            current += piece
                        } else {
                            flush()
                            current = title + hunk.header + line
                        }
                        needsTitle = false
                        needsHeader = false
                    }
                }
            }
        }

        private func fits(_ text: String) -> Bool {
            current.utf8.count + text.utf8.count <= limit
        }
    }
}
