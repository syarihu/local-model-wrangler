import AppKit
import SwiftUI

/// Shared monospace display view for calling AppKit/TextKit from SwiftUI.
///
/// Stacking SwiftUI `Text` per line in a `VStack` stalls the main thread and causes "not
/// responding" with streaming re-draw and huge text, so offload hot paths (diff display, server
/// logs, etc.) to TextKit. Since layout is completed inside a single `NSTextView`, the layout cost
/// does not grow super-linearly as the number of lines increases.
///
/// The background color extending to the end of the line (Claude Code-style diff) is achieved by
/// subclassing `NSLayoutManager` and overriding `drawBackground(forGlyphRange:at:)` — avoiding the
/// problem that `NSAttributedString.Key.backgroundColor` only paints the character width.
public extension NSAttributedString.Key {
    /// Custom attribute specifying a background color that extends to the end of the line. The
    /// value is `NSColor`. `LineBackgroundLayoutManager` reads this attribute and draws it.
    static let lineBackgroundColor = NSAttributedString.Key("monospacedLineBackgroundColor")
}

// MARK: - LineBackgroundLayoutManager

/// An `NSLayoutManager` that paints ranges with the `.lineBackgroundColor` attribute as a band
/// extending to the end of the line. The standard `.backgroundColor` only paints the width of the
/// character glyphs, so a Claude Code-style diff display needs custom drawing.
public final class LineBackgroundLayoutManager: NSLayoutManager {
    /// Counter indicating whether one of its own draw-family methods is in progress. Int to guard
    /// against re-entry. The `invalidateDisplay...` override reads this and does nothing while in
    /// draw.
    private var drawCycleDepth: Int = 0

    override public func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        drawCycleDepth += 1
        defer { drawCycleDepth -= 1 }

        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)

        guard let textStorage = textStorage else { return }

        // Expand to line boundaries before iterating to avoid per-glyph attribute queries.
        let characterRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let string = textStorage.string as NSString

        var currentLineStart = 0
        while currentLineStart < characterRange.length {
            let absoluteIndex = characterRange.location + currentLineStart
            let lineRange = string.lineRange(for: NSRange(location: absoluteIndex, length: 0))

            // Check if any character in this line has `.lineBackgroundColor`
            if let color = textStorage.attribute(
                .lineBackgroundColor,
                at: lineRange.location,
                effectiveRange: nil
            ) as? NSColor {
                let lineGlyphRange = glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
                guard let container = textContainer(forGlyphAt: lineGlyphRange.location, effectiveRange: nil) else {
                    currentLineStart += max(lineRange.length, 1)
                    continue
                }

                // Compute bounding rect for the line and extend width to the container
                let lineRect = lineFragmentRect(forGlyphAt: lineGlyphRange.location, effectiveRange: nil)
                let adjustedRect = NSRect(
                    x: origin.x + lineRect.origin.x,
                    y: origin.y + lineRect.origin.y,
                    width: container.containerSize.width,
                    height: lineRect.height
                )

                color.setFill()
                adjustedRect.fill()
            }

            currentLineStart += max(lineRange.length, 1)
        }
    }

    override public func invalidateDisplay(forGlyphRange glyphRange: NSRange) {
        if drawCycleDepth > 0 { return }
        super.invalidateDisplay(forGlyphRange: glyphRange)
    }
}

// MARK: - TextKitHostView (unbounded)

/// An NSView that mounts `NSTextView` itself and completes the size calculation on the host side.
public final class TextKitHostView: NSView {
    public let textView: NSTextView
    private var measuredHeight: CGFloat = 0
    private var lastWidth: CGFloat = -1

