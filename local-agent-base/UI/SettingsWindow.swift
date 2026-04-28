import AppKit
import SwiftUI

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
        win.title = "Local Agent Base 設定"
        win.minSize = NSSize(width: 800, height: 550)
        win.center()
        // SwiftUI の .toolbar を初回レイアウトから NSToolbar に登録させるため、
        // NSHostingView を contentView に設定する前にツールバーを割り当てる
        win.toolbar = NSToolbar(identifier: "SettingsToolbar")
        win.toolbarStyle = .unified
        win.contentView = hostingView

        super.init(window: win)
    }

    override init(window _: NSWindow?) {
        // Called from Storyboard — use default
        let pm = ProcessManager()
        processManager = pm
        let cs = ConfigService.shared
        let hostingView = NSHostingView(rootView: SettingsFormView(configService: cs, processManager: pm))

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Local Agent Base 設定"
        win.minSize = NSSize(width: 800, height: 550)
        win.center()
        // SwiftUI の .toolbar を初回レイアウトから NSToolbar に登録させるため、
        // NSHostingView を contentView に設定する前にツールバーを割り当てる
        win.toolbar = NSToolbar(identifier: "SettingsToolbar")
        win.toolbarStyle = .unified
        win.contentView = hostingView

        super.init(window: win)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        NSApp.activate(ignoringOtherApps: true)
    }
}
