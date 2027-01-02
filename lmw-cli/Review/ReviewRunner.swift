import Foundation

/// Why the user or the clock ended the review.
enum ReviewStop: String {
    case cancelled
    case timeout

    var failure: ReviewFailure {
        let message = self == .timeout ? "The review timed out" : "The review was cancelled"
        return .init(reason: rawValue, message: message)
    }
}

struct ReviewFailure: Equatable {
    /// `reason` in `--format json`.
    var reason: String
    var message: String
}

/// How a turn ended, with what it said since the prompt was sent.
struct ReviewTurn {
    enum Outcome: Equatable {
        case completed
        /// Stopped at the tool-round limit; `continue_turn` resumes it.
        case roundLimit
        /// Another turn is running in the app, so this one never started.
        case busy
        case failed(ReviewFailure)
    }

    var outcome: Outcome
    var messages: [String] = []
    var toolResultBytes = 0
    var contextUsed: Int?
    var contextMax: Int?
}

/// What a review needs from the chat session.
protocol ReviewSession {
    mutating func send(prompt: String, label: String) async -> ReviewTurn
    mutating func continueTurn() async -> ReviewTurn
    mutating func startNewSession() async -> ReviewFailure?
    func stopReason() async -> ReviewStop?
    mutating func sleep(seconds: Double) async
    func note(_ text: String) async
}

struct ReviewLimits {
    var partBytes = 16 * 1024
    /// Prompts and tool results that one session takes before a new one starts.
    var sessionBytes = 64 * 1024
    var contextRatio = 0.6
    var continuationsPerPart = 2
}

struct ReviewJob {
    var parts: [String]
    var fileList: String
    var label: String
    /// nil for uncommitted changes.
    var base: String?
    /// The arguments of `git diff` that show the changes.
    var revisions = ["HEAD"]
    var dirty = false
}

struct ReviewRunResult {
    var findings: [ReviewFinding] = []
    var unparsed: [String] = []
    var incompleteParts: [Int] = []
    var acrossFilesIncomplete = false
    /// Why the review stopped before its last turn.
    var failure: ReviewFailure?
    var turns = 0

    var reason: String {
        if let failure { return failure.reason }
        return incompleteParts.isEmpty && !acrossFilesIncomplete ? "completed" : "incomplete"
    }
}

/// Runs the turns of a review one after another: a turn per part, then one for
/// problems across files when there are several parts.
struct ReviewRunner {
    var job: ReviewJob
    var limits = ReviewLimits()
    var waitTimeoutSeconds = 0

    private var result = ReviewRunResult()
    private var sentBytes = 0
    private var toolBytes = 0
    private var contextUsed: Int?
    private var contextMax: Int?
    /// Findings of sessions that have since been replaced.
    private var earlierFindings: [ReviewFinding] = []
    private var sentParts = 0
    /// Leading parts that the current session has not seen.
    private var unseenParts = 0

    init(job: ReviewJob, limits: ReviewLimits = .init(), waitTimeoutSeconds: Int = 0) {
        self.job = job
        self.limits = limits
        self.waitTimeoutSeconds = waitTimeoutSeconds
    }

    mutating func run(_ session: inout some ReviewSession) async -> ReviewRunResult {
        // A copy for the prompt closures, which cannot read `self` while a turn changes it.
        let job = job
        let count = job.parts.count
        for (offset, part) in job.parts.enumerated() {
            let label = count > 1 ? "\(job.label) (\(offset + 1)/\(count))" : job.label
            let reply = await turn(&session, label: label) { context in
                ReviewPrompt.part(part, index: offset + 1, count: count, job: job, context: context)
            }
            sentParts += 1
            if reply?.isComplete != true {
                result.incompleteParts.append(offset + 1)
            }
            if result.failure != nil {
                result.incompleteParts += Array(stride(from: offset + 2, through: count, by: 1))
                result.acrossFilesIncomplete = count > 1
                return result
            }
        }
        if count > 1 {
            let reply = await turn(&session, label: "\(job.label) (across files)") { context in
                ReviewPrompt.acrossFiles(job: job, context: context)
            }
            result.acrossFilesIncomplete = reply?.isComplete != true
        }
        result.findings = ReviewFinding.sorted(result.findings)
        return result
    }

