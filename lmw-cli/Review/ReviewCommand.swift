import Foundation
import LMWProtocol

/// `lmw review` after its first session has started: read the changes, run the
/// turns and report.
enum ReviewCommand {
    private static let cancelGrace = Duration.seconds(15)

    /// Returns the exit status.
    static func run(
        _ options: ReviewOptions, session: inout LiveReviewSession, ui: TerminalUI
    ) async -> Int32 {
        let repl = session.repl
        let timeout = options.timeoutSeconds.map { seconds in
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                if Task.isCancelled { return }
                await repl.reviewNote("The review timed out (\(seconds)s) — cancelling")
                await repl.timeOutReview()
                try? await Task.sleep(for: cancelGrace)
                if Task.isCancelled { return }
                await repl.reviewNote("The cancel did not take effect in time — disconnecting")
                await repl.closeReviewConnection()
            }
        }
        let (report, turns) = await review(options, session: &session)
        timeout?.cancel()
        emit(report, turns: turns, format: options.format, ui: ui)
        return report.succeeded ? 0 : 1
    }

    /// A report for a review that ended before it could start.
    static func reportFailure(_ failure: ReviewFailure, format: OutputFormat, ui: TerminalUI?) {
        var report = ReviewReport(reason: failure.reason)
        report.error = failure.message
        emit(report, turns: 0, format: format, ui: ui)
    }

    private static func emit(_ report: ReviewReport, turns: Int, format: OutputFormat, ui: TerminalUI?) {
        switch format {
        case .pretty:
            let summary = "\n" + report.summary(turns: turns)
            if let ui {
                ui.emit(summary)
            } else {
                fputs(summary, stderr)
            }
        case .plain:
            for note in report.notes {
                fputs(note + "\n", stderr)
            }
            print(report.plainOutput, terminator: "")
        case .json:
            if let error = report.error {
                fputs(ServerStarter.printableLines(error) + "\n", stderr)
            }
            print(report.encodedJSON())
        }
        fflush(stdout)
    }

    /// A stop during the collection wins over what it returned, including an
    /// error that the stop itself may have caused.
    static func collectionFailure(_ collected: Result<ReviewChanges, Error>, stop: ReviewStop?) -> ReviewFailure? {
        if let stop {
            return stop.failure
        }
        guard case let .failure(error) = collected else { return nil }
        let message = (error as? ReviewGitError)?.message ?? error.localizedDescription
        return .init(reason: "git_error", message: message)
    }

    private static func review(
        _ options: ReviewOptions, session: inout LiveReviewSession
    ) async -> (ReviewReport, turns: Int) {
        let repl = session.repl
        var report = ReviewReport(reason: "completed")
        report.targets = await repl.reviewTargets
        func stop(_ failure: ReviewFailure) -> (ReviewReport, turns: Int) {
            report.reason = failure.reason
            report.error = failure.message
            return (report, 0)
        }
        if let failure = await repl.reviewTargetFailure {
            return stop(failure)
        }

        let git = ReviewGit(cwd: FileManager.default.currentDirectoryPath)
        let collected = Result { try git.changes(base: options.base, uncommitted: options.uncommitted) }
        let stopRequested = await repl.reviewStop
        if let failure = collectionFailure(collected, stop: stopRequested) {
            return stop(failure)
        }
        guard case let .success(changes) = collected else { return (report, 0) }
        report.base = changes.base
        report.head = changes.head
        report.files = changes.files.count
        report.skipped = changes.skipped
        if changes.dirty {
            await repl.reviewNote("Uncommitted changes are not included (use --uncommitted to review them)")
        }
        let limits = ReviewLimits()
        let parts = ReviewSplitter.split(changes.files, limit: limits.partBytes)
        report.parts = parts.count
        if parts.isEmpty {
            report.reason = changes.skipped.isEmpty ? "no_changes" : "nothing_to_review"
            return (report, 0)
        }
        if options.format == .pretty {
            await repl.reviewNote(
                "Reviewing \(changes.files.count) file(s) in \(parts.count) part(s)"
            )
        }

        let label = changes.base.map { "Review \($0)...\(changes.head)" } ?? "Review uncommitted changes"
        var runner = ReviewRunner(
            job: .init(
                parts: parts, fileList: ReviewPrompt.fileList(changes.files), label: label,
                base: changes.base, revisions: changes.revisions, dirty: changes.dirty
            ),
            limits: limits,
            waitTimeoutSeconds: options.waitTimeoutSeconds
        )
        let result = await runner.run(&session)
        report.reason = result.reason
        report.error = result.failure?.message
        report.findings = ReviewFinding.sorted(result.findings)
        report.unparsed = result.unparsed
        report.incompleteParts = result.incompleteParts
        report.acrossFilesIncomplete = result.acrossFilesIncomplete ? true : nil
        report.elapsedMs = await repl.reviewElapsedMs
        return (report, result.turns)
    }
}
