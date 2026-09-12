import AppKit
import Combine
import DesignSystem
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
@MainActor
public final class ChatFontScaleService: ObservableObject {
    public static let shared = ChatFontScaleService()

    /// Scale (1.0 = 100% = default). Cmd+= / Cmd+- adjust by `step` and clamp to
    /// `[minScale, maxScale]`. Intended to operate in 0.1 increments.
    @Published public private(set) var scale: Double

    public static let minScale: Double = 0.7
    public static let maxScale: Double = 2.0
    public static let step: Double = 0.1
    public static let defaultScale: Double = 1.0

    private static let storageKey = "chat_font_scale"

    private var keyMonitor: Any?
    private var cancellables = Set<AnyCancellable>()

    public init() {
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
    public var displayPercent: String {
        "\(Int((scale * 100).rounded()))%"
    }

    public var canZoomIn: Bool {
        scale < Self.maxScale - 1e-6
    }

    public var canZoomOut: Bool {
        scale > Self.minScale + 1e-6
    }

    public var isAtDefault: Bool {
        abs(scale - Self.defaultScale) < 1e-6
    }

    public func zoomIn() {
        setScale(scale + Self.step)
    }

    public func zoomOut() {
        setScale(scale - Self.step)
    }

    public func reset() {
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
    public static func snap(_ v: Double) -> Double {
        (v * 10).rounded() / 10
    }
}