    public init(textView: NSTextView) {
        self.textView = textView
        super.init(frame: .zero)
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = []
        addSubview(textView)
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// After the text or width changes, recompute measuredHeight and invalidate
    /// `intrinsicContentSize`. Called from `layout()` and `updateNSView`.
    public func remeasure() {
        guard let tc = textView.textContainer, let lm = textView.layoutManager else { return }
        lm.ensureLayout(for: tc)
        let newHeight = ceil(lm.usedRect(for: tc).height)
        let newFrame = NSRect(x: 0, y: 0, width: max(lastWidth, 0), height: newHeight)
        if textView.frame != newFrame {
            textView.frame = newFrame
        }
        if abs(newHeight - measuredHeight) > 0.5 {
            measuredHeight = newHeight
            invalidateIntrinsicContentSize()
        }
    }

    override public func layout() {
        super.layout()
        let width = bounds.width
        guard abs(width - lastWidth) > 0.5 else { return }
        lastWidth = width
        if let tc = textView.textContainer {
            tc.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
        remeasure()
    }

    override public var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: measuredHeight)
    }
}

// MARK: - BoundedTextKitHostView (max-height + scroll)

/// Height-capped host view. Embeds a non-resizable `NSTextView` inside an `NSScrollView` so huge
/// text is laid out only "viewport's worth + α" with internal scrolling.
public final class BoundedTextKitHostView: NSView {
    public let scrollView: NSScrollView
    public let textView: NSTextView
    public var maxHeight: CGFloat = 400 {
        didSet {
            if maxHeight != oldValue {
                invalidateIntrinsicContentSize()
            }
        }
    }

    private var measuredHeight: CGFloat = 0
    private var lastWidth: CGFloat = -1

    private static let cheapMeasureLimit = 4000

    public init(textView: NSTextView, scrollView: NSScrollView) {
        self.textView = textView
        self.scrollView = scrollView
        super.init(frame: .zero)
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = []
        scrollView.documentView = textView
        addSubview(scrollView)
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func remeasure() {
        guard let tc = textView.textContainer, let lm = textView.layoutManager else { return }
        let storageLength = textView.textStorage?.length ?? 0

        let newHeight: CGFloat
        if storageLength > Self.cheapMeasureLimit {
            newHeight = maxHeight
            var newlineCount = 0
            if let utf8 = textView.textStorage?.string.utf8 {
                for byte in utf8 where byte == 0x0A {
                    newlineCount += 1
                }
            }
            let estimatedLineHeight: CGFloat = 22
            let approximateHeight = max(
                maxHeight,
                CGFloat(newlineCount + 1) * estimatedLineHeight + CGFloat(storageLength) * 0.5
            )
            let newFrame = NSRect(x: 0, y: 0, width: max(lastWidth, 0), height: approximateHeight)
            if textView.frame != newFrame {
                textView.frame = newFrame
            }
        } else {
            lm.ensureLayout(for: tc)
            newHeight = ceil(lm.usedRect(for: tc).height)
            let newFrame = NSRect(x: 0, y: 0, width: max(lastWidth, 0), height: newHeight)
            if textView.frame != newFrame {
                textView.frame = newFrame
            }
        }

        if abs(newHeight - measuredHeight) > 0.5 {
            measuredHeight = newHeight
            invalidateIntrinsicContentSize()
        }
    }

    override public func layout() {
        super.layout()
        let width = bounds.width
        scrollView.frame = bounds
        guard abs(width - lastWidth) > 0.5 else { return }
        lastWidth = width
        if let tc = textView.textContainer {
            tc.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
        remeasure()
    }

    override public var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: min(measuredHeight, maxHeight))
    }
}

// MARK: - SwiftUI representables

public struct MonospacedTextView: NSViewRepresentable {
    public let attributedText: NSAttributedString

    public init(attributedText: NSAttributedString) {
        self.attributedText = attributedText
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context _: Context) -> TextKitHostView {
        let layoutManager = LineBackgroundLayoutManager()
        let textStorage = NSTextStorage()
        textStorage.addLayoutManager(layoutManager)

        let textContainer = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.widthTracksTextView = false
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        let textView = NSTextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        return TextKitHostView(textView: textView)
    }

