import AppKit
import SwiftUI

public enum SettingsTab: String, Sendable, CaseIterable {
    case server
    case chat
    case model
}

@MainActor
public final class SettingsWindowState: ObservableObject {
    public static let shared = SettingsWindowState()

    @Published public var selectedTab: SettingsTab = .server

    /// Whether the settings window is currently visible. Updated by
    /// `SettingsWindow.showWindow` / `windowWillClose`. Used by e.g.
    /// `ChatFontScaleService` to decide "detach the monitor while the window is
    /// closed".
    @Published public private(set) var isVisible: Bool = false

    /// Weak reference to the currently open settings window. The NSWindow is
    /// used as an identifier (to decide by object identity rather than relying
    /// on title-string matching). Reset to `nil` after it closes.
    public private(set) weak var window: NSWindow?

    public init() {}

    public func setWindow(_ window: NSWindow?, visible: Bool) {
        self.window = window
        isVisible = visible
    }
}
