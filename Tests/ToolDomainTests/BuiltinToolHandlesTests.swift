import Foundation
import Testing
@testable import ToolDomain

/// `BuiltinToolProvider.handles(_:)` (app target) answers from a `Set<String>` built
/// by flattening `toolTypes.flatMap { $0.tools.map(\.name) }`, instead of asking each
/// type's `handles(_:)`. That substitution is only valid while every builtin tool type
/// agrees that "handles this name" == "this name is in `tools`".
///
/// These tests pin that invariant for the types that live in `ToolDomain`. If someone
/// adds a `handles(_:)` override here that matches a name outside `tools` (a prefix
/// match, an alias), this fails and the provider's cache has to be revisited.
@Suite("BuiltinTool handles/tools invariant")
struct BuiltinToolHandlesTests {
    private static let toolTypes: [any BuiltinTool.Type] = [
        BuiltinDatetimeTool.self,
        BuiltinShellTools.self,
        BuiltinFileTools.self,
        BuiltinGitTools.self,
        BuiltinGitHubTools.self,
        BuiltinCommandTools.self
    ]

    @Test("handles(_:) is true exactly for the names in tools")
    func handlesMatchesToolNames() {
        let allNames = Set(Self.toolTypes.flatMap { $0.tools.map(\.name) })
        #expect(!allNames.isEmpty)

        for type in Self.toolTypes {
            let own = Set(type.tools.map(\.name))
            for name in allNames {
                let claimed = type.handles(name)
                #expect(claimed == own.contains(name), "handles(\(name)) disagrees with tools for \(type)")
            }
        }
    }

    @Test("handles(_:) rejects names no builtin tool declares")
    func handlesRejectsUnknownNames() {
        let allNames = Set(Self.toolTypes.flatMap { $0.tools.map(\.name) })
        let unknown = ["", "semantic_search_", "Read ", "definitely_not_a_tool", "gi"]
        for name in unknown {
            #expect(!allNames.contains(name))
            for type in Self.toolTypes {
                let claimed = type.handles(name)
                #expect(!claimed, "\(type) claimed to handle '\(name)'")
            }
        }
    }
}
