import AppKit
import SwiftUI

/// SwiftUI から AppKit/TextKit を呼び出すための共通モノスペース表示ビュー。
///
/// SwiftUI の `Text` を行ごとに `VStack` で積むと、ストリーミング再描画と巨大
/// テキストでメインスレッドが詰まって「応答なし」を引き起こすため、ホットパス
/// (diff 表示・サーバーログなど) は TextKit に逃がす。`NSTextView` 1 つの中で
/// レイアウトが完結するので、行数が増えてもレイアウトコストが線形に膨らまない。
///
/// 行末まで広がる背景色 (Claude Code 風 diff) は `NSLayoutManager` のサブクラス
/// で `drawBackground(forGlyphRange:at:)` をオーバーライドして実現する —
/// `NSAttributedString.Key.backgroundColor` だと文字幅しか塗らない問題を回避。
///
/// ## host-managed sizing
///
/// 当初は `NSTextView` を `isVerticallyResizable = true` + `autoresizingMask = .width`
/// で self-sizing にしていたが、SwiftUI 側で `scaleEffect` 等で frame が高頻度に
/// 揺れる構成と組み合わせると、TextKit の draw 中の layout fill から
/// `_resizeTextViewForTextContainer:` → `setFrameSize:` → autoresizing constraint
/// 更新 → 親 view への `setNeedsLayout:` 経路で AppKit display cycle 整合性
/// チェック (`_postWindowNeedsLayout`) が abort する事象が再現した。
///
/// 対処として、`NSTextView` を **non-resizable** にして専用の host view
/// (`TextKitHostView` / `BoundedTextKitHostView`) がサイズ責務を持つ構成にした。
/// host が `textContainer.containerSize` の更新と `intrinsicContentSize` 計算を
/// 一手に引き受けるため、TextKit が draw 中に view geometry を触る経路が消える。
///
/// 使い方:
/// - 呼び出し側で `NSAttributedString` を組み立て、行背景を出したい範囲に
///   `.lineBackgroundColor` 属性を付ける
/// - host view 経由で SwiftUI に embed する。intrinsic content size がテキスト
///   高さになるので、SwiftUI 側の縦レイアウトで自然に伸びる
extension NSAttributedString.Key {
    /// 行末まで広がる背景色を指定するカスタム属性。値は `NSColor`。
    /// `LineBackgroundLayoutManager` がこの属性を見て描画する。
    static let lineBackgroundColor = NSAttributedString.Key("monospacedLineBackgroundColor")
}

// MARK: - LineBackgroundLayoutManager

/// `.lineBackgroundColor` 属性が付いた範囲を、行末まで広がる帯としてペイント
/// する `NSLayoutManager`。標準の `.backgroundColor` は文字グリフの幅しか塗
/// らないので、Claude Code 風の diff 表示には自前 draw が必要。
///
/// host-managed sizing にしたので `_resizeTextViewForTextContainer:` 経路の
/// crash は本来発火しないはずだが、念のため belt-and-suspenders として draw 中
/// `invalidateDisplay...` を no-op に倒す保護を残している。layout fill が draw
/// 内で起きた場合の二次的 setNeedsDisplay を抑止する。
final class LineBackgroundLayoutManager: NSLayoutManager {
    /// 自身の draw 系メソッドが呼び出し中かを示すカウンタ。再入対策で Int。
    /// `invalidateDisplay...` の override がここを見て、draw 中なら何もしない。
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
                // usedRect は実テキストの bounds。背景は container の幅一杯に広げる
                // ことで「行末まで色」を表現する。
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

/// 自前で `NSTextView` をマウントし、サイズ計算を host 側で完結させる NSView。
///
/// `NSTextView` は `isVerticallyResizable = false` / `isHorizontallyResizable = false`
/// にして self-sizing を完全に止める。host が `layout()` で
/// `textContainer.containerSize` を bounds 幅に設定し、`ensureLayout` →
/// `usedRect` で測った高さを `intrinsicContentSize` で SwiftUI に返す。
///
/// テキスト変更時は `remeasure()` を明示的に呼ぶ運用 (representable の
/// `updateNSView` から)。これにより view geometry 変更が「draw の外」に必ず
/// 起きるので、AppKit display cycle と衝突しない。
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

