@testable import lmw
import Testing

/// Answers each request with the next scripted turn.
private struct FakeSession: ReviewSession {
    var turns: [ReviewTurn]
    var prompts: [String] = []
    var labels: [String] = []
    var requests: [String] = []
    var slept = 0.0
    var stop: ReviewStop?
    /// Set the stop flag while this request (1-based) runs.
    var stopAt: Int?
    var rotationFailure: ReviewFailure?

    mutating func send(prompt: String, label: String) async -> ReviewTurn {
        prompts.append(prompt)
        labels.append(label)
        return next("send")
    }

    mutating func continueTurn() async -> ReviewTurn {
        next("continue")
    }

    private mutating func next(_ request: String) -> ReviewTurn {
        requests.append(request)
        if requests.count == stopAt {
            stop = .cancelled
        }
        return turns.isEmpty ? clean : turns.removeFirst()
    }

    mutating func startNewSession() async -> ReviewFailure? {
        requests.append("new")
        return rotationFailure
    }

    func stopReason() async -> ReviewStop? {
        stop
    }

    mutating func sleep(seconds: Double) async {
        slept += seconds
    }

    func note(_: String) async {}
}

private let clean = ReviewTurn(outcome: .completed, messages: ["NO FINDINGS\nREVIEW DONE"])

private func found(_ file: String) -> ReviewTurn {
    ReviewTurn(outcome: .completed, messages: ["- [high] \(file):1 — bad\nREVIEW DONE"])
}

@Suite("Review runner")
struct ReviewRunnerTests {
    private func run(
        parts: Int, _ session: inout FakeSession, limits: ReviewLimits = .init(), wait: Int = 0,
        base: String? = "main", revisions: [String] = ["1111", "2222"]
    ) async -> ReviewRunResult {
        var runner = ReviewRunner(
            job: .init(
                parts: (1 ... parts).map { "PART\($0)" }, fileList: "FILES", label: "Review x",
                base: base, revisions: revisions
            ),
            limits: limits,
            waitTimeoutSeconds: wait
        )
        return await runner.run(&session)
    }

    @Test("One part is one turn")
    func onePart() async {
        var session = FakeSession(turns: [found("a")])
        let result = await run(parts: 1, &session)
        #expect(session.requests == ["send"])
        #expect(session.labels == ["Review x"])
        #expect(session.prompts[0].contains("FILES"))
        #expect(result.reason == "completed")
        #expect(result.findings.count == 1)
        #expect(result.turns == 1)
    }

    @Test("Several parts end with a turn across files")
    func severalParts() async {
        var session = FakeSession(turns: [found("a"), clean, clean])
        let result = await run(parts: 2, &session)
        #expect(session.requests == ["send", "send", "send"])
        #expect(session.labels == ["Review x (1/2)", "Review x (2/2)", "Review x (across files)"])
        #expect(!session.prompts[1].contains("FILES"))
        #expect(!session.prompts[2].contains("a:1"))
        #expect(session.prompts[2].contains("All parts have been sent."))
        #expect(result.reason == "completed")
    }

    @Test("Rotation carries earlier findings and never loops")
    func rotation() async {
        var session = FakeSession(turns: [found("a"), found("b"), clean])
        let result = await run(parts: 2, &session, limits: .init(sessionBytes: 1))
        #expect(session.requests == ["send", "new", "send", "new", "send"])
        #expect(session.prompts[1].contains("FILES"))
        #expect(session.prompts[2].contains("FILES"))
        #expect(session.prompts[2].contains("a:1"))
        #expect(session.prompts[2].contains("b:1"))
        #expect(result.reason == "completed")
    }

    @Test("A new session is told which parts it has not seen")
    func unseenParts() async {
        var full = clean
        full.contextUsed = 700
        full.contextMax = 1000
        var session = FakeSession(turns: [clean, full, clean, clean])
        _ = await run(parts: 3, &session)
        #expect(session.requests == ["send", "send", "new", "send", "send"])
        #expect(!session.prompts[0].contains("earlier conversation"))
        #expect(session.prompts[2].contains("Parts 1 to 2 were reviewed in an earlier conversation"))
        #expect(session.prompts[2].contains("git diff 1111 2222 -- <path>"))
        #expect(!session.prompts[2].contains("span several files"))
        #expect(session.prompts[3].contains("Parts 1 to 2 were reviewed"))
        #expect(!session.prompts[3].contains("All parts have been sent"))
    }

    @Test("Uncommitted changes are looked up against one revision")
    func unseenUncommitted() async {
        var session = FakeSession(turns: [])
        _ = await run(parts: 2, &session, limits: .init(sessionBytes: 1), base: nil, revisions: ["1111"])
        #expect(session.prompts[1].contains("Part 1 was reviewed"))
        #expect(session.prompts[1].contains("git diff 1111 -- <path> Untracked files can just be read."))
        #expect(session.prompts[2].contains("Parts 1 to 2 were reviewed"))
    }

