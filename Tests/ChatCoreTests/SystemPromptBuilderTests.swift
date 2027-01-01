@testable import ChatCore
import CryptoKit
import Foundation
import Model
import Testing

private let targets = [
    ExplorationTarget(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!, name: "app", path: "/src/app"),
    ExplorationTarget(id: UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!, name: "lib", path: "/src/lib")
]

private let date = Calendar.current.date(from: DateComponents(year: 2026, month: 1, day: 15, hour: 12))!

@Suite("SystemPromptBuilder")
struct SystemPromptBuilderTests {
    /// Digest of every mode, git availability and target combination.
    @Test("Default output does not change")
    func golden() {
        var all = ""
        for list in [targets, []] {
            for mode in SessionMode.allCases {
                for git in [true, false] {
                    all += SystemPromptBuilder.systemPrompt(for: list, mode: mode, date: date, gitAvailable: git)
                    all += "\n=====\n"
                }
            }
        }
        let digest = SHA256.hash(data: Data(all.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(all.utf8.count == 29678)
        #expect(digest == "d04d3a6a3f4addc305593b9d18ed9e7f249e3c98813dca7fa08132423df79e59")
    }

    private func prompt(
        indexed: Set<UUID>?,
        instructions: String? = nil,
        mode: SessionMode = .explore
    ) -> String {
        SystemPromptBuilder.systemPrompt(
            for: targets,
            mode: mode,
            date: date,
            projectInstructions: instructions,
            indexedTargetIDs: indexed
        )
    }

    @Test("All targets indexed keeps the default text")
    func allIndexed() {
        for mode in SessionMode.allCases {
            let all = prompt(indexed: Set(targets.map(\.id)), mode: mode)
            #expect(Data(all.utf8) == Data(prompt(indexed: nil, mode: mode).utf8))
        }
    }

    @Test("No target indexed steers away from semantic_search")
    func noneIndexed() {
        let text = prompt(indexed: [])
        #expect(text.contains("`semantic_search` is not available in this session"))
        #expect(!text.contains("call `semantic_search` FIRST"))
        #expect(!text.contains("semantic_search (when indexed)"))
        #expect(!text.contains("\n4. "))
        #expect(text.contains("first narrow the target with `grep` or `search_files`."))
    }

    @Test("Some targets indexed names them")
    func someIndexed() {
        let text = prompt(indexed: [targets[1].id])
        #expect(text.contains("call `semantic_search` FIRST"))
        #expect(text.contains("`semantic_search` covers only these targets: lib. Use `grep` for the others."))
    }

    @Test("Project instructions sit between the tool rules and the reply rule")
    func instructionsPlacement() throws {
        let text = prompt(indexed: nil, instructions: "PROJECT INSTRUCTIONS:\nbody")
        let rules = try #require(text.range(of: "TOOL SELECTION RULES"))
        let section = try #require(text.range(of: "PROJECT INSTRUCTIONS:\nbody"))
        let reply = try #require(text.range(of: "Reply to the user concisely"))
        let today = try #require(text.range(of: "Today's date"))
        #expect(rules.upperBound < section.lowerBound)
        #expect(section.upperBound < reply.lowerBound)
        #expect(reply.upperBound < today.lowerBound)
    }

    @Test("semantic_search offer", arguments: 0 ..< 64)
    func offer(bits: Int) {
        let flags = (0 ..< 6).map { bits & (1 << $0) != 0 }
        let id = targets[0].id
        let offered = SemanticSearchOffer.isOffered(
            turnTargetIDs: flags[0] ? [id] : [targets[1].id],
            sessionIndexedIDs: flags[1] ? [id] : [],
            liveIndexedIDs: flags[2] ? [id] : [],
            isEnabled: flags[3],
            isServerRunning: flags[4],
            isIndexing: flags[5]
        )
        #expect(offered == (flags[0] && flags[1] && flags[2] && flags[3] && flags[4] && !flags[5]))
    }

    @Test("The target indexed for the session must be the one indexed now")
    func offerNeedsOneTargetInBoth() {
        let offered = SemanticSearchOffer.isOffered(
            turnTargetIDs: targets.map(\.id),
            sessionIndexedIDs: [targets[0].id],
            liveIndexedIDs: [targets[1].id],
            isEnabled: true,
            isServerRunning: true,
            isIndexing: false
        )
        #expect(!offered)
    }
}