    public func updateNSView(_ host: TextKitHostView, context: Context) {
        guard let storage = host.textView.textStorage else { return }
        if context.coordinator.lastApplied === attributedText {
            return
        }
        storage.beginEditing()
        storage.setAttributedString(attributedText)
        storage.endEditing()
        context.coordinator.lastApplied = attributedText
        host.remeasure()
    }

    public final class Coordinator {
        var lastApplied: NSAttributedString?
    }
}

public struct BoundedMonospacedTextView: View {
    public let attributedText: NSAttributedString
    public let maxHeight: CGFloat

    public init(attributedText: NSAttributedString, maxHeight: CGFloat) {
        self.attributedText = attributedText
        self.maxHeight = maxHeight
    }

    public var body: some View {
        BoundedMonospacedTextViewRepresentable(attributedText: attributedText, maxHeight: maxHeight)
    }
}

private struct BoundedMonospacedTextViewRepresentable: NSViewRepresentable {
    let attributedText: NSAttributedString
    let maxHeight: CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> BoundedTextKitHostView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let layoutManager = LineBackgroundLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        let textStorage = NSTextStorage()
        textStorage.addLayoutManager(layoutManager)

        let textContainer = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.widthTracksTextView = false
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        let textView = NSTextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        return BoundedTextKitHostView(textView: textView, scrollView: scrollView)
    }

    func updateNSView(_ host: BoundedTextKitHostView, context: Context) {
        guard let storage = host.textView.textStorage else { return }
        host.maxHeight = maxHeight
        if context.coordinator.lastApplied === attributedText {
            return
        }
        storage.beginEditing()
        storage.setAttributedString(attributedText)
        storage.endEditing()
        context.coordinator.lastApplied = attributedText
        host.remeasure()
    }

    final class Coordinator {
        var lastApplied: NSAttributedString?
    }
}

/// Log-only view that takes an array of lines and incrementally appends to `NSTextStorage`.
public struct IncrementalLogTextView: NSViewRepresentable {
    public let lines: [String]

    public init(lines: [String]) {
        self.lines = lines
    }

    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let attributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.labelColor
    ]

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> TextKitHostView {
        let layoutManager = LineBackgroundLayoutManager()
        let textStorage = NSTextStorage()
        textStorage.addLayoutManager(layoutManager)

        let textContainer = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.widthTracksTextView = false
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        let textView = NSTextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        let host = TextKitHostView(textView: textView)
        applyFullReset(host: host, coord: context.coordinator)
        return host
    }

    public func updateNSView(_ host: TextKitHostView, context: Context) {
        let coord = context.coordinator
        if lines.count == coord.lastCount, lines.first == coord.lastFirst {
            return
        }
        if let firstLine = lines.first,
           let lastFirst = coord.lastFirst,
           firstLine == lastFirst,
           lines.count > coord.lastCount {
            let newLines = Array(lines[coord.lastCount...])
            appendLines(newLines, host: host, coord: coord)
            return
        }
        applyFullReset(host: host, coord: coord)
    }

    private func applyFullReset(host: TextKitHostView, coord: Coordinator) {
        guard let storage = host.textView.textStorage else { return }
        let attr = NSAttributedString(
            string: lines.joined(separator: "\n"),
            attributes: Self.attributes
        )
        storage.beginEditing()
        storage.setAttributedString(attr)
        storage.endEditing()
        coord.lastCount = lines.count
        coord.lastFirst = lines.first
        host.remeasure()
    }

    private func appendLines(_ newLines: [String], host: TextKitHostView, coord: Coordinator) {
        guard let storage = host.textView.textStorage, !newLines.isEmpty else { return }
        let prefix = storage.length == 0 ? "" : "\n"
        let attr = NSAttributedString(
            string: prefix + newLines.joined(separator: "\n"),
            attributes: Self.attributes
        )
        storage.beginEditing()
        storage.append(attr)
        storage.endEditing()
        coord.lastCount += newLines.count
        host.remeasure()
    }

    public final class Coordinator {
        var lastCount: Int = 0
        var lastFirst: String?
    }
}
