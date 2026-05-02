import AppKit
import SwiftUI

/// 子 SwiftUI ビューを `NSHostingView` で wrap して、親の SwiftUI scope から
/// 切り離すラッパー。
///
/// 通常の SwiftUI では、親の `@Published` が更新されると `body` が祖先まで
/// 再評価される。チャットでストリーミング中に最後の 1 メッセージだけが伸び
/// てるとき、親 (`ChatView`) の body が走ると ForEach 内の全メッセージ bubble
/// の構築が走ってしまい、メッセージ数 N に対して O(N) のコストが毎フレーム
/// 発生する。
///
/// `NSHostingView` は SwiftUI ↔ AppKit の境界。内側の SwiftUI scope は親の
/// 再評価とは独立して動作するので、`messageBubble(...)` が IsolatedHosting
/// 越しに渡されてれば、外側の親が再評価されても rootView の差分検知で
/// 「同じだから再描画スキップ」してくれる。
///
/// 100 メッセージ + ストリーミングで遅くなる主因がこの「親の再評価カスケード」
/// なら、これだけで体感は劇的に改善する。完全な仮想化 (NSCollectionView) は
/// それでも足りないとき (1000+ メッセージ) の次手にとっておく。
struct IsolatedHosting<Content: View>: NSViewRepresentable {
    let content: Content

    func makeNSView(context _: Context) -> NSHostingView<Content> {
        let host = NSHostingView(rootView: content)
        host.translatesAutoresizingMaskIntoConstraints = false
        return host
    }

    func updateNSView(_ nsView: NSHostingView<Content>, context _: Context) {
        // SwiftUI 側で content の値型が変わったら rootView を差し替え。同じ値なら
        // SwiftUI 内部の差分検知が「変化なし」と判断して body を再評価しない。
        nsView.rootView = content
    }
}
