import Foundation
import Testing
@testable import ToolDomain

@Suite("BuiltinDatetimeTool Tests")
struct BuiltinDatetimeToolTests {
    @Test("Metadata and properties")
    func metadata() {
        let toolNames = BuiltinDatetimeTool.tools.map(\.name)
        #expect(toolNames.contains("current_datetime"))
        #expect(BuiltinDatetimeTool.handles("current_datetime"))
        #expect(!BuiltinDatetimeTool.handles("unknown"))

        #expect(BuiltinDatetimeTool.minimumSessionMode(for: "current_datetime") == .explore)
        #expect(!BuiltinDatetimeTool.isMutating(name: "current_datetime"))
        #expect(!BuiltinDatetimeTool.isSerial(name: "current_datetime"))
        #expect(!BuiltinDatetimeTool.needsApproval(name: "current_datetime"))
    }

    @Test("Deterministic datetime formatting")
    func deterministicOutput() throws {
        // 2026-09-09 12:00:00 UTC (Wednesday)
        let date = Date(timeIntervalSince1970: 1_788_955_200)
        let timeZone = try #require(TimeZone(identifier: "UTC"))

        let output = BuiltinDatetimeTool.currentDatetimeOutput(now: date, timeZone: timeZone)
        #expect(output.contains("2026-09-09T12:00:00Z"))
        #expect(output.contains("Wednesday"))
        #expect(output.contains("GMT"))
    }

    @Test("callTool produces non-empty output")
    func callToolProducesOutput() async {
        let output = await BuiltinDatetimeTool.callTool(name: "current_datetime", arguments: [:])
        #expect(!output.isEmpty)
        #expect(output.contains("T"))
    }
}
