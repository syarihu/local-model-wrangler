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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(MarkdownText.cachedBlocks(content).enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
        }
    }

    private func renderInlineMarkdown(_ text: String) -> Text {
        Text(MarkdownText.cachedInlineAttributed(text))
    }

    private func renderHeading(level: Int, text: String) -> some View {
        let font: Font = switch level {
        case 1: .title2.bold()
        case 2: .title3.bold()
        default: .headline
        }
        return renderInlineMarkdown(text)
            .font(font)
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

    // MARK: - Block parsing

    enum Block {
        case text(String)
        case codeBlock(language: String?, code: String)
        case list(items: [String], ordered: Bool)
        case heading(level: Int, text: String)
    }

    // MARK: - Cache

    /// ストリーミング中に他メッセージの body 再評価が走っても、内容が変わっていない
    /// メッセージは parse / Markdown 解析をスキップできるようにするキャッシュ。
    /// NSCache はメモリ圧で自動退避され、countLimit で上限も決まる。
    private static let blocksCache: NSCache<NSString, CachedBlocks> = {
        let cache = NSCache<NSString, CachedBlocks>()
        cache.countLimit = 256
        return cache
    }()

    private static let inlineCache: NSCache<NSString, CachedAttributed> = {
        let cache = NSCache<NSString, CachedAttributed>()
        cache.countLimit = 1024
        return cache
    }()

    fileprivate static func cachedBlocks(_ source: String) -> [Block] {
        let key = source as NSString
        if let hit = blocksCache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = parseBlocks(source)
        blocksCache.setObject(CachedBlocks(parsed), forKey: key)
        return parsed
    }

    fileprivate static func cachedInlineAttributed(_ text: String) -> AttributedString {
        let key = text as NSString
        if let hit = inlineCache.object(forKey: key) {
            return hit.value
        }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        let value = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        inlineCache.setObject(CachedAttributed(value), forKey: key)
        return value
    }

    private static func parseBlocks(_ source: String) -> [Block] {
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

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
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

    private static func parseListItem(_ line: String) -> (text: String, ordered: Bool)? {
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

// MARK: - Code block

private struct CodeBlockView: View {
    let language: String?
    let code: String
    @State private var copied: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if let language, !language.isEmpty {
                    Text(language)
                        .font(.caption2.bold())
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
                    .font(.caption2)
                    .foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.12))

            // ストリーミング中の長いコードブロックを SwiftUI `Text` で描画すると
            // 再レイアウトが線形コストになりメインスレッドが詰まる。`MonospacedTextView`
            // (TextKit) に逃がして、コード本体はコンテナ幅で word-wrap させる。
            // 旧来の横スクロールは捨てるが、チャット幅では折り返しの方が読みやすい。
            MonospacedTextView(attributedText: Self.codeAttributed(code))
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

    private static func codeAttributed(_ source: String) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        return NSAttributedString(
            string: source,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.labelColor
            ]
        )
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
