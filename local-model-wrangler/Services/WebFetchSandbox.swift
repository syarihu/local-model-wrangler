import Foundation

/// Namespace consolidating `web_fetch`'s sandbox-exec state / probe / profile.
/// Split out from `BuiltinWebFetchTool` to separate responsibilities.
///
/// Responsibilities:
/// - Probe sandbox-exec launchability at runtime and cache the result
/// - Hold the production sandbox profile
/// - A type representing the 3 states "sandboxed / unsandboxed allowed /
///   unavailable"
enum WebFetchSandbox {
    enum State {
        case sandboxed // use sandbox-exec
        case unsandboxedAllowed // user has explicitly consented
        case unavailableAndNotAllowed // unavailable + no explicit consent → refuse

        var uiLabel: String {
            switch self {
            case .sandboxed: return "sandbox-exec で隔離"
            case .unsandboxedAllowed: return "**unsandboxed** (明示設定により sandbox 無効化中)"
            case .unavailableAndNotAllowed: return "unavailable"
            }
        }
    }

    static let sandboxExecPath = "/usr/bin/sandbox-exec"
    static let curlPath = "/usr/bin/curl"

    /// Production sandbox profile. Grants only the permissions needed for curl to
    /// run, and broadly denies writes (file-write*) / IPC / fork. Passed at
    /// `web_fetch`'s curl launch as `sandbox-exec -p <this> /usr/bin/curl ...`.
    static let sandboxProfile = """
    (version 1)
    (deny default)
    (allow process-exec)
    (allow process-fork)
    (allow file-read*)
    (allow file-write-data (subpath "/dev/null"))
    (allow network-outbound)
    (allow network-bind (local ip))
    (allow mach-lookup)
    (allow ipc-posix-shm)
    (allow sysctl-read)
    (allow signal (target self))
    """

    /// Decide whether the sandbox can be used from the settings + sandbox-exec
    /// probe result.
    /// - probe success → `.sandboxed`
    /// - probe failure + `webFetchAllowUnsandboxed = true` → `.unsandboxedAllowed`
    /// - probe failure + same setting false → `.unavailableAndNotAllowed`
    ///   (= web_fetch refused)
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

    /// Probe that checks sandbox-exec's **launchability**.
    ///
    /// Verification scope (what the production profile + curl --version can check):
    ///   1. `sandbox-exec` itself launches (SIP / permission / existence)
    ///   2. The production `sandboxProfile` (deny-default based) is valid on the
    ///      current macOS syntactically / in its permission set (= sandbox_apply
    ///      succeeds)
    ///   3. Process launch of `/usr/bin/curl` is permitted under that profile
    ///      (`(allow process-exec)` / `(allow file-read*)` etc. are present in the
    ///      profile)
    ///
    /// Out of verification scope (needed for a real fetch but not exercised by the
    /// probe):
    ///   - The effectiveness of `(allow network-outbound)` / `(allow mach-lookup)`
    ///     (`curl --version` performs no network egress / DNS lookup)
    ///   - The TLS handshake / DNS resolve / connect path for a real URL
    ///   - OS-side behavior updates for rules newly added to the sandbox profile
    ///
    /// → Cases where the probe is healthy but a real fetch fails due to a missing
    /// profile rule can remain (= availability issue, no confidentiality impact).
    /// Assumes the profile is continuously refined via integration tests and
    /// real-world feedback.
    /// The result is cached per-process (sandbox-exec's state doesn't change during
    /// the app's lifetime, so once is enough).
    ///
    /// **Race mitigation**: when multiple Tasks enter `resolveState()` in parallel
    /// right after launch, the old implementation had both launch `sandbox-exec`
    /// and overwrite the result last-writer-wins (= a path existed where even a
    /// healthy environment was temporarily observed as false). Hold the in-progress
    /// Task in a box and have later callers `await` the same Task, making it
    /// idempotent.
    private enum ProbeState {
        case unstarted
        case running(Task<Bool, Never>)
        case resolved(Bool)
    }

    private static let probeState = Locked<ProbeState>(.unstarted)

    private static func probeIsHealthy() async -> Bool {
        // Within the critical section, atomically decide whether "I start the
        // probe," "I wait on another Task's Task," or "I read resolved."
        let action = probeState.mutate { (state: inout ProbeState) -> ProbeState in
            switch state {
            case .resolved, .running:
                return state
            case .unstarted:
                let task = Task<Bool, Never>.detached {
                    await runProbe()
                }
                state = .running(task)
                return state
            }
        }
        switch action {
        case let .resolved(value):
            return value
        case let .running(task):
            // Whether initiator or piggybacker, await the same Task's value to
            // obtain the same result. If multiple callers arrive in parallel, they
            // all just overwrite `.resolved(result)` with the identical result, so
            // it's idempotent with no side effects.
            let result = await task.value
            probeState.mutate { state in state = .resolved(result) }
            return result
        case .unstarted:
            // Right after mutate it must be .running or .resolved. As insurance
            // against an invariant violation, lean to false (= fail-closed).
            return false
        }
    }

    /// The probe core that actually launches sandbox-exec.
    private static func runProbe() async -> Bool {
        guard FileManager.default.isExecutableFile(atPath: sandboxExecPath) else {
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
            return result.exitCode == 0
        } catch {
            return false
        }
    }
}
