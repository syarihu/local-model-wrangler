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

        // Must run before anything touches a service `shared`: several of them call
        // `load()` from `init`, so a `lastError` can be set during that first access.
        // Wiring the providers afterwards would leave those first messages in English.
        wireLocalizedErrorMessages()

        // Also before the first `shared` access: these services lazily build
        // themselves from `AppSettings.default` when nothing is installed, which
        // would point them at the default `~/.local-model-wrangler` tree even if the
        // user moved `base_directory`. Passed as a closure because
        // `AppSettingsService.shared` is not resolved yet at this point.
        ConfigService.defaultSettingsProvider = { AppSettingsService.shared }
        RepoService.defaultSettingsProvider = { AppSettingsService.shared }
        EmbeddingCacheService.defaultSettingsProvider = { AppSettingsService.shared }
        ExternalMCPService.defaultSettingsProvider = { AppSettingsService.shared }
        EmbeddingServerService.defaultSettingsProvider = { AppSettingsService.shared }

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

        // Redundant with `defaultSettingsProvider` above on purpose: the provider makes
        // `shared` correct no matter who touches it first, and these lines keep the
        // wiring explicit and greppable. They also pin the concrete instance the rest
        // of launch shares, instead of whatever the lazy path happened to build.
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
        // start-failure loop it stays `.backoffCoolingDown` and won't start.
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

    /// Install the `L10n`-backed renderers for the error types that live in the
    /// extracted SPM modules.
    ///
    /// Those modules can't see `L10n` (the string catalog is copied into the app
    /// bundle by `build.sh`, and `Utilities/L10n.swift` belongs to this target), so
    /// each error enum exposes a `messageProvider` hook with an English fallback and
    /// the app fills it in here. Same pattern as `MarkdownText.copyLabelProvider` and
    /// `ConfigService.duplicateModel(id:nameFormatter:)`.
    ///
    /// Returning `nil` for a case means "no catalog entry" — the enum then renders
    /// its own English text (e.g. bare `HTTP 500` strings, which are not translated).
    private func wireLocalizedErrorMessages() {
        ConfigError.messageProvider = { error in
            switch error {
            case let .loadFailed(detail): L10n.configErrorLoadFailed(detail)
            case let .saveFailed(detail): L10n.configErrorSaveFailed(detail)
            case .modelAlreadyExists, .modelNotFound: nil
            }
        }

        RepoError.messageProvider = { error in
            switch error {
            case let .loadFailed(detail): L10n.repoErrorLoadFailed(detail)
            case let .saveFailed(detail): L10n.repoErrorSaveFailed(detail)
            case let .cloneFailed(detail): L10n.repoErrorCloneFailed(detail)
            case let .pullFailed(detail): L10n.repoErrorPullFailed(detail)
            case let .buildFailedExit(code): L10n.repoErrorBuildFailedExit(code)
            case let .buildFailed(detail): L10n.repoErrorBuildFailed(detail)
            }
        }

        ExternalMCPError.messageProvider = { error in
            switch error {
            case let .loadFailed(detail): L10n.externalMcpErrorLoadFailed(detail)
            case let .saveFailed(detail): L10n.externalMcpErrorSaveFailed(detail)
            case let .idExists(id): L10n.externalMcpErrorIDExists(id)
            case let .idReserved(id): L10n.externalMcpErrorIDReserved(id)
            }
        }

        // Numbers go through `%@` rather than `%lld` because `String(format:locale:)`
        // groups integers by the locale's thousands separator, which would render the
        // JSON-RPC code -32700 as "-32,700".
        MCPError.messageProvider = { error in
            switch error {
            case .invalidResponse: L10n.mcpErrorInvalidResponse
            case .noResponse: L10n.mcpErrorNoResponse
            case let .rpcError(code, message): L10n.mcpErrorRPC(String(code), message)
            case let .http(status): L10n.mcpErrorHTTP(String(status))
            case .authRequired: L10n.mcpErrorAuthRequired
            case .responseTooLarge: L10n.mcpErrorResponseTooLarge
            case let .parseFailure(kind, snippet):
                switch kind {
                case .sse: L10n.mcpErrorParseSSE(snippet)
                case .json: L10n.mcpErrorParseJSON(snippet)
                case .sseMissingDataLine: L10n.mcpErrorParseSSEMissingDataLine(snippet)
                case .sseJSON: L10n.mcpErrorParseSSEJSON(snippet)
                }
            case let .noConnection(toolName): L10n.mcpErrorNoConnection(toolName)
            case let .invalidServerURL(url): L10n.mcpErrorInvalidServerURL(url)
            }
        }

        MCPServerStartError.messageProvider = { error in
            switch error {
            case .cannotStart: L10n.mcpErrorCannotStart
            case let .uvNotFound(path): L10n.mcpErrorUvNotFound(path)
            case let .startFailed(repoName, reason): L10n.mcpErrorStartFailed(repoName, reason)
            }
        }

        EmbeddingServerStartError.messageProvider = { error in
            switch error {
            case .binaryMissing: L10n.serverStartErrorBinaryMissing
            case .exitedImmediately: L10n.serverStartErrorExitedImmediately
            case let .healthcheckTimeout(seconds): L10n.serverStartErrorHealthcheckTimeout(seconds)
            case let .startFailed(detail): L10n.serverStartErrorStartFailed(detail)
            case let .portInUse(holder):
                if let name = holder.name, let pid = holder.pid {
                    L10n.serverStartErrorPortInUse(holder.port, name: name, pid: pid)
                } else {
                    L10n.serverStartErrorPortInUseUnknown(holder.port)
                }
            }
        }

        AppSettingsError.messageProvider = { error in
            switch error {
            case let .loadFailed(detail): L10n.settingsErrorLoadFailed(detail)
            case let .saveFailed(detail): L10n.settingsErrorSaveFailed(detail)
            case .benchSlugReadFailed: L10n.settingsErrorBenchSlugReadFailed
            case .benchSlugParseFailed: L10n.settingsErrorBenchSlugParseFailed
            case let .benchSlugWriteFailed(detail): L10n.settingsErrorBenchSlugWriteFailed(detail)
            }
        }

        ExplorationTargetError.messageProvider = { error in
            switch error {
            case let .loadFailed(detail): L10n.targetErrorLoadFailed(detail)
            case let .saveFailed(detail): L10n.targetErrorSaveFailed(detail)
            }
        }

        SemanticIndexError.messageProvider = { error in
            switch error {
            case let .loadFailed(detail): L10n.indexErrorLoadFailed(detail)
            case let .saveFailed(detail): L10n.indexErrorSaveFailed(detail)
            case .benchRunning: L10n.indexErrorBenchRunning
            case .serverNotRunning: L10n.indexErrorServerNotRunning
            case .embeddingsParseFailed: L10n.indexErrorEmbeddingsParseFailed
            case .httpError, .serverError: nil
            }
        }

        GlobalContextIndexError.messageProvider = { error in
            switch error {
            case let .loadFailed(detail): L10n.globalContextErrorLoadFailed(detail)
            case let .saveFailed(detail): L10n.globalContextErrorSaveFailed(detail)
            case .serverNotRunning: L10n.indexErrorServerNotRunning
            case .embeddingsParseFailed: L10n.indexErrorEmbeddingsParseFailed
            case .httpError: nil
            }
        }

        LoopbackCallbackServer.CallbackError.messageProvider = { error in
            switch error {
            case .timedOut: L10n.oauthCallbackErrorTimedOut
            case let .listenerFailed(detail): L10n.oauthCallbackErrorListenerFailed(detail)
            }
        }

        // Interpolated rather than inlined so the page follows the app's
        // language like the rest of the UI. The values come from the catalog,
        // never from the request, so there is nothing to HTML-escape.
        LoopbackCallbackServer.htmlResponseProvider = {
            """
            <!doctype html><html><head><meta charset="utf-8"><title>\(L10n.oauthCallbackPageTitle)</title></head>
            <body style="font-family:-apple-system,sans-serif;text-align:center;padding-top:60px">
            <h2>\(L10n.oauthCallbackPageHeading)</h2><p>\(L10n.oauthCallbackPageBody)</p></body></html>
            """
        }

        MCPOAuthService.OAuthError.messageProvider = { error in
            switch error {
            case .discoveryFailed: L10n.oauthErrorDiscoveryFailed
            case let .registrationFailed(detail): L10n.oauthErrorRegistrationFailed(detail)
            case .stateMismatch: L10n.oauthErrorStateMismatch
            case let .authorizationDenied(detail): L10n.oauthErrorAuthorizationDenied(detail)
            case let .tokenExchangeFailed(detail): L10n.oauthErrorTokenExchangeFailed(detail)
            case .noToken: L10n.oauthErrorNoToken
            }
        }

        MCPOAuthService.detailProvider = { detail in
            switch detail {
            case .noRegistrationEndpoint: L10n.oauthDetailNoRegistrationEndpoint
            case .missingCode: L10n.oauthDetailMissingCode
            case .invalidRegistrationEndpoint: L10n.oauthDetailInvalidRegistrationEndpoint
            case .invalidTokenEndpoint: L10n.oauthDetailInvalidTokenEndpoint
            }
        }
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
