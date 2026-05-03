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
/// 使い方:
/// - 呼び出し側で `NSAttributedString` を組み立て、行背景を出したい範囲に
///   `.lineBackgroundColor` 属性を付ける
/// - Diff 用途は外側 SwiftUI ScrollView に任せたいので `NSTextView` を裸で wrap
///   (内部 `NSScrollView` は持たない)。intrinsic content size がテキスト高さ
///   になるので、SwiftUI 側の縦レイアウトで自然に伸びる
extension NSAttributedString.Key {
    /// 行末まで広がる背景色を指定するカスタム属性。値は `NSColor`。
    /// `LineBackgroundLayoutManager` がこの属性を見て描画する。
    static let lineBackgroundColor = NSAttributedString.Key("monospacedLineBackgroundColor")
}

struct MonospacedTextView: NSViewRepresentable {
    let attributedText: NSAttributedString

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> WidthTrackingTextView {
        let layoutManager = LineBackgroundLayoutManager()
        let textStorage = NSTextStorage()
        textStorage.addLayoutManager(layoutManager)

        let textContainer = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        let textView = WidthTrackingTextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        // word-wrap を有効にするため、コンテナはビュー幅に追従させ、ビュー側は
        // 横方向に伸びないようにする。長い 1 行は折り返して描画される。
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        return textView
    }

    func updateNSView(_ textView: WidthTrackingTextView, context: Context) {
        guard let storage = textView.textStorage else { return }
        // 親 View が他の理由で再評価されただけでも updateNSView は呼ばれる。
        // 旧実装は毎回 `storage.isEqual(to: attributedText)` で全文比較していた
        // ため、ログ / diff のような巨大文字列で O(n) の同一性チェックが繰り返さ
        // れていた。呼び出し側 (`MarkdownText` / `DiffBlockView` /
        // `ToolCallView`) は NSCache でキャッシュした同一インスタンスを返すので、
        // ここでは Coordinator に直近適用したインスタンスを保持して identity 比較
        // (===) で早期 return できる。
        if context.coordinator.lastApplied === attributedText {
            return
        }
        storage.beginEditing()
        storage.setAttributedString(attributedText)
        storage.endEditing()
        context.coordinator.lastApplied = attributedText
        textView.invalidateIntrinsicContentSize()
    }

    final class Coordinator {
        var lastApplied: NSAttributedString?
    }
}

/// `NSTextView` を SwiftUI に embed すると、デフォルトでは layout 完了後に
/// intrinsicContentSize が SwiftUI 側に伝わらないことがある。幅が変わった時
/// だけ invalidate して、テキスト高さがそのままビュー高さに反映されるよう
/// にする。SwiftUI ScrollView 内で正しい伸縮を実現するための定石。
///
/// ⚠️ 毎 `layout()` 無条件 `invalidateIntrinsicContentSize` するとフィードバック
/// ループになる: invalidate → SwiftUI が intrinsicContentSize 再要求 →
/// `ensureLayout(for:)` 走る → layout 終わると再び `layout()` 呼ばれる… が並列
/// に多数の NSTextView で起きるとメインスレッド飽和して「応答なし」になる
/// (例: ログパネル開閉でウィンドウレイアウトが変わり、ChatView 内の全 TextKit
/// ビューが同時に layout() を走らせる時)。
/// テキスト変更時は `updateNSView` 側で明示的に invalidate するので、ここでは
/// 幅変化のみを検知する。
final class WidthTrackingTextView: NSTextView {
    private var lastObservedWidth: CGFloat = -1

    override var intrinsicContentSize: NSSize {
        guard let layoutManager, let textContainer else {
            return super.intrinsicContentSize
        }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(used.height))
    }

    override func layout() {
        super.layout()
        let currentWidth = bounds.width
        if abs(currentWidth - lastObservedWidth) > 0.5 {
            lastObservedWidth = currentWidth
            invalidateIntrinsicContentSize()
        }
    }
}