    @Test("A marker written before a tool call does not complete the part")
    func intermediateMarker() async {
        let turn = ReviewTurn(outcome: .completed, messages: ["NO FINDINGS\nREVIEW DONE", "Reading the caller."])
        var session = FakeSession(turns: [turn])
        let result = await run(parts: 1, &session)
        #expect(result.incompleteParts == [1])
    }

    @Test("A full context starts a new session")
    func contextRotation() async {
        var full = clean
        full.contextUsed = 700
        full.contextMax = 1000
        var session = FakeSession(turns: [full, clean, clean])
        _ = await run(parts: 2, &session)
        #expect(session.requests == ["send", "new", "send", "send"])
    }

    @Test("A failed rotation stops the review")
    func rotationFailure() async {
        var session = FakeSession(turns: [found("a")], rotationFailure: .init(reason: "no_target", message: "none"))
        let result = await run(parts: 2, &session, limits: .init(sessionBytes: 1))
        #expect(result.reason == "no_target")
        #expect(result.incompleteParts == [2])
        #expect(result.acrossFilesIncomplete)
        #expect(result.findings.count == 1)
    }

    @Test("A part past the round limit is incomplete and the review goes on")
    func roundLimit() async {
        let limit = ReviewTurn(outcome: .roundLimit)
        var session = FakeSession(turns: [limit, limit, limit, clean, clean])
        let result = await run(parts: 2, &session)
        #expect(session.requests == ["send", "continue", "continue", "send", "send"])
        #expect(result.incompleteParts == [1])
        #expect(result.reason == "incomplete")
        #expect(!result.acrossFilesIncomplete)
    }

    @Test("A busy app is waited for, and the same request sent again")
    func busyThenFree() async {
        var session = FakeSession(turns: [ReviewTurn(outcome: .busy), clean])
        let result = await run(parts: 1, &session, wait: 30)
        #expect(session.requests == ["send", "send"])
        #expect(session.prompts[0] == session.prompts[1])
        #expect(session.slept == 2)
        #expect(result.reason == "completed")
    }

    @Test("The wait for a busy app runs out", arguments: [0, 7])
    func busyTimeout(wait: Int) async {
        var session = FakeSession(turns: Array(repeating: ReviewTurn(outcome: .busy), count: 10))
        let result = await run(parts: 1, &session, wait: wait)
        #expect(session.slept == Double(wait))
        #expect(result.reason == "busy")
        #expect(result.incompleteParts == [1])
        #expect(result.turns == 0)
    }

    @Test("A stop between turns keeps the findings so far")
    func stop() async {
        var session = FakeSession(turns: [found("a")], stopAt: 1)
        let result = await run(parts: 3, &session)
        #expect(session.requests == ["send"])
        #expect(result.reason == "cancelled")
        #expect(result.findings.count == 1)
        #expect(result.incompleteParts == [2, 3])
        #expect(result.acrossFilesIncomplete)
    }

    @Test("A stop after the last turn changes nothing")
    func lateStop() async {
        var session = FakeSession(turns: [clean], stopAt: 1)
        let result = await run(parts: 1, &session)
        #expect(result.reason == "completed")
    }

    @Test("A stop during the collection wins over its result")
    func collection() {
        let empty = Result<ReviewChanges, Error>.success(.init(head: "x", files: [], skipped: []))
        let broken = Result<ReviewChanges, Error>.failure(ReviewGitError(message: "killed"))
        #expect(ReviewCommand.collectionFailure(empty, stop: nil) == nil)
        #expect(ReviewCommand.collectionFailure(broken, stop: nil)?.reason == "git_error")
        #expect(ReviewCommand.collectionFailure(empty, stop: .timeout)?.reason == "timeout")
        #expect(ReviewCommand.collectionFailure(broken, stop: .cancelled)?.reason == "cancelled")
    }

    @Test("A turn that ends in an error stops the review")
    func error() async {
        var failed = ReviewTurn(outcome: .failed(.init(reason: "error", message: "The turn failed")))
        failed.contextMax = 4096
        var session = FakeSession(turns: [failed])
        let result = await run(parts: 2, &session)
        #expect(session.requests == ["send"])
        #expect(result.reason == "error")
        #expect(result.failure?.message.contains("4096") == true)
        #expect(result.incompleteParts == [1, 2])
    }

    @Test("A turn cancelled in the app stops the review", arguments: [
        (reply: "Reading the file.", incomplete: [1, 2, 3]),
        (reply: "NO FINDINGS\nREVIEW DONE", incomplete: [2, 3])
    ])
    func cancelledInApp(reply: String, incomplete: [Int]) async {
        let cancelled = ReviewTurn(
            outcome: .failed(.init(reason: "cancelled", message: "The turn ended with cancelled")),
            messages: [reply]
        )
        var session = FakeSession(turns: [cancelled])
        let result = await run(parts: 3, &session)
        #expect(session.requests == ["send"])
        #expect(result.reason == "cancelled")
        #expect(result.incompleteParts == incomplete)
        #expect(result.acrossFilesIncomplete)
    }
}
