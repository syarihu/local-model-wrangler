import AppKit
import Combine
import Foundation
import SwiftUI

/// Shared state holding the chat tab's display scale + Cmd +/-/0 key monitoring.
///
/// Originally the `chatScaled` modifier (`scaleEffect` + `GeometryReader` + frame
/// inversion) visually scaled the whole SwiftUI subtree, but it interacted badly
/// with TextKit's self-sizing `NSTextView` (code blocks / diff views): during draw,
/// the `_NSFastFillAllLayoutHolesForGlyphRange` → `_resizeTextViewForTextContainer:`
/// → parent-view `setNeedsLayout:` path made AppKit's display-cycle integrity check
/// (`_postWindowNeedsLayout` / `_postWindowNeedsDisplay`) abort. The breaking point
/// is that both SwiftUI and TextKit take responsibility for view geometry.
///
/// The current design uses **semantic zoom**: `scale` is injected into the
/// `\.chatZoom` environment value, the SwiftUI side multiplies font sizes directly
/// via `.chatFont(...)`, and `NSAttributedString` paths take scale as an argument,
/// multiply the NSFont size, and include it in the cache key. This removes any
/// geometric transform on the AppKit subtree, so it no longer collides head-on with
/// the crash path.
///
/// The value is kept in UserDefaults rather than the main settings (settings.yaml)
/// to avoid being caught up in the full-YAML save on bench / preset switches.
///
/// This service owns the lifetime of the key monitor
/// (`NSEvent.addLocalMonitorForEvents`). Relying on the view lifecycle is unsafe
/// because `TabView`'s retention behavior has paths where `onDisappear` is never
/// called, so we subscribe to `SettingsWindowState`'s `selectedTab` (tab position)
/// and `isVisible` (whether the settings window is open) via `CombineLatest` and
/// only activate the monitor when both are true. `willClose` only reacts when
/// `notification.object` is the **settings window itself** (so closing an
/// empty-title transient window — status bar menu / SwiftUI Settings scene hidden
/// windows etc. — doesn't take it down with it).
@MainActor
final class ChatFontScaleService: ObservableObject {
    static let shared = ChatFontScaleService()

    /// Scale (1.0 = 100% = default). Cmd+= / Cmd+- adjust by `step` and clamp to
    /// `[minScale, maxScale]`. Intended to operate in 0.1 increments.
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

    /// Returns the display scale as a string like "100%" for the indicator.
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
        // Install only when "tab is chat" AND "settings window is visible". The
        // combination changes on tab switch, window show, and window close
        // transitions alike, so collapse them into one stream with CombineLatest.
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

        // As a safety net, remove the monitor immediately when the window closes.
        // `isVisible` also flips to false on `windowWillClose` and removes it via
        // the CombineLatest path, but we want to handle the event before Combine's
        // main-scheduler hop, so catch it directly here. Only react when
        // `notification.object` is the **settings window itself** (no false trigger
        // for empty-title transient windows or child sheets).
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
            // Cocoa's local monitor is assumed to be delivered on the main run
            // loop. Verify it explicitly with `precondition` so a broken
            // assumption doesn't become silent undefined behavior.
            precondition(Thread.isMainThread, "NSEvent local monitor closure must fire on main thread")

            // NSEvent is non-Sendable, so it can't be captured directly into a
            // `@MainActor` closure. Decompose it into Sendable primitives
            // (OptionSet / String) before crossing the actor boundary.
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

    /// Key matching + zoom application core. Assumed to be called on the main
    /// thread from the `installKeyMonitor` closure. Returns `true` to consume the
    /// event (= don't pass it downstream), `false` to pass through. Since NSEvent
    /// is non-Sendable, the caller extracts only the needed fields into Sendable
    /// values (OptionSet / String) before passing them in.
    private func handleKeyDown(modifiers: NSEvent.ModifierFlags, typed: String, raw: String) -> Bool {
        let mods = modifiers.intersection(.deviceIndependentFlagsMask)
        guard mods.contains(.command),
              !mods.contains(.option),
              !mods.contains(.control)
        else { return false }

        // Don't intercept when the settings window isn't key. Prevents wrongly
        // consuming events when a sheet/panel is on top, when focus has moved to
        // another window, or when an event leaked in from another app. Identify by
        // object identity rather than the title string (robust to title changes
        // and localization).
        guard let keyWindow = NSApp.keyWindow,
              let target = SettingsWindowState.shared.window,
              keyWindow === target
        else { return false }

        // The CombineLatest side already governs install/remove on the tab
        // condition, but double-check to avoid a race (guards against a key event
        // queued just after a tab switch flowing in).
        guard SettingsWindowState.shared.selectedTab == .chat else { return false }

        // To absorb the difference between JIS / US layouts, look at both
        // `characters` (after shift) and `charactersIgnoringModifiers` (raw key
        // ignoring shift). E.g. US layout Shift + `=` → characters="+",
        // ignoring="="; JIS layout Shift + `;` → characters="+", ignoring=";".
        // Checking for `+` catches them all.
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

    /// Round to 0.1 increments. Prevents values like 1.1000000001 (from Double
    /// accumulation error) from showing up in the UI.
    private static func snap(_ v: Double) -> Double {
        (v * 10).rounded() / 10
    }
}

// MARK: - ChatZoomMetrics + Environment

/// Metrics for flowing the chat UI's display scale through the SwiftUI subtree.
///
/// `scale = 1.0` is 100%. Received via `@Environment(\.chatZoom)` and multiplied
/// into the font computation in `.chatFont(...)` and the `NSFont` size when
/// building `NSAttributedString`. It uses no view transform, so it doesn't collide
/// with AppKit.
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

/// Helper used in place of `.font(.X)` that applies a Font reflecting
/// `chatZoom.scale`. A simple design that hardcodes macOS's default system font pt
/// and multiplies by scale.
enum ChatFontSize {
    case body, callout, subheadline, footnote, caption, caption2
    case headline, title, title2, title3, largeTitle

    /// macOS system font default pt (based on NSFont internal values).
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

    /// `.headline` is bold by default in SwiftUI. Apply this only when no weight
    /// is explicitly specified.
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
    /// Replacement helper for `.font(.X)` family. Applies a
    /// `.system(size:weight:design:)` with `@Environment(\.chatZoom).scale`
    /// multiplied into pt. Maps like `.font(.body)` → `.chatFont(.body)`,
    /// `.font(.caption.weight(.semibold))` → `.chatFont(.caption, weight: .semibold)`,
    /// `.font(.system(.body, design: .monospaced))` →
    /// `.chatFont(.body, design: .monospaced)`.
    func chatFont(
        _ size: ChatFontSize,
        design: Font.Design = .default,
        weight: Font.Weight? = nil,
        monospacedDigit: Bool = false
    ) -> some View {
        modifier(ChatFontModifier(size: size, design: design, weight: weight, monospacedDigit: monospacedDigit))
    }
}