/// 高さ上限つきモノスペース表示ビュー。`NSScrollView` の中に `NSTextView` を
/// 埋めて、内部スクロールで巨大テキストを「viewport ぶん + α」だけ layout する
/// ようにする。
///
/// なぜ要るか:
/// - `MonospacedTextView` は intrinsicContentSize がテキスト全文の高さなので、
///   SwiftUI が高さを問い合わせるたびに `layoutManager.ensureLayout(for:)` で
///   全テキストを同期 layout する。`ToolCallView` の結果展開やコードブロックで
///   1 メッセージ内に巨大セルが複数入ると、最下部ジャンプ時の LazyVStack 一斉
///   realize で TextKit の全文 layout が直列で走ってメインスレッドが詰まる。
/// - こちらは「高さは maxHeight に上限」「スクロールは内側 NSScrollView」という
///   構造にして、巨大テキストでも layout コストを viewport 周辺だけに留める。
///   `allowsNonContiguousLayout = true` で TextKit が見えてる範囲だけ layout し、
///   ユーザーがスクロールしたら追加部分を遅延 layout する。
struct BoundedMonospacedTextView: NSViewRepresentable {
    let attributedText: NSAttributedString
    /// 高さの上限。これを超える長文は内側スクロールで読む。短文ではこの値より
    /// テキスト高さの方が小さいので、その時はテキスト高さに自動で収まる。
    let maxHeight: CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> BoundedTextScrollView {
        let scrollView = BoundedTextScrollView()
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
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        let textView = NSTextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: BoundedTextScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView,
              let storage = textView.textStorage else { return }
        scrollView.maxHeight = maxHeight
        if context.coordinator.lastApplied === attributedText {
            return
        }
        storage.beginEditing()
        storage.setAttributedString(attributedText)
        storage.endEditing()
        context.coordinator.lastApplied = attributedText
        scrollView.invalidateIntrinsicContentSize()
    }

    final class Coordinator {
        var lastApplied: NSAttributedString?
    }
}

/// `BoundedMonospacedTextView` 用の NSScrollView 拡張。
/// - 短文: テキスト高さに合わせる (上限 `maxHeight`)。
/// - 長文 (storage が `cheapMeasureLimit` を超える): layout を走らせず即座に
///   `maxHeight` を返す。これで「巨大セル一斉 realize で全文 layout が直列に
///   走る」最悪ケースを回避する。
final class BoundedTextScrollView: NSScrollView {
    var maxHeight: CGFloat = 400 {
        didSet {
            if maxHeight != oldValue {
                invalidateIntrinsicContentSize()
            }
        }
    }

    /// この長さを超えるテキストは intrinsic 計算で layout を走らせず、上限値を
    /// そのまま返す。1 セル数 ms 程度の固有計算だが、LazyVStack 同時 realize で
    /// 直列に積み上がるとメインスレッド秒単位ブロックの主因になるため。
    private static let cheapMeasureLimit = 4000

    override var intrinsicContentSize: NSSize {
        guard let textView = documentView as? NSTextView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer
        else {
            return NSSize(width: NSView.noIntrinsicMetric, height: maxHeight)
        }
        let storageLength = textView.textStorage?.length ?? 0
        if storageLength > Self.cheapMeasureLimit {
            return NSSize(width: NSView.noIntrinsicMetric, height: maxHeight)
        }
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let height = min(ceil(used.height), maxHeight)
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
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

    func makeNSView(context: Context) -> WidthTrackingTextView {
        let layoutManager = LineBackgroundLayoutManager()
        let textStorage = NSTextStorage()
        textStorage.addLayoutManager(layoutManager)

        let textContainer = NSTextContainer(
            size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        let textView = WidthTrackingTextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)

        applyFullReset(textView: textView, coord: context.coordinator)
        return textView
    }

    func updateNSView(_ textView: WidthTrackingTextView, context: Context) {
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
            appendLines(newLines, textView: textView, coord: coord)
            return
        }
        // それ以外は rotation / truncation / clear としてフル再構築。
        applyFullReset(textView: textView, coord: coord)
    }

    private func applyFullReset(textView: NSTextView, coord: Coordinator) {
        guard let storage = textView.textStorage else { return }
        let attr = NSAttributedString(
            string: lines.joined(separator: "\n"),
            attributes: Self.attributes
        )
        storage.beginEditing()
        storage.setAttributedString(attr)
        storage.endEditing()
        coord.lastCount = lines.count
        coord.lastFirst = lines.first
        textView.invalidateIntrinsicContentSize()
    }

    private func appendLines(_ newLines: [String], textView: NSTextView, coord: Coordinator) {
        guard let storage = textView.textStorage, !newLines.isEmpty else { return }
        let prefix = storage.length == 0 ? "" : "\n"
        let attr = NSAttributedString(
            string: prefix + newLines.joined(separator: "\n"),
            attributes: Self.attributes
        )
        storage.beginEditing()
        storage.append(attr)
        storage.endEditing()
        coord.lastCount += newLines.count
        textView.invalidateIntrinsicContentSize()
    }

    final class Coordinator {
        var lastCount: Int = 0
        var lastFirst: String?
    }
}

/// `.lineBackgroundColor` 属性が付いた範囲を、行末まで広がる帯としてペイント
/// する `NSLayoutManager`。標準の `.backgroundColor` は文字グリフの幅しか塗
/// らないので、Claude Code 風の diff 表示には自前 draw が必要。
final class LineBackgroundLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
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
}
