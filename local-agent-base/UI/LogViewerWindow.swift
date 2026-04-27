import AppKit
import SwiftUI

class LogViewerWindow: NSWindowController {
    convenience init(processManager: ProcessManager) {
        let hostingView = NSHostingView(rootView: LogViewerView(processManager: processManager))

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Local Agent Base ログ"
        win.minSize = NSSize(width: 500, height: 300)
        win.center()
        win.contentView = hostingView

        self.init(window: win)
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        NSApp.activate(ignoringOtherApps: true)
    }
}
