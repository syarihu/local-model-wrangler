import Foundation
import Testing
@testable import LMWProtocol

@Suite("LMWProtocol Tests")
struct LMWProtocolTests {
    private func roundTrip<T: Codable>(_ message: T) throws -> T {
        try LMWProtocol.decoder().decode(T.self, from: LMWProtocol.encodeFrame(message))
    }

    @Test("Trust messages round trip")
    func trustMessages() throws {
        guard case let .startSession(start) = try roundTrip(
            CLIClientMessage.startSession(.init(mode: "explore", cwd: "/tmp", trust: "ask"))
        ) else { Issue.record("wrong kind"); return }
        #expect(start.trust == "ask")

        guard case let .trustResponse(response) = try roundTrip(
            CLIClientMessage.trustResponse(.init(trusted: true))
        ) else { Issue.record("wrong kind"); return }
        #expect(response.trusted)

        guard case let .trustRequest(request) = try roundTrip(
            CLIServerMessage.trustRequest(.init(path: "/tmp/app"))
        ) else { Issue.record("wrong kind"); return }
        #expect(request.path == "/tmp/app")

        guard case let .sessionStarted(started) = try roundTrip(CLIServerMessage.sessionStarted(.init(
            sessionId: UUID(), mode: "explore", targets: [], slashCommands: nil, targetNote: "too_broad"
        ))) else { Issue.record("wrong kind"); return }
        #expect(started.targetNote == "too_broad")
    }

    @Test("Frames from peers without the new fields still decode")
    func legacyFrames() throws {
        let start = #"{"payload":{"cwd":"/tmp"},"type":"start_session","v":1}"#
        guard case let .startSession(decoded) = try LMWProtocol.decoder().decode(
            CLIClientMessage.self,
            from: Data(start.utf8)
        ) else { Issue.record("wrong kind"); return }
        #expect(decoded.trust == nil)
        #expect(decoded.mode == nil)

        let payload = #"{"mode":"explore","session_id":"00000000-0000-0000-0000-000000000000","targets":[]}"#
        let started = #"{"payload":"# + payload + #","type":"session_started","v":1}"#
        guard case let .sessionStarted(session) = try LMWProtocol.decoder().decode(
            CLIServerMessage.self,
            from: Data(started.utf8)
        ) else { Issue.record("wrong kind"); return }
        #expect(session.targetNote == nil)
    }
}
