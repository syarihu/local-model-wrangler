import AppKit
@testable import DesignSystem
import Foundation
import Testing

@Suite("DesignSystem Tests")
@MainActor
struct DesignSystemTests {
    @Test("ChatZoomMetrics default and custom initialization")
    func chatZoomMetrics() {
        let defaultMetrics = ChatZoomMetrics.defaultMetrics
        #expect(defaultMetrics.scale == 1.0)

        let custom = ChatZoomMetrics(scale: 1.5)
        #expect(custom.scale == 1.5)
        #expect(custom != defaultMetrics)
    }

    @Test("ChatFontSize base point values")
    func chatFontSizes() {
        #expect(ChatFontSize.largeTitle.basePoints == 26)
        #expect(ChatFontSize.title.basePoints == 22)
        #expect(ChatFontSize.body.basePoints == 13)
        #expect(ChatFontSize.caption.basePoints == 10)
    }

    @Test("MarkdownText copy label provider configuration")
    func markdownTextProviders() {
        #expect(MarkdownText.copyLabelProvider() == "Copy")
        #expect(MarkdownText.copiedLabelProvider() == "Copied")

        MarkdownText.copyLabelProvider = { "コピー" }
        MarkdownText.copiedLabelProvider = { "コピー完了" }

        #expect(MarkdownText.copyLabelProvider() == "コピー")
        #expect(MarkdownText.copiedLabelProvider() == "コピー完了")

        // Reset
        MarkdownText.copyLabelProvider = { "Copy" }
        MarkdownText.copiedLabelProvider = { "Copied" }
    }

    @Test("MonospacedTextView custom attribute key")
    func monospacedKey() {
        #expect(NSAttributedString.Key.lineBackgroundColor.rawValue == "monospacedLineBackgroundColor")
    }

    @Test("MarkdownText block parsing")
    func markdownBlockParsing() {
        let markdown = """
        # Heading 1

        This is a paragraph with `inline code`.

        ```swift
        let x = 42
        ```
        """
        let view = MarkdownText(content: markdown)
        #expect(view.content == markdown)
    }
}
