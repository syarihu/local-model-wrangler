import AppKit
import Combine
import Foundation
import SwiftUI

/// チャットタブの表示倍率を保持する共有状態 + Cmd+/-/0 のキー監視。
///
/// 当初は `chatScaled` modifier (`scaleEffect` + `GeometryReader` + frame 反転) で
/// SwiftUI subtree 全体を視覚スケールしていたが、TextKit の self-sizing
/// `NSTextView` (コードブロック / diff 表示) と相性が悪く、draw 中に
/// `_NSFastFillAllLayoutHolesForGlyphRange` → `_resizeTextViewForTextContainer:`
/// → 親 view への `setNeedsLayout:` 経路で AppKit display cycle の整合性チェック
/// (`_postWindowNeedsLayout` / `_postWindowNeedsDisplay`) が abort する事象が
/// 再現した。SwiftUI と TextKit の双方が view geometry の責任を持ってしまうのが
/// 破綻点。
///
/// 現行設計は **semantic zoom** に振っている: `scale` は環境値 `\.chatZoom` に
/// 注入され、SwiftUI 側は `.chatFont(...)` で Font サイズに直接乗算、
/// `NSAttributedString` 系は scale を引数に取って NSFont サイズを乗算した上で
/// キャッシュキーに含める。これで AppKit subtree への幾何 transform が消え、
/// crash 経路と正面衝突しなくなる。
///
/// 値は本体設定 (settings.yaml) ではなく UserDefaults に持たせる。bench /
/// プリセット切替時の YAML 全体保存に巻き込まれるのを避けるため。
///
/// キー監視 (`NSEvent.addLocalMonitorForEvents`) の寿命はこのサービス自身が握る。
/// view lifecycle に頼ると `TabView` の保持挙動で `onDisappear` が呼ばれない経路
/// があるため、`SettingsWindowState` の `selectedTab` (タブ位置) と `isVisible`
/// (設定ウィンドウが開いているか) を `CombineLatest` で購読し、両方の AND が真の
/// ときだけモニタを active にする。`willClose` は `notification.object` が
/// **設定ウィンドウ本体** のときだけ反応する (空タイトルの transient window —
/// status bar menu / SwiftUI Settings scene の隠しウィンドウ等 — が閉じても
/// 巻き添えにならない)。
@MainActor
final class ChatFontScaleService: ObservableObject {
    static let shared = ChatFontScaleService()

    /// 倍率 (1.0 = 100% = 既定)。Cmd+= / Cmd+- で `step` ぶん増減し、
    /// `[minScale, maxScale]` にクランプされる。0.1 単位で運用する想定。
    @Published private(set) var scale: Double

    static let minScale: Double = 0.7
    static let maxScale: Double = 2.0
    static let step: Double = 0.1
    static let defaultScale: Double = 1.0

    private static let storageKey = "chat_font_scale"

    private var keyMonitor: Any?
    private var cancellables = Set<AnyCancellable>()

    init() {
        let stored = UserDefaults.standard.object(forKey: Self.storageKey) as? Double
        if let stored, stored >= Self.minScale, stored <= Self.maxScale {
            scale = Self.snap(stored)
        } else {
            scale = Self.defaultScale
        }

        bindMonitorLifecycle()
    }

    // MARK: - Public API

    /// 表示倍率を「100%」のような文字列で返す。インジケーター表示用。
    var displayPercent: String {
        "\(Int((scale * 100).rounded()))%"
    }

    var canZoomIn: Bool {
        scale < Self.maxScale - 1e-6
    }

    var canZoomOut: Bool {
        scale > Self.minScale + 1e-6
    }

    var isAtDefault: Bool {
        abs(scale - Self.defaultScale) < 1e-6
    }

    func zoomIn() {
        setScale(scale + Self.step)
    }

    func zoomOut() {
        setScale(scale - Self.step)
    }

    func reset() {
        setScale(Self.defaultScale)
    }

    // MARK: - Monitor lifecycle