    /// テキスト or 幅が変わった後に、measuredHeight を再計算して
    /// `intrinsicContentSize` を invalidate する。`layout()` と `updateNSView`
    /// から呼ばれる。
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

/// 高さ上限つき host view。`NSScrollView` の中に non-resizable `NSTextView` を
/// 埋めて、内部スクロールで巨大テキストを「viewport ぶん + α」だけ layout する
/// ようにする。
///
/// なぜ要るか:
/// - unbounded `TextKitHostView` だと intrinsic 高さが全文分になり、SwiftUI の
///   親レイアウトが要素ごとに長大になりすぎる
/// - こちらは `intrinsicContentSize` を `min(measuredHeight, maxHeight)` で頭
///   打ちにし、超過分は内側スクロールで読む構造にする
///
/// `NSTextView` 自身は self-sizing しないので、TextKit の draw 中 layout fill
/// 経由でクラッシュする経路は発火しない。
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

    /// 長文閾値。これを超えるテキストは intrinsic 計算で全文 layout を走らせず、
    /// `maxHeight` を即返す。LazyVStack 同時 realize でメインスレッド秒単位
    /// ブロックを防ぐためのガード。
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
            // 長文: 実 layout を走らせず `maxHeight` を即返す。`intrinsicContentSize`
            // は `min(measuredHeight, maxHeight)` でクリップされるので intrinsic 側は
            // 上限ぴったりに収まる。
            //
            // documentView (`textView.frame.height`) は scroll range として機能する
            // ので、過小に見積もると末尾まで scroll で到達できなくなる。「文字数 =
            // pt」では改行多めの極端なケース (例: 短い行が大量にある diff) で実 layout
            // 高さを大きく下回る。安全側に倒すため、改行数 × generous lineHeight (22pt)
            // をベースに、word-wrap 分の余裕として storage length の半分を加算する。
            // `allowsNonContiguousLayout` で実 layout は viewport 周辺だけ走るので、
            // 多めに見積もっても layout コストは増えない。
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
        // host が containerSize を直接管理するので widthTracksTextView は false。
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
        // 親 View が他の理由で再評価されただけでも updateNSView は呼ばれる。
        // 呼び出し側 (`MarkdownText` / `DiffBlockView` / `ToolCallView`) は NSCache で
        // キャッシュした同一インスタンスを返すので、Coordinator に直近適用した
        // インスタンスを保持して identity 比較 (===) で早期 return できる。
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
    /// 高さの上限。これを超える長文は内側スクロールで読む。短文ではこの値より
    /// テキスト高さの方が小さいので、その時はテキスト高さに自動で収まる。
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
        // viewport ぶんだけ同期 layout し、残りは遅延 fill。これがバウンド版の本丸。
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

/// 行配列を受け取って `NSTextStorage` に増分 append するログ専用ビュー。
///
/// 既存の `MonospacedTextView` は毎回 `setAttributedString` で全文置換するので、
/// 数百行のログに 1 行追加されるたびに O(total log size) の再構築が走る。
/// このビューは `Coordinator` に「直近に同期した先頭行と件数」を保持しておき、
/// 受け取った lines の先頭が同じで件数だけが増えた場合は末尾差分だけを append
/// する。先頭が変わった (= rotate / truncate / clear) ときだけフル更新する。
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
        // 同一スナップショットなら早期 return。先頭行 + 件数で代表させる。
        if lines.count == coord.lastCount, lines.first == coord.lastFirst {
            return
        }
        // append-only: 先頭行が同じで件数だけ増えた場合は末尾差分だけ append。
        if let firstLine = lines.first,
           let lastFirst = coord.lastFirst,
           firstLine == lastFirst,
           lines.count > coord.lastCount {
            let newLines = Array(lines[coord.lastCount...])
            appendLines(newLines, host: host, coord: coord)
            return
        }
        // それ以外は rotation / truncation / clear としてフル再構築。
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
