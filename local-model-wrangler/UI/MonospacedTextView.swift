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
///
/// ## host-managed sizing
///
/// Initially `NSTextView` was made self-sizing with `isVerticallyResizable = true` +
/// `autoresizingMask = .width`, but combined with a setup where the SwiftUI-side frame fluctuates
/// at high frequency (e.g. `scaleEffect`), a case reproduced where AppKit's display cycle
/// consistency check (`_postWindowNeedsLayout`) aborted via the path layout fill during TextKit's
/// draw → `_resizeTextViewForTextContainer:` → `setFrameSize:` → autoresizing constraint update →
/// `setNeedsLayout:` to the parent view.
///
/// As a fix, `NSTextView` was made **non-resizable** and a dedicated host view
/// (`TextKitHostView` / `BoundedTextKitHostView`) takes on the sizing responsibility. Since the
/// host single-handedly takes over updating `textContainer.containerSize` and computing
/// `intrinsicContentSize`, the path where TextKit touches view geometry during draw disappears.
///
/// Usage:
/// - The caller builds the `NSAttributedString` and adds the `.lineBackgroundColor` attribute to
///   ranges where a line background should appear
/// - Embed it into SwiftUI via the host view. Since the intrinsic content size becomes the text
///   height, it grows naturally in the SwiftUI-side vertical layout
extension NSAttributedString.Key {
    /// Custom attribute specifying a background color that extends to the end of the line. The
    /// value is `NSColor`. `LineBackgroundLayoutManager` reads this attribute and draws it.
    static let lineBackgroundColor = NSAttributedString.Key("monospacedLineBackgroundColor")
}

// MARK: - LineBackgroundLayoutManager

/// An `NSLayoutManager` that paints ranges with the `.lineBackgroundColor` attribute as a band
/// extending to the end of the line. The standard `.backgroundColor` only paints the width of the
/// character glyphs, so a Claude Code-style diff display needs custom drawing.
///
/// Since we switched to host-managed sizing, the crash via the `_resizeTextViewForTextContainer:`
/// path should not fire in principle, but as a belt-and-suspenders measure we keep protection that
/// turns `invalidateDisplay...` into a no-op during draw. This suppresses the secondary
/// setNeedsDisplay if layout fill happens inside draw.
final class LineBackgroundLayoutManager: NSLayoutManager {
    /// Counter indicating whether one of its own draw-family methods is in progress. Int to guard
    /// against re-entry. The `invalidateDisplay...` override reads this and does nothing while in
    /// draw.
    private var drawCycleDepth: Int = 0

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        drawCycleDepth += 1
        defer { drawCycleDepth -= 1 }

        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)

        guard let storage = textStorage else { return }
        guard let context = NSGraphicsContext.current else { return }

        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)

        context.saveGraphicsState()
        defer { context.restoreGraphicsState() }

        storage.enumerateAttribute(.lineBackgroundColor, in: charRange) { value, range, _ in
            guard let color = value as? NSColor else { return }
            let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            color.setFill()
            enumerateLineFragments(forGlyphRange: glyphs) { _, usedRect, container, _, _ in
                // usedRect is the actual text bounds. Express "color to the end of the line" by
                // expanding the background to the full width of the container.
                let drawRect = NSRect(
                    x: origin.x,
                    y: origin.y + usedRect.origin.y,
                    width: container.size.width,
                    height: usedRect.height
                )
                drawRect.fill()
            }
        }
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        drawCycleDepth += 1
        defer { drawCycleDepth -= 1 }
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
    }

    override func invalidateDisplay(forCharacterRange charRange: NSRange) {
        if drawCycleDepth > 0 { return }
        super.invalidateDisplay(forCharacterRange: charRange)
    }

    override func invalidateDisplay(forGlyphRange glyphRange: NSRange) {
        if drawCycleDepth > 0 { return }
        super.invalidateDisplay(forGlyphRange: glyphRange)
    }
}

// MARK: - TextKitHostView (unbounded)

/// An NSView that mounts `NSTextView` itself and completes the size calculation on the host side.
///
/// `NSTextView` is set to `isVerticallyResizable = false` / `isHorizontallyResizable = false` to
/// fully stop self-sizing. In `layout()`, the host sets `textContainer.containerSize` to the
/// bounds width, then returns the height measured by `ensureLayout` → `usedRect` to SwiftUI via
/// `intrinsicContentSize`.
///
/// On text change, the policy is to call `remeasure()` explicitly (from the representable's
/// `updateNSView`). This ensures view geometry changes always happen "outside of draw", so they do
/// not collide with the AppKit display cycle.
final class TextKitHostView: NSView {
    let textView: NSTextView
    private var measuredHeight: CGFloat = 0
    private var lastWidth: CGFloat = -1

