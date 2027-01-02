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

    @Test("Server start messages round trip")
    func serverStartMessages() throws {
        guard case let .ensureServer(request) = try roundTrip(
            CLIClientMessage.ensureServer(.init(startIfStopped: true))
        ) else { Issue.record("wrong kind"); return }
        #expect(request.startIfStopped)

        guard case let .helloOK(hello) = try roundTrip(CLIServerMessage.helloOK(.init(
            protocolVersion: 1, serverRunning: false, modelName: "m", serverStatus: "starting"
        ))) else { Issue.record("wrong kind"); return }
        #expect(hello.serverStatus == "starting")
    }

    @Test("A user message keeps its display text, and may have none")
    func displayText() throws {
        let id = UUID()
        guard case let .userMessage(message) = try roundTrip(
            CLIClientMessage.userMessage(.init(sessionId: id, text: "long", displayText: "short"))
        ) else { Issue.record("wrong kind"); return }
        #expect(message.displayText == "short")

        let payload = #"{"session_id":""# + id.uuidString + #"","text":"hi"}"#
        let frame = #"{"payload":"# + payload + #","type":"user_message","v":1}"#
        guard case let .userMessage(legacy) = try LMWProtocol.decoder().decode(
            CLIClientMessage.self,
            from: Data(frame.utf8)
        ) else { Issue.record("wrong kind"); return }
        #expect(legacy.displayText == nil)
        #expect(legacy.text == "hi")
    }

    @Test("A hello_ok without server_status decodes")
    func legacyHelloOK() throws {
        let payload = #"{"model_name":"m","protocol_version":1,"server_running":false}"#
        let frame = #"{"payload":"# + payload + #","type":"hello_ok","v":1}"#
        guard case let .helloOK(hello) = try LMWProtocol.decoder().decode(
            CLIServerMessage.self,
            from: Data(frame.utf8)
        ) else { Issue.record("wrong kind"); return }
        #expect(hello.serverStatus == nil)
        #expect(!hello.serverRunning)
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