    private func bindMonitorLifecycle() {
        // 「タブが chat である」 AND 「設定ウィンドウが可視」のときだけ install。
        // タブ切替・ウィンドウ表示・ウィンドウ close いずれの遷移でも組み合わせ
        // が変化するので、CombineLatest で 1 系統にまとめる。
        Publishers.CombineLatest(
            SettingsWindowState.shared.$selectedTab,
            SettingsWindowState.shared.$isVisible
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] tab, visible in
            if tab == .chat, visible {
                self?.installKeyMonitor()
            } else {
                self?.removeKeyMonitor()
            }
        }
        .store(in: &cancellables)

        // ウィンドウが閉じたときは保険として monitor を即外す。`isVisible` も
        // `windowWillClose` で false に倒れて CombineLatest 経路でも remove され
        // るが、Combine の主スケジューラ hop より先にイベントを処理したいので
        // ここで直接拾う。`notification.object` が **設定ウィンドウ本体** の
        // ときだけ反応 (空タイトルの transient window や子シートで誤発火しない)。
        NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let closing = notification.object as AnyObject?,
                      closing === SettingsWindowState.shared.window
                else { return }
                self?.removeKeyMonitor()
            }
            .store(in: &cancellables)
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Cocoa の local monitor は main run loop で配信されるのが前提。
            // 前提が崩れたときに silent な未定義動作にならないよう、`precondition`
            // で明示的に検証する。
            precondition(Thread.isMainThread, "NSEvent local monitor closure must fire on main thread")

            // NSEvent は非 Sendable なので `@MainActor` クロージャに直接キャプ
            // チャできない。事前に Sendable な primitives (OptionSet / String)
            // に分解してから actor 境界を跨ぐ。
            let modifiers = event.modifierFlags
            let typed = event.characters ?? ""
            let raw = event.charactersIgnoringModifiers ?? ""

            let consumed = MainActor.assumeIsolated {
                ChatFontScaleService.shared.handleKeyDown(modifiers: modifiers, typed: typed, raw: raw)
            }
            return consumed ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    /// キー判定 + zoom 適用本体。`installKeyMonitor` の closure から main thread
    /// で呼ばれる前提。戻り値は `true` でイベント消費 (= 後段に流さない)、`false`
    /// で素通し。NSEvent は非 Sendable のため、呼び出し側で必要なフィールドだけを
    /// Sendable な値 (OptionSet / String) に取り出してから渡してもらう。
    private func handleKeyDown(modifiers: NSEvent.ModifierFlags, typed: String, raw: String) -> Bool {
        let mods = modifiers.intersection(.deviceIndependentFlagsMask)
        guard mods.contains(.command),
              !mods.contains(.option),
              !mods.contains(.control)
        else { return false }

        // 設定ウィンドウがキーでないときは横取りしない。シート / パネルが上に
        // 出ているとき、別ウィンドウに focus が移っているとき、別アプリ起源で
        // 紛れ込んできたイベントを誤って消費するのを防ぐ。識別はタイトル文字列
        // ではなく object identity で行う (タイトル変更や多言語化で壊れない)。
        guard let keyWindow = NSApp.keyWindow,
              let target = SettingsWindowState.shared.window,
              keyWindow === target
        else { return false }

        // タブ条件は CombineLatest 側で install/remove も司っているが、レース回避
        // のため double-check する (タブ切替直後にキューイングされた key event が
        // 流れ込むケースのガード)。
        guard SettingsWindowState.shared.selectedTab == .chat else { return false }

        // JIS / US 配列の差を吸収するため、`characters` (シフト適用後) と
        // `charactersIgnoringModifiers` (シフト無視の素のキー) の両方を見る。
        // 例: US 配列で Shift + `=` → characters="+", ignoring="="。JIS 配列で
        // Shift + `;` → characters="+", ignoring=";"。`+` を含むかで一網打尽。
        if typed.contains("+") || typed.contains("=") || raw.contains("+") || raw.contains("=") {
            zoomIn()
            return true
        }
        if typed.contains("-") || raw.contains("-") {
            zoomOut()
            return true
        }
        if typed == "0" || raw == "0" {
            reset()
            return true
        }
        return false
    }

    // MARK: - Internal

    private func setScale(_ raw: Double) {
        let clamped = max(Self.minScale, min(Self.maxScale, raw))
        let snapped = Self.snap(clamped)
        guard abs(snapped - scale) > 1e-6 else { return }
        scale = snapped
        UserDefaults.standard.set(snapped, forKey: Self.storageKey)
    }

    /// 0.1 刻みに丸める。Double の累積誤差で 1.1000000001 のような値が UI に
    /// 出るのを防ぐ。
    private static func snap(_ v: Double) -> Double {
        (v * 10).rounded() / 10
    }
}

