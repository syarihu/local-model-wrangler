import Foundation
import LMWProtocol

/// How a terminal session starts: which folder it works in, the trust question
/// for an unregistered one, and the limits that follow from the answer.
extension CLIBridgeConnection {
    func handleStartSession(_ request: CLIClientMessage.StartSession) {
        var mode: SessionMode?
        if let raw = request.mode {
            guard let parsed = SessionMode(rawValue: raw) else {
                sendError(code: "invalid_request", message: "unknown mode: \(raw)", fatal: false)
                return
            }
            mode = parsed
        }
        var trust: TrustRequest?
        if let raw = request.trust {
            guard let parsed = TrustRequest(rawValue: raw) else {
                sendError(code: "invalid_request", message: "unknown trust value: \(raw)", fatal: false)
                return
            }
            trust = parsed
        }

        startGeneration += 1
        pendingTrust = nil
        abandonSession()

        let cwd = PathResolver.expandTilde(request.cwd)
        let registered = ExplorationTargetService.shared.targets
        guard !registered.isEmpty,
              SessionFolderResolver.isInUnregisteredWorktree(cwd: cwd, home: Self.homePath, registered: registered)
        else {
            prepareSession(cwd: cwd, mode: mode, trust: trust)
            return
        }
        // A new worktree of a registered repository is only scanned once a
        // minute. Register it now so it resolves like any other.
        let generation = startGeneration
        Task { @MainActor in
            await WorktreeRegistrarService.shared.reconcile()
            guard !closed, generation == startGeneration else { return }
            prepareSession(cwd: cwd, mode: mode, trust: trust)
        }
    }

    /// Re-issuing start_session (e.g. /clear) abandons the old forwarder. The
    /// old session itself stays in the app's sidebar.
    private func abandonSession() {
        guard let old = forwarder else { return }
        if old.turnActive {
            ChatService.shared.cancelStreaming(sessionID: old.session.id)
        }
        old.teardown()
        forwarder = nil
    }

    private static var homePath: String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    private func prepareSession(cwd: String, mode: SessionMode?, trust: TrustRequest?) {
        let resolved = SessionFolderResolver.resolve(
            cwd: cwd,
            home: Self.homePath,
            registered: ExplorationTargetService.shared.targets
        )
        switch resolved {
        case let .registered(target):
            startSession(mode: mode, registered: target)
        case .tooBroad:
            startSession(mode: mode, note: trust == nil ? nil : .tooBroad)
        case nil:
            let outcome = FolderTrustPolicy.unresolvedFolder(
                trust: trust,
                explicitMode: mode,
                defaultMode: AppSettingsService.shared.settings.defaultSessionMode
            )
            apply(outcome, folder: cwd, requestedMode: mode)
        case let .folder(path):
            let outcome = FolderTrustPolicy.outcome(
                trust: trust,
                decision: FolderTrustService.shared.decision(for: path),
                explicitMode: mode,
                defaultMode: AppSettingsService.shared.settings.defaultSessionMode
            )
            apply(outcome, folder: path, requestedMode: mode)
        }
    }

    private func apply(_ outcome: FolderPolicyOutcome, folder: String, requestedMode: SessionMode?) {
        switch outcome {
        case .ask:
            pendingTrust = (requestedMode, folder)
            send(.trustRequest(.init(path: folder)))
        case let .useFolder(grant, record, mode):
            var note: TargetNote? = grant == .exploreOnly ? .exploreOnly : nil
            if record, !FolderTrustService.shared.record(path: folder, trusted: true) {
                note = .trustedNotSaved
            }
            startSession(mode: mode, folder: folder, grant: grant, note: note)
        case let .noTarget(note, grant, mode):
            startSession(mode: mode, grant: grant, note: note)
        case .reject:
            sendError(
                code: "untrusted_folder",
                message: "This folder is not trusted, so only explore mode is available (pass --trust to allow more)",
                fatal: true
            )
        }
    }

    func handleTrustResponse(_ response: CLIClientMessage.TrustResponse) {
        guard let pending = pendingTrust else {
            sendError(code: "invalid_request", message: "no trust question is pending", fatal: false)
            return
        }
        pendingTrust = nil
        let saved = FolderTrustService.shared.record(path: pending.folder, trusted: response.trusted)
        if response.trusted {
            startSession(mode: pending.mode, folder: pending.folder, grant: .full, note: saved ? nil : .trustedNotSaved)
        } else {
            startSession(mode: pending.mode, note: saved ? .declined : .declinedNotSaved)
        }
    }

    private func startSession(
        mode: SessionMode?,
        registered: ExplorationTarget? = nil,
        folder: String? = nil,
        grant: FolderGrant? = nil,
        note: TargetNote? = nil
    ) {
        // The folder target is built once, so the prompt names it the same way
        // on every turn.
        let folderTarget = folder.map {
            ExplorationTarget(id: UUID(), name: URL(fileURLWithPath: $0).lastPathComponent, path: $0)
        }
        let sessionID = ChatService.shared.newSession(mode: mode, select: false, folderTarget: folderTarget)
        guard let session = ChatService.shared.session(id: sessionID) else {
            sendError(code: "internal", message: "session creation failed", fatal: true)
            return
        }
        session.folderGrant = grant
        if let registered {
            session.targetIDs = [registered.id]
        }

        forwarder = CLISessionForwarder(session: session) { [weak self] event in
            self?.send(event)
        }
        let slashCommands = SlashCommandService.shared.commands(forTargetIDs: session.targetIDs).map {
            CLIServerMessage.SlashCommandInfo(
                name: $0.slashName,
                argumentHint: $0.argumentHint,
                description: $0.description,
                scope: $0.scopeLabel
            )
        }
        send(.sessionStarted(.init(
            sessionId: session.id,
            mode: session.mode.rawValue,
            targets: (registered ?? folderTarget).map { [$0.name] } ?? [],
            slashCommands: slashCommands,
            targetNote: note?.rawValue
        )))
    }

    /// The targets of a turn from this terminal. The folder target stays for
    /// the whole session: it was decided when the session started.
    static func turnTargets(for session: ChatSession) -> [ExplorationTarget] {
        let registered = ExplorationTargetService.shared.targets.filter { session.targetIDs.contains($0.id) }
        return registered + (session.folderTarget.map { [$0] } ?? [])
    }

    /// The app's mode picker can raise the mode without asking this bridge, so
    /// the grant is checked again before each turn.
    func refusesTurn(for session: ChatSession) -> Bool {
        guard session.folderGrant == .exploreOnly, session.mode >= .edit else { return false }
        sendUntrustedMode()
        return true
    }

    func sendUntrustedMode() {
        sendError(
            code: "untrusted_folder",
            message: "This folder is not trusted, so only explore mode is available "
                + "(restart with --trust to allow more)",
            fatal: false
        )
    }
}
