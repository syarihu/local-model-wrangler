import SwiftUI
import AppKit

@main
struct LocalAgentBaseApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            // Empty settings scene — all UI is in menu bar
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBarManager: StatusBarManager?
    private var sigTermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let appSettings = AppSettingsService.shared
        appSettings.ensureDirectoryStructure()
        appSettings.migrateModelsConfigIfNeeded()

        if appSettings.migrationCompleted {
            ConfigService.shared.updateConfigPath(appSettings.modelsConfigURL)
        }

        // repos.yaml が無ければデフォルトリポジトリが自動登録される
        _ = RepoService.shared

        statusBarManager = StatusBarManager()
        statusBarManager?.createStatusBar()

        setupSignalHandler()
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusBarManager?.stopServer()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    private func setupSignalHandler() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
        source.resume()
        sigTermSource = source
    }
}