    init(textView: NSTextView) {
        self.textView = textView
        super.init(frame: .zero)
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = []
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// After the text or width changes, recompute measuredHeight and invalidate
    /// `intrinsicContentSize`. Called from `layout()` and `updateNSView`.
    func remeasure() {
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

    override func layout() {
        super.layout()
        let width = bounds.width
        guard abs(width - lastWidth) > 0.5 else { return }
        lastWidth = width
        if let tc = textView.textContainer {
            tc.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
        remeasure()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: measuredHeight)
    }
}

// MARK: - BoundedTextKitHostView (max-height + scroll)

/// Height-capped host view. Embeds a non-resizable `NSTextView` inside an `NSScrollView` so huge
/// text is laid out only "viewport's worth + α" with internal scrolling.
///
/// Why it is needed:
/// - With the unbounded `TextKitHostView`, the intrinsic height becomes the full text, making the
///   SwiftUI parent layout far too long per element
/// - This one caps `intrinsicContentSize` at `min(measuredHeight, maxHeight)` and reads the
///   overflow via internal scroll
///
/// `NSTextView` itself does not self-size, so the path that crashes via layout fill during
/// TextKit's draw does not fire.
final class BoundedTextKitHostView: NSView {
    let scrollView: NSScrollView
    let textView: NSTextView
    var maxHeight: CGFloat = 400 {
        didSet {
            if maxHeight != oldValue {
                invalidateIntrinsicContentSize()
            }
        }
    }

    private var measuredHeight: CGFloat = 0
    private var lastWidth: CGFloat = -1

    /// Long-text threshold. Text exceeding this does not run a full-text layout in the intrinsic
    /// calculation and immediately returns `maxHeight`. A guard to prevent multi-second main-thread
    /// blocking from simultaneous LazyVStack realize.
    private static let cheapMeasureLimit = 4000

    init(textView: NSTextView, scrollView: NSScrollView) {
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
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func remeasure() {
        guard let tc = textView.textContainer, let lm = textView.layoutManager else { return }
        let storageLength = textView.textStorage?.length ?? 0

        let newHeight: CGFloat
        if storageLength > Self.cheapMeasureLimit {
            // Long text: do not run a real layout; immediately return `maxHeight`.
            // `intrinsicContentSize` is clipped at `min(measuredHeight, maxHeight)`, so the
            // intrinsic side fits exactly at the cap.
            //
            // documentView (`textView.frame.height`) functions as the scroll range, so
            // underestimating it makes scrolling to the end unreachable. "char count = pt" falls
            // well below the real layout height in extreme cases with many newlines (e.g. a diff
            // with lots of short lines). To err on the safe side, base it on newline count ×
            // generous lineHeight (22pt) and add half the storage length as slack for word-wrap.
            // With `allowsNonContiguousLayout`, the real layout runs only around the viewport, so
            // overestimating does not increase the layout cost.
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

    override func layout() {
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

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: min(measuredHeight, maxHeight))
    }
}

// MARK: - SwiftUI representables

struct MonospacedTextView: NSViewRepresentable {
    let attributedText: NSAttributedString

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> TextKitHostView {
        let layoutManager = LineBackgroundLayoutManager()
        let textStorage = NSTextStorage()
        textStorage.addLayoutManager(layoutManager)

        let textContainer = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        // The host manages containerSize directly, so widthTracksTextView is false.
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

    func updateNSView(_ host: TextKitHostView, context: Context) {
        guard let storage = host.textView.textStorage else { return }
        // updateNSView is called even when the parent View is merely re-evaluated for other
        // reasons. The caller (`MarkdownText` / `DiffBlockView` / `ToolCallView`) returns the same
        // instance cached in NSCache, so by holding the last-applied instance in the Coordinator we
        // can early-return on identity comparison (===).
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

struct BoundedMonospacedTextView: NSViewRepresentable {
    let attributedText: NSAttributedString
    /// The height cap. Long text exceeding it is read via internal scroll. For short text the text
    /// height is smaller than this value, in which case it fits automatically at the text height.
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
        // Synchronously lay out just the viewport's worth and lazily fill the rest. This is the
        // heart of the bounded version.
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
///
/// The existing `MonospacedTextView` replaces the full text via `setAttributedString` every time,
/// so an O(total log size) rebuild runs each time a line is added to a several-hundred-line log.
/// This view holds "the most recently synced first line and count" in the `Coordinator`, and when
/// the received lines have the same first line and only the count increased, it appends just the
/// tail diff. It does a full update only when the first line changed (= rotate / truncate / clear).
struct IncrementalLogTextView: NSViewRepresentable {
    let lines: [String]

    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let attributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.labelColor
    ]

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> TextKitHostView {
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

    func updateNSView(_ host: TextKitHostView, context: Context) {
        let coord = context.coordinator
        // Early-return on the same snapshot. Represented by the first line + count.
        if lines.count == coord.lastCount, lines.first == coord.lastFirst {
            return
        }
        // append-only: if the first line is the same and only the count increased, append just the
        // tail diff.
        if let firstLine = lines.first,
           let lastFirst = coord.lastFirst,
           firstLine == lastFirst,
           lines.count > coord.lastCount {
            let newLines = Array(lines[coord.lastCount...])
            appendLines(newLines, host: host, coord: coord)
            return
        }
        // Otherwise do a full rebuild as rotation / truncation / clear.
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

    final class Coordinator {
        var lastCount: Int = 0
        var lastFirst: String?
    }
}
