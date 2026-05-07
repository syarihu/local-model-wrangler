import Foundation

/// `web_fetch` の sandbox-exec 周りの状態 / probe / profile を集約する名前空間。
/// `BuiltinWebFetchTool` から切り出して責務を分離した。
///
/// 責務:
/// - sandbox-exec の起動可能性を runtime で probe して結果をキャッシュ
/// - 本番 sandbox profile の保持
/// - 「sandboxed / unsandboxed allowed / unavailable」の 3 状態を表す type
enum WebFetchSandbox {
    enum State {
        case sandboxed // sandbox-exec を使う
        case unsandboxedAllowed // ユーザーが明示同意済み
        case unavailableAndNotAllowed // unavailable + 明示同意なし → 拒否

        var uiLabel: String {
            switch self {
            case .sandboxed: return "sandbox-exec で隔離"
            case .unsandboxedAllowed: return "**unsandboxed** (明示設定により sandbox 無効化中)"
            case .unavailableAndNotAllowed: return "unavailable"
            }
        }
    }

    static let sandboxExecPath = "/usr/sbin/sandbox-exec"
    static let curlPath = "/usr/bin/curl"

    /// 本番 sandbox プロファイル。curl が動くだけの権限を許可し、書き込み
    /// (file-write*) / IPC / fork は基本拒否する。`web_fetch` の curl 起動時に
    /// `sandbox-exec -p <これ> /usr/bin/curl ...` の形で渡す。
    static let sandboxProfile = """
    (version 1)
    (deny default)
    (allow process-exec)
    (allow process-fork)
    (allow file-read*)
    (allow file-write-data (subpath "/dev/null"))
    (allow network-outbound)
    (allow network-bind (local ip "*:0"))
    (allow mach-lookup)
    (allow ipc-posix-shm)
    (allow sysctl-read)
    (allow signal (target self))
    """

    /// 設定 + sandbox-exec probe 結果から sandbox 利用可否を決定する。
    /// - probe 成功 → `.sandboxed`
    /// - probe 失敗 + `webFetchAllowUnsandboxed = true` → `.unsandboxedAllowed`
    /// - probe 失敗 + 同設定 false → `.unavailableAndNotAllowed` (= web_fetch 拒否)
    static func resolveState() async -> State {
        let probeOK = await probeIsHealthy()
        if probeOK {
            return .sandboxed
        }
        let allowUnsandboxed = await readAllowUnsandboxed()
        return allowUnsandboxed ? .unsandboxedAllowed : .unavailableAndNotAllowed
    }

    @MainActor
    private static func readAllowUnsandboxed() -> Bool {
        AppSettingsService.shared.settings.webFetchAllowUnsandboxed
    }

    /// sandbox-exec の **起動可能性** を確認する probe。
    ///
    /// 検証スコープ (本番と同じ profile + curl --version で確認できる範囲):
    ///   1. `sandbox-exec` 自体が起動する (SIP / permission / 存在性)
    ///   2. 本番 `sandboxProfile` (deny default ベース) が現行 macOS で構文 /
    ///      許可集合上 valid (= sandbox_apply が成功する)
    ///   3. 同 profile 配下で `/usr/bin/curl` のプロセス起動が許可される
    ///      (`(allow process-exec)` / `(allow file-read*)` 等が profile に揃って
    ///      いる)
    ///
    /// 検証スコープ外 (実 fetch で必要だが probe で踏まないもの):
    ///   - `(allow network-outbound)` / `(allow mach-lookup)` の実効性
    ///     (`curl --version` は network egress / DNS lookup を行わない)
    ///   - 実 URL に対する TLS handshake / DNS resolve / connect 経路
    ///   - sandbox profile が新規追加した rule に対する OS 側の挙動更新
    ///
    /// → probe が healthy でも実 fetch が profile rule 不足で失敗するケースは
    /// 残りうる (= 可用性の問題、機密性は影響なし)。Integration test や
    /// 実運用フィードバックで profile を継続的に詰める前提。
    /// 結果は per-process でキャッシュ (sandbox-exec の状態は app 起動中に
    /// 変わらないので 1 回だけで十分)。
    private static let probeCache = Locked<Bool?>(nil)

    private static func probeIsHealthy() async -> Bool {
        if let cached = probeCache.value {
            return cached
        }
        guard FileManager.default.isExecutableFile(atPath: sandboxExecPath) else {
            probeCache.set(false)
            return false
        }
        do {
            let result = try await ShellHelper.runRaw(
                executable: sandboxExecPath,
                arguments: ["-p", sandboxProfile, curlPath, "--version"],
                environment: ["PATH": "/usr/bin:/usr/sbin:/bin:/sbin"],
                replaceEnvironment: true,
                timeoutSeconds: 3
            )
            let healthy = result.exitCode == 0
            probeCache.set(healthy)
            return healthy
        } catch {
            probeCache.set(false)
            return false
        }
    }
}