// MARK: - ChatZoomMetrics + Environment

/// チャット UI の表示倍率を SwiftUI subtree に流すための metrics。
///
/// `scale = 1.0` で 100%。`@Environment(\.chatZoom)` で受け取って、`.chatFont(...)`
/// の Font 計算や `NSAttributedString` 構築の `NSFont` サイズに乗算する。view
/// transform を一切使わないため AppKit との衝突が起きない。
struct ChatZoomMetrics: Equatable {
    let scale: CGFloat

    static let defaultMetrics = ChatZoomMetrics(scale: 1.0)
}

private struct ChatZoomKey: EnvironmentKey {
    static let defaultValue: ChatZoomMetrics = .defaultMetrics
}

extension EnvironmentValues {
    var chatZoom: ChatZoomMetrics {
        get { self[ChatZoomKey.self] }
        set { self[ChatZoomKey.self] = newValue }
    }
}

// MARK: - chatFont modifier

/// `.font(.X)` の代わりに使う、`chatZoom.scale` を反映した Font を当てる helper。
/// macOS の system font 既定 pt をハードコードして scale 倍するシンプル設計。
enum ChatFontSize {
    case body, callout, subheadline, footnote, caption, caption2
    case headline, title, title2, title3, largeTitle

    /// macOS の system font 既定 pt (NSFont 内部値ベース)。
    var basePoints: CGFloat {
        switch self {
        case .largeTitle: 26
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .headline: 13
        case .body: 13
        case .callout: 12
        case .subheadline: 11
        case .footnote: 10
        case .caption: 10
        case .caption2: 10
        }
    }

    /// `.headline` は SwiftUI 既定で bold。明示的に weight が指定されていない
    /// ときだけ採用する。
    var defaultWeight: Font.Weight {
        self == .headline ? .bold : .regular
    }
}

private struct ChatFontModifier: ViewModifier {
    let size: ChatFontSize
    let design: Font.Design
    let weight: Font.Weight?
    let monospacedDigit: Bool

    @Environment(\.chatZoom) private var zoom

    func body(content: Content) -> some View {
        let pts = size.basePoints * zoom.scale
        var font: Font = .system(size: pts, weight: weight ?? size.defaultWeight, design: design)
        if monospacedDigit {
            font = font.monospacedDigit()
        }
        return content.font(font)
    }
}

extension View {
    /// `.font(.X)` 系の置換ヘルパ。`@Environment(\.chatZoom).scale` を pt に
    /// 乗算した `.system(size:weight:design:)` を当てる。`.font(.body)` →
    /// `.chatFont(.body)`、`.font(.caption.weight(.semibold))` →
    /// `.chatFont(.caption, weight: .semibold)`、`.font(.system(.body, design: .monospaced))`
    /// → `.chatFont(.body, design: .monospaced)` のようにマップする。
    func chatFont(
        _ size: ChatFontSize,
        design: Font.Design = .default,
        weight: Font.Weight? = nil,
        monospacedDigit: Bool = false
    ) -> some View {
        modifier(ChatFontModifier(size: size, design: design, weight: weight, monospacedDigit: monospacedDigit))
    }
}
