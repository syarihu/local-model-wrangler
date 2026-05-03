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
        win.title = "Local Agent Base 設定"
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
        win.title = "Local Agent Base 設定"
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
        // ウィンドウを開いている間だけ通常アプリ扱いにして Dock / ⌘Tab に出す。
        // 閉じたら windowWillClose で .accessory に戻し、メニューバー常駐に復帰する。
        NSApp.setActivationPolicy(.regular)
        super.showWindow(sender)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}
