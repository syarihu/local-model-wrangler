import Foundation

/// The instruction files found directly under each target's root, as they were
/// when the session first read them.
public struct ProjectInstructions: Sendable, Equatable {
    public struct File: Sendable, Equatable {
        /// File names with this content in the target. The first one is shown.
        public var names: [String]
        /// Equal for files that are the same, also across targets. nil when
        /// there is no content to compare.
        public var contentID: Int?
        public var content: String?
        /// Says what was left out, if anything was.
        public var note: String?
        /// Last line shown in full; `Int.max` when the whole file is shown.
        public var lastShownLine: Int

        public init(names: [String], contentID: Int?, content: String?, note: String?, lastShownLine: Int) {
            self.names = names
            self.contentID = contentID
            self.content = content
            self.note = note
            self.lastShownLine = lastShownLine
        }
    }

    public struct Entry: Sendable, Equatable {
        public var targetID: UUID
        public var files: [File]

        public init(targetID: UUID, files: [File]) {
            self.targetID = targetID
            self.files = files
        }
    }

    public var entries: [Entry]

    public init(entries: [Entry] = []) {
        self.entries = entries
    }
}

/// What the system prompt and the tool list are built from for a whole session,
/// so that later changes on disk cannot change bytes already sent.
public struct PromptSnapshot: Sendable, Equatable {
    public var instructions: ProjectInstructions
    /// Targets that had code index chunks.
    public var indexedTargetIDs: Set<UUID>

    public init(instructions: ProjectInstructions, indexedTargetIDs: Set<UUID>) {
        self.instructions = instructions
        self.indexedTargetIDs = indexedTargetIDs
    }
}
