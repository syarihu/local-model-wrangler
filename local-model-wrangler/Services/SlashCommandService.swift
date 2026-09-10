import ChatCore
import Foundation
import Model

/// Loads Claude Code-compatible slash commands (~/.claude/commands/,
/// <repo>/.claude/commands/) so they can be fired from the chat input's `/`
/// autocomplete.
@MainActor
final class SlashCommandService: ObservableObject {
    static let shared = SlashCommandService()

    @Published private(set) var globalCommands: [SlashCommand] = [] {
        didSet { mergeCache.removeAll(keepingCapacity: true) }
    }

    @Published private(set) var projectCommands: [UUID: [SlashCommand]] = [:] {
        didSet { mergeCache.removeAll(keepingCapacity: true) }
    }

    /// Memoization table for `commands(forTargetIDs:)`. Avoids repeating the
    /// project + global merge + sort that `currentSlashSuggestions` triggers on
    /// every input character. Only needs clearing when global / project updates.
    private var mergeCache: [Set<UUID>: [SlashCommand]] = [:]

    private let fm = FileManager.default

    init() {
        reloadGlobal()
    }

    // MARK: - Public API

    /// Scans under `~/.claude/commands` and updates `globalCommands`.
    func reloadGlobal() {
        let dir = globalCommandsDirectory
        Task { [weak self] in
            let scanned = await Task.detached(priority: .userInitiated) {
                SlashCommandParser.scan(directory: dir, scope: .global)
            }.value
            self?.globalCommands = scanned
        }
    }

    func reloadProject(target: ExplorationTarget) {
        let root = URL(fileURLWithPath: PathResolver.expandTilde(target.path))
        let dir = root.appendingPathComponent(".claude/commands")
        let scope = SlashCommand.Scope.project(target.id)
        let targetID = target.id
        Task { [weak self] in
            let scanned = await Task.detached(priority: .userInitiated) {
                SlashCommandParser.scan(directory: dir, scope: scope)
            }.value
            self?.projectCommands[targetID] = scanned
        }
    }

    func reloadAllProjects(targets: [ExplorationTarget]) {
        let snapshots = targets.map { target -> (UUID, URL, SlashCommand.Scope) in
            let root = URL(fileURLWithPath: PathResolver.expandTilde(target.path))
            return (target.id, root.appendingPathComponent(".claude/commands"), .project(target.id))
        }
        Task { [weak self] in
            let next = await Task.detached(priority: .userInitiated) {
                var result: [UUID: [SlashCommand]] = [:]
                for (id, dir, scope) in snapshots {
                    result[id] = SlashCommandParser.scan(directory: dir, scope: scope)
                }
                return result
            }.value
            self?.projectCommands = next
        }
    }

    /// The command list tied to the session's selected targets (a project
    /// command overrides a same-named global one).
    func commands(forTargetIDs targetIDs: [UUID]) -> [SlashCommand] {
        let key = Set(targetIDs)
        if let cached = mergeCache[key] {
            return cached
        }
        var seen: Set<String> = []
        var result: [SlashCommand] = []
        for tid in targetIDs {
            for cmd in projectCommands[tid] ?? [] where !seen.contains(cmd.slashName) {
                seen.insert(cmd.slashName)
                result.append(cmd)
            }
        }
        for cmd in globalCommands where !seen.contains(cmd.slashName) {
            seen.insert(cmd.slashName)
            result.append(cmd)
        }
        result.sort { $0.slashName < $1.slashName }
        mergeCache[key] = result
        return result
    }

    /// Returns commands matching the query (the remainder after `/`). Prefers prefix matches.
    func match(query: String, targetIDs: [UUID], limit: Int = 8) -> [SlashCommand] {
        let all = commands(forTargetIDs: targetIDs)
        return SlashCommandParser.match(commands: all, query: query, limit: limit)
    }

    /// Returns the body with `$ARGUMENTS` / `$1`–`$9` substituted by arguments.
    func expand(_ command: SlashCommand, arguments: String) -> String {
        SlashCommandParser.expand(command, arguments: arguments)
    }

    /// Replaces `!`bash``-style shell expansions in the body with their command output.
    func expandShellSubstitutions(
        in body: String,
        targets: [ExplorationTarget],
        scope: SlashCommand.Scope
    ) async -> String {
        let pattern = "!`([^`]+)`"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return body }
        let nsBody = body as NSString
        let matches = regex.matches(in: body, range: NSRange(location: 0, length: nsBody.length))
        if matches.isEmpty { return body }

        let cwd = workingDirectory(for: scope, targets: targets)

        var pieces: [String] = []
        var cursor = 0
        for match in matches {
            let matchRange = match.range
            if matchRange.location > cursor {
                let head = NSRange(location: cursor, length: matchRange.location - cursor)
                pieces.append(nsBody.substring(with: head))
            }
            let cmd = nsBody.substring(with: match.range(at: 1))
            let output = await Self.runShell(cmd, cwd: cwd)
            pieces.append(output)
            cursor = matchRange.location + matchRange.length
        }
        if cursor < nsBody.length {
            pieces.append(nsBody.substring(from: cursor))
        }
        return pieces.joined()
    }

    private func workingDirectory(for scope: SlashCommand.Scope, targets: [ExplorationTarget]) -> String {
        switch scope {
        case .global:
            return fm.homeDirectoryForCurrentUser.path
        case let .project(targetID):
            if let target = targets.first(where: { $0.id == targetID }) {
                return PathResolver.expandTilde(target.path)
            }
            return fm.homeDirectoryForCurrentUser.path
        }
    }

    private static func runShell(_ command: String, cwd: String) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/bash")
                proc.arguments = ["-lc", command]
                proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
                let stdout = Pipe()
                let stderr = Pipe()
                proc.standardOutput = stdout
                proc.standardError = stderr
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let outData = stdout.fileHandleForReading.readDataToEndOfFile()
                    let errData = stderr.fileHandleForReading.readDataToEndOfFile()
                    let outText = String(data: outData, encoding: .utf8) ?? ""
                    let errText = String(data: errData, encoding: .utf8) ?? ""
                    let combined = outText.isEmpty ? errText : outText
                    continuation.resume(returning: combined.trimmingCharacters(in: .whitespacesAndNewlines))
                } catch {
                    continuation.resume(returning: "[shell error: \(error.localizedDescription)]")
                }
            }
        }
    }

    // MARK: - Discovery

    private var globalCommandsDirectory: URL {
        fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/commands")
    }
}