    /// One prompt and its continuations. nil when there is no reply to trust;
    /// `result.failure` is set when the review cannot go on.
    private mutating func turn(
        _ session: inout some ReviewSession, label: String, prompt: (ReviewPrompt.Context) -> String
    ) async -> ReviewReply? {
        if await stopped(&session) { return nil }
        var text = prompt(context(firstInSession: sentBytes == 0))
        if shouldRotate(nextBytes: text.utf8.count) {
            if let failure = await session.startNewSession() {
                await fail(&session, failure)
                return nil
            }
            sentBytes = 0
            toolBytes = 0
            contextUsed = nil
            contextMax = nil
            earlierFindings = ReviewFinding.sorted(result.findings)
            unseenParts = sentParts
            text = prompt(context(firstInSession: true))
            if await stopped(&session) { return nil }
        }

        var turn = await attempt(&session) { await $0.send(prompt: text, label: label) }
        var continuations = 0
        while turn.outcome == .roundLimit, continuations < limits.continuationsPerPart {
            if await session.stopReason() != nil { break }
            continuations += 1
            await session.note("Reached the tool-round limit — continuing (\(continuations)/\(limits.continuationsPerPart))")
            turn = await attempt(&session) { await $0.continueTurn() }
        }

        if turn.outcome != .busy {
            result.turns += 1
            sentBytes += text.utf8.count
            toolBytes += turn.toolResultBytes
            contextUsed = turn.contextUsed
            contextMax = turn.contextMax
        }
        let reply = ReviewReply(messages: turn.messages)
        result.findings += reply.findings
        result.unparsed += reply.unparsed

        switch turn.outcome {
        case .completed:
            return reply
        case .roundLimit:
            await _ = stopped(&session)
            return nil
        case .busy:
            await fail(&session, .init(reason: "busy", message: "Another turn is running in the app"))
            return nil
        case var .failed(failure):
            if failure.reason == "error" {
                failure.message += ". The part may not fit in the model's context"
                failure.message += turn.contextMax.map { " (\($0) tokens)" } ?? ""
            }
            await fail(&session, failure)
            // The reply arrived in full before the turn was stopped.
            return reply.isComplete && failure.reason == "cancelled" ? reply : nil
        }
    }

    private func context(firstInSession: Bool) -> ReviewPrompt.Context {
        .init(firstInSession: firstInSession, unseenParts: unseenParts, earlier: earlierFindings)
    }

    /// Runs `request` until the app is free for it or the wait runs out.
    private func attempt<Session: ReviewSession>(
        _ session: inout Session, _ request: (inout Session) async -> ReviewTurn
    ) async -> ReviewTurn {
        var waited = 0.0
        var tries = 0
        while true {
            let turn = await request(&session)
            guard turn.outcome == .busy, waited < Double(waitTimeoutSeconds) else { return turn }
            tries += 1
            let delay = min(Double(waitTimeoutSeconds) - waited, min(5, Double(tries + 1)))
            await session.note(String(format: "Another turn is running in the app — waiting %.0fs", delay))
            // Short slices, so that Ctrl+C does not have to wait.
            var left = delay
            while left > 0 {
                if await session.stopReason() != nil { return turn }
                await session.sleep(seconds: min(left, 0.25))
                left -= 0.25
            }
            waited += delay
        }
    }

    /// A stop by the user or the clock takes precedence over how the turn failed.
    private mutating func fail(_ session: inout some ReviewSession, _ failure: ReviewFailure) async {
        if await !stopped(&session) {
            result.failure = failure
        }
    }

    private mutating func stopped(_ session: inout some ReviewSession) async -> Bool {
        guard let stop = await session.stopReason() else { return false }
        result.failure = stop.failure
        return true
    }

    /// A session that nothing was sent to is never replaced, so one oversized
    /// prompt cannot start sessions forever.
    private func shouldRotate(nextBytes: Int) -> Bool {
        guard sentBytes > 0 else { return false }
        if sentBytes + toolBytes + nextBytes > limits.sessionBytes {
            return true
        }
        guard let contextMax, let contextUsed else { return false }
        // About 3 bytes to a token.
        return Double(contextUsed + nextBytes / 3) > Double(contextMax) * limits.contextRatio
    }
}
