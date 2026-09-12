import AppKit
import SwiftUI

@main
struct LocalModelWranglerApp: App {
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

    func applicationDidFinishLaunching(_: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let appSettings = AppSettingsService.shared
        // Keep UserDefaults `AppleLanguages` in sync with the persisted language
        // preference. macOS reads it at launch, so this run already resolved its
        // bundle localization; this mainly ensures the value is applied from the
        // next launch when settings.yaml was edited out-of-band.
        appSettings.applyAppLanguageToUserDefaults()
        appSettings.ensureDirectoryStructure()
        BuiltinToolProvider.setupEnvironment()

        // Configure DesignSystem localization hooks
        MarkdownText.copyLabelProvider = { L10n.commonCopy }
        MarkdownText.copiedLabelProvider = { L10n.commonCopied }

        // Wire infrastructure DI providers and shared instances with AppSettingsService
        CommandLineBuilder.defaultSettings = { AppSettingsService.shared.settings }
        CommandLineBuilder.repoService = { RepoService.shared }
        MCPServerManager.uvPathProvider = { AppSettingsService.shared.settings.uvPath }
        ProcessManager.baseDirectoryURLProvider = { AppSettingsService.shared.baseDirectoryURL }

        ConfigService.shared = ConfigService(settingsProvider: appSettings)
        RepoService.shared = RepoService(settingsProvider: appSettings)
        EmbeddingCacheService.shared = EmbeddingCacheService(settingsProvider: appSettings)
        ExternalMCPService.shared = ExternalMCPService(settingsProvider: appSettings)
        EmbeddingServerService.shared = EmbeddingServerService(settingsProvider: appSettings)

        IndexJanitorService.defaultTargetsProvider = { ExplorationTargetService.shared.targets }
        IndexJanitorService.defaultIsStreamingProvider = { ChatService.shared.isStreaming }
        IndexJanitorService.defaultIsBenchRunningProvider = { BenchRunnerService.shared.isRunning }
        SemanticIndexService.defaultSettingsProvider = { AppSettingsService.shared }
        SemanticIndexService.defaultIsBenchRunningProvider = { BenchRunnerService.shared.isRunning }
        SemanticIndexService.shared.settingsProvider = appSettings
        GlobalContextIndexService.defaultSettingsProvider = { AppSettingsService.shared }
        GlobalContextIndexService.shared.settingsProvider = appSettings

        // If repos.yaml is missing, the default repositories are auto-registered.
        _ = RepoService.shared

        statusBarManager = StatusBarManager()
        statusBarManager?.createStatusBar()

        // Auto-start the embedding server if semantic search is already enabled.
        let embedding = EmbeddingServerService.shared
        embedding.refreshStatus()
        if case .stopped = embedding.status {
            embedding.startServer()
        }

        // Auto-start the auxiliary LLM (title generation, etc.) if already
        // enabled. `refreshStatus()` checks the backoff deadline, so during a
        // start-failure loop it stays `.backoffCoolingDown` and won't start
        // (codex review M4).
        let auxiliary = AuxiliaryLLMService.shared
        auxiliary.refreshStatus()
        if case .stopped = auxiliary.status {
            auxiliary.startServer()
        }

        // Run the janitor (FSEvents watching + idle re-indexing) as a resident
        // service. Watchers are attached only to indexed targets and processed
        // in batches when idle.
        IndexJanitorService.shared.targetsProvider = { ExplorationTargetService.shared.targets }
        IndexJanitorService.shared.isStreamingProvider = { ChatService.shared.isStreaming }
        IndexJanitorService.shared.isBenchRunningProvider = { BenchRunnerService.shared.isRunning }
        IndexJanitorService.shared.start()

        // Track each target's current git branch. Watches `.git/HEAD` via
        // FSEvents to reflect checkouts immediately, so the UI can show "which
        // branch are we on right now".
        GitBranchService.shared.start()

        // Resident service that auto-detects worktrees under parent repos and
        // registers them as child targets. Reconciles every 60s, adding new
        // worktrees as children and cleaning up removed ones.
        WorktreeRegistrarService.shared.start()

        // Unix-domain-socket bridge for the `lmw` terminal client. The CLI is
        // a thin front-end; the agent loop keeps running in this process.
        CLIBridgeServer.shared.start()

        setupSignalHandler()
    }

    func applicationWillTerminate(_: Notification) {
        // Reliably terminate child processes before the app disappears. Each
        // subsystem gets a 1.5s budget so the total stays within 5s (macOS's
        // applicationWillTerminate timeout is roughly 5-10s).
        // Close CLI clients first (best-effort session_closed) so they see a
        // clean shutdown instead of a bare EOF mid-turn.
        CLIBridgeServer.shared.stop()
        IndexJanitorService.shared.stop()
        GitBranchService.shared.stop()
        WorktreeRegistrarService.shared.stop()
        // Save the persistent hash cache synchronously to avoid a detached task racing the shutdown.
        EmbeddingCacheService.shared.saveSync()
        EmbeddingServerService.shared.stopServerSync(timeout: 1.5)
        AuxiliaryLLMService.shared.stopServerSync(timeout: 1.5)
        // Terminate any stdio MCP child processes spawned for external MCP servers.
        MCPRegistry.shared.shutdownAllSync(timeout: 1.5)
        statusBarManager?.stopServerSync(timeout: 3.0)
        // Release the dedicated URLSession used for SSE. In step with the other
        // long-lived resources, explicitly close connections and internal queues.
        ChatService.shared.shutdown()
        // Release all continuations suspended awaiting approval. If they remain
        // when the app exits, a SWIFT TASK CONTINUATION MISUSE-style warning is
        // emitted, so always drain them.
        WriteApprovalService.shared.cancelAll()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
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
