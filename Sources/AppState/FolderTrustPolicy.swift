import Foundation
import Model

/// What the terminal client says it can do about trust (`start_session.trust`).
public enum TrustRequest: String, Sendable, CaseIterable {
    /// Interactive: the server may ask.
    case ask
    /// Interactive with `--trust`: record the folder as trusted.
    case allow
    /// Non-interactive with `--trust`: this session only.
    case allowOnce = "allow_once"
    /// Non-interactive without `--trust`: never ask, read-only.
    case exploreOnly = "explore_only"
}

/// Why a session has no target, or a limited one (`session_started.target_note`).
public enum TargetNote: String, Sendable {
    case tooBroad = "too_broad"
    case declined
    case exploreOnly = "explore_only"
    /// The folder is used, but the yes could not be saved.
    case trustedNotSaved = "trusted_not_saved"
    /// The folder is not used, and the no could not be saved.
    case declinedNotSaved = "declined_not_saved"
}

public enum FolderPolicyOutcome: Equatable, Sendable {
    case ask
    /// Use the folder as the session's target, first saving the trust answer
    /// when `record` is set.
    case useFolder(grant: FolderGrant, record: Bool, mode: SessionMode?)
    /// `grant` still limits the mode: a run that cannot ask, in a folder the
    /// user declined, must not be raised above explore later.
    case noTarget(note: TargetNote?, grant: FolderGrant?, mode: SessionMode?)
    /// The requested mode needs a trusted folder.
    case reject
}

public enum FolderTrustPolicy {
    /// For a `cwd` that cannot be resolved, so there is no folder to trust or
    /// use. A run that cannot ask keeps the limit of an undecided folder.
    public static func unresolvedFolder(
        trust: TrustRequest?,
        explicitMode: SessionMode?,
        defaultMode: SessionMode
    ) -> FolderPolicyOutcome {
        guard trust == .exploreOnly else { return .noTarget(note: nil, grant: nil, mode: explicitMode) }
        let undecided = outcome(trust: trust, decision: .undecided, explicitMode: explicitMode, defaultMode: defaultMode)
        guard case let .useFolder(grant, _, mode) = undecided else { return undecided }
        return .noTarget(note: nil, grant: grant, mode: mode)
    }

    /// `trust` is nil for clients that predate folder targets; they keep getting
    /// a plain chat. `mode` in the result replaces the requested one.
    public static func outcome(
        trust: TrustRequest?,
        decision: FolderTrustDecision,
        explicitMode: SessionMode?,
        defaultMode: SessionMode
    ) -> FolderPolicyOutcome {
        guard let trust else { return .noTarget(note: nil, grant: nil, mode: explicitMode) }
        if decision == .trusted {
            return .useFolder(grant: .full, record: false, mode: explicitMode)
        }
        switch trust {
        case .allow:
            return .useFolder(grant: .full, record: true, mode: explicitMode)
        case .allowOnce:
            return .useFolder(grant: .full, record: false, mode: explicitMode)
        case .ask:
            return decision == .declined ? .noTarget(note: .declined, grant: nil, mode: explicitMode) : .ask
        case .exploreOnly:
            if let explicitMode, explicitMode >= .edit { return .reject }
            let mode: SessionMode? = explicitMode ?? (defaultMode >= .edit ? .explore : nil)
            return decision == .declined
                ? .noTarget(note: .declined, grant: .exploreOnly, mode: mode)
                : .useFolder(grant: .exploreOnly, record: false, mode: mode)
        }
    }
}
