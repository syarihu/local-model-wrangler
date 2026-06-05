import AppKit
import SwiftUI

enum SettingsTab: String {
    case server
    case chat
    case model
}

@MainActor
class SettingsWindowState: ObservableObject {
    static let shared = SettingsWindowState()
    @Published var selectedTab: SettingsTab = .server

    /// Whether the settings window is currently visible. Updated by
    /// `SettingsWindow.showWindow` / `windowWillClose`. Used by e.g.
    /// `ChatFontScaleService` to decide "detach the monitor while the window is
    /// closed".
    @Published private(set) var isVisible: Bool = false

    /// Weak reference to the currently open settings window. The NSWindow is
    /// used as an identifier (to decide by object identity rather than relying
    /// on title-string matching). Reset to `nil` after it closes.
    private(set) weak var window: NSWindow?

    func setWindow(_ window: NSWindow?, visible: Bool) {
        self.window = window
        isVisible = visible
    }
}

class SettingsWindow: NSWindowController, NSWindowDelegate {
    private let processManager: ProcessManager

    init(processManager: ProcessManager) {
        self.processManager = processManager
        let hostingView = NSHostingView(rootView: SettingsFormView(configService: ConfigService.shared, processManager: processManager))

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Local Model Wrangler 設定"
        win.minSize = NSSize(width: 800, height: 550)
        win.center()
        win.contentView = hostingView

        super.init(window: win)
        win.delegate = self
    }

    override init(window _: NSWindow?) {
        // Called from Storyboard — use default
        let pm = ProcessManager.shared
        processManager = pm
        let cs = ConfigService.shared
        let hostingView = NSHostingView(rootView: SettingsFormView(configService: cs, processManager: pm))

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Local Model Wrangler 設定"
        win.minSize = NSSize(width: 800, height: 550)
        win.center()
        win.contentView = hostingView

        super.init(window: win)
        win.delegate = self
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func showWindow(_ sender: Any?) {
        // Treat as a regular app (showing in Dock / ⌘Tab) only while the window
        // is open. On close, windowWillClose returns to .accessory and reverts
        // to a menu-bar-resident app.
        NSApp.setActivationPolicy(.regular)
        super.showWindow(sender)
        NSApp.activate(ignoringOtherApps: true)
        // Reflect into SettingsWindowState so e.g. ChatFontScaleService can
        // subscribe to "is the target window visible". Also hold a weak
        // reference to decide by object identity rather than title-string matching.
        SettingsWindowState.shared.setWindow(window, visible: true)
    }

    func windowWillClose(_ notification: Notification) {
        // Only react when the closing NSWindow is ourselves. Prevents a sheet /
        // child panel closing from collaterally switching to accessory or
        // flipping isVisible to false.
        guard (notification.object as AnyObject?) === window else { return }
        NSApp.setActivationPolicy(.accessory)
        SettingsWindowState.shared.setWindow(nil, visible: false)
    }
}
