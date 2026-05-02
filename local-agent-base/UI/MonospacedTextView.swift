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
