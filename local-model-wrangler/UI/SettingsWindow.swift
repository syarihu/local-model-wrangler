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

    /// 設定ウィンドウが表示中かどうか。`SettingsWindow.showWindow` /
    /// `windowWillClose` で更新される。`ChatFontScaleService` 等が
    /// 「ウィンドウが閉じている間はモニタを外す」判定に使う。
    @Published private(set) var isVisible: Bool = false

    /// 現在開いている設定ウィンドウへの弱参照。NSWindow は識別子として使う
    /// (タイトル文字列マッチに頼らず object identity で判定するため)。閉じた
    /// 後は `nil` に戻す。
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
        // ウィンドウを開いている間だけ通常アプリ扱いにして Dock / ⌘Tab に出す。
        // 閉じたら windowWillClose で .accessory に戻し、メニューバー常駐に復帰する。
        NSApp.setActivationPolicy(.regular)
        super.showWindow(sender)
        NSApp.activate(ignoringOtherApps: true)
        // ChatFontScaleService 等が「対象ウィンドウが可視か」を購読できるよう
        // SettingsWindowState 側に反映する。タイトル文字列マッチに頼らず object
        // identity で判定するための弱参照も合わせて保持。
        SettingsWindowState.shared.setWindow(window, visible: true)
    }

    func windowWillClose(_ notification: Notification) {
        // 閉じてくる NSWindow が自分自身の場合だけ反応する。シート / 子パネルが
        // 閉じたときに巻き添えで accessory 化したり、isVisible を false に
        // 倒したりするのを防ぐ。
        guard (notification.object as AnyObject?) === window else { return }
        NSApp.setActivationPolicy(.accessory)
        SettingsWindowState.shared.setWindow(nil, visible: false)
    }
}
