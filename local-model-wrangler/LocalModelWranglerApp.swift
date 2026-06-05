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
        appSettings.ensureDirectoryStructure()

        // repos.yaml が無ければデフォルトリポジトリが自動登録される
        _ = RepoService.shared

        statusBarManager = StatusBarManager()
        statusBarManager?.createStatusBar()

        // 意味検索が有効化済みなら埋め込みサーバーを自動起動
        let embedding = EmbeddingServerService.shared
        embedding.refreshStatus()
        if case .stopped = embedding.status {
            embedding.startServer()
        }

        // 補助 LLM (タイトル生成等) が有効化済みなら自動起動。`refreshStatus()` 内で
        // バックオフ期限が確認されるので、起動失敗ループ中は `.backoffCoolingDown`
        // のまま起動しない (codex review M4)。
        let auxiliary = AuxiliaryLLMService.shared
        auxiliary.refreshStatus()
        if case .stopped = auxiliary.status {
            auxiliary.startServer()
        }

        // FSEvents 監視 + idle 再 index の janitor を常駐起動。indexed な target
        // にだけ watcher が張られ、idle 時にバッチ処理される。
        IndexJanitorService.shared.start()

        // 各 target の現在 git ブランチを追跡。`.git/HEAD` を FSEvents で監視して
        // checkout 即反映。UI で「いまどのブランチを見てるか」を表示するため。
        GitBranchService.shared.start()

        // 親リポ配下の worktree を自動検出して子 target として登録する常駐サービス。
        // 60 秒ごとに reconcile して、新規 worktree は子に追加、削除済みは整理する。
        WorktreeRegistrarService.shared.start()

        setupSignalHandler()
    }

    func applicationWillTerminate(_: Notification) {
        // アプリが消える前に子プロセスを確実に終了させる。各サブシステムには
        // 1.5 秒の budget を渡し、合計でも 5 秒以内に収まるようにする
        // (macOS の applicationWillTerminate のタイムアウトは 5-10 秒程度)。
        IndexJanitorService.shared.stop()
        GitBranchService.shared.stop()
        WorktreeRegistrarService.shared.stop()
        // 永続ハッシュキャッシュを同期で保存。終了寸前で detached が race するのを避ける。
        EmbeddingCacheService.shared.saveSync()
        EmbeddingServerService.shared.stopServerSync(timeout: 1.5)
        AuxiliaryLLMService.shared.stopServerSync(timeout: 1.5)
        statusBarManager?.stopServerSync(timeout: 3.0)
        // SSE 用の専用 URLSession を解放。他の長寿命リソースと足並みを揃えて、
        // 接続・内部キューを明示的に閉じる。
        ChatService.shared.shutdown()
        // 承認待ちで suspend してる継続を全て解放。残ったままアプリが終了すると
        // SWIFT TASK CONTINUATION MISUSE 相当の警告が出るので必ず払う。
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
