import Foundation

/// Claude Code 互換のスラッシュコマンド (~/.claude/commands/, <repo>/.claude/commands/) を
/// 読み込んで、チャット入力欄の `/` autocomplete から発射できるようにする。
///
/// frontmatter (`---` で囲まれた YAML 風メタ) と本文を分けてパースし、本文の
/// `$ARGUMENTS` / `$1`〜`$9` を実行時引数で置換する。
@MainActor
final class SlashCommandService: ObservableObject {
    static let shared = SlashCommandService()

    @Published private(set) var globalCommands: [SlashCommand] = [] {
        didSet { mergeCache.removeAll(keepingCapacity: true) }
    }

    @Published private(set) var projectCommands: [UUID: [SlashCommand]] = [:] {
        didSet { mergeCache.removeAll(keepingCapacity: true) }
    }

    /// `commands(forTargetIDs:)` のメモ化テーブル。入力 1 文字ごとに
    /// `currentSlashSuggestions` から呼ばれて project + global のマージ + ソートを
    /// 繰り返すのを抑える。global / project の更新時にだけクリアすればよい。
    private var mergeCache: [Set<UUID>: [SlashCommand]] = [:]

    private let fm = FileManager.default

    init() {
        reloadGlobal()
    }

    // MARK: - Public API

    /// `~/.claude/commands` 配下を走査して `globalCommands` を更新する。FS 走査・
    /// Markdown 読込・frontmatter parse は detached task で行い、結果配列だけを
    /// MainActor で反映する。`onAppear` から呼ばれた時に UI スレッドが
    /// ブロックされないようにするため。
    func reloadGlobal() {
        let dir = globalCommandsDirectory
        Task { [weak self] in
            let scanned = await Task.detached(priority: .userInitiated) {
                Self.scan(directory: dir, scope: .global)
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
                Self.scan(directory: dir, scope: scope)
            }.value
            self?.projectCommands[targetID] = scanned
        }
    }

    func reloadAllProjects(targets: [ExplorationTarget]) {
        // 親 View からは「いま選択されてる targets」がそのまま渡されるので、
        // detached 側へは値型のスナップショットを移送して同期しない設計にする。
        let snapshots = targets.map { target -> (UUID, URL, SlashCommand.Scope) in
            let root = URL(fileURLWithPath: PathResolver.expandTilde(target.path))
            return (target.id, root.appendingPathComponent(".claude/commands"), .project(target.id))
        }
        Task { [weak self] in
            let next = await Task.detached(priority: .userInitiated) {
                var result: [UUID: [SlashCommand]] = [:]
                for (id, dir, scope) in snapshots {
                    result[id] = Self.scan(directory: dir, scope: scope)
                }
                return result
            }.value
            self?.projectCommands = next
        }
    }

    /// セッションの選択対象に紐づくコマンド一覧 (project が同名 global を上書き)。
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

    /// クエリ (`/` を除いた残り) にマッチするコマンドを返す。前方一致を優先。
    func match(query: String, targetIDs: [UUID], limit: Int = 8) -> [SlashCommand] {
        let all = commands(forTargetIDs: targetIDs)
        let needle = query.lowercased()
        if needle.isEmpty {
            return Array(all.prefix(limit))
        }
        let prefix = all.filter { $0.slashName.lowercased().hasPrefix(needle) }
        let contained = all.filter { cmd in
            let name = cmd.slashName.lowercased()
            let desc = cmd.description?.lowercased() ?? ""
            return !name.hasPrefix(needle) && (name.contains(needle) || desc.contains(needle))
        }
        return Array((prefix + contained).prefix(limit))
    }

    /// `$ARGUMENTS` / `$1`〜`$9` を引数で置換した本文を返す。
    func expand(_ command: SlashCommand, arguments: String) -> String {
        var body = command.body
        body = body.replacingOccurrences(of: "$ARGUMENTS", with: arguments)
        let tokens = tokenize(arguments)
        for (idx, token) in tokens.enumerated() where idx < 9 {
            body = body.replacingOccurrences(of: "$\(idx + 1)", with: token)
        }
        return body
    }

    /// 本文中の `!`bash`` 形式のシェル展開を実行結果で置換する。Claude Code 互換の
    /// プロンプト前処理 (引数置換の後に走るので $ARGUMENTS 等は既に展開済み)。
    /// 作業ディレクトリは command の出所に応じて切り替える: project スコープなら
    /// その target のパス、global なら現在のホーム。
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

    /// nonisolated にして detached task からも呼べるようにする。FileManager / 文字列
    /// パースしか触らないので isolation を持たせる必要がない。
    nonisolated private static func scan(directory: URL, scope: SlashCommand.Scope) -> [SlashCommand] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        // ~/.claude/commands が dotfiles 系の symlink 先になってるケースが多いので
        // 走査前に解決しないと enumerator が中身を返さない。
        let resolved = directory.resolvingSymlinksInPath()
        guard let enumerator = fm.enumerator(
            at: resolved,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var commands: [SlashCommand] = []
        while let url = enumerator.nextObject() as? URL {
            guard url.pathExtension.lowercased() == "md" else { continue }
            let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
            guard isFile else { continue }
            if let cmd = parseCommand(at: url, base: resolved, scope: scope) {
                commands.append(cmd)
            }
        }
        return commands
    }

    nonisolated private static func parseCommand(at url: URL, base: URL, scope: SlashCommand.Scope) -> SlashCommand? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let (frontmatter, body) = Self.splitFrontmatter(raw)
        let meta = Self.parseFrontmatter(frontmatter)

        let baseName = url.deletingPathExtension().lastPathComponent
        let parentDir = url.deletingLastPathComponent()
        let basePath = base.standardizedFileURL.path
        let parentPath = parentDir.standardizedFileURL.path
        var namespace: String?
        if parentPath != basePath, parentPath.hasPrefix(basePath) {
            let trimmed = String(parentPath.dropFirst(basePath.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !trimmed.isEmpty {
                namespace = trimmed.replacingOccurrences(of: "/", with: ":")
            }
        }

        return SlashCommand(
            name: baseName,
            namespace: namespace,
            scope: scope,
            description: meta["description"],
            argumentHint: meta["argument-hint"],
            allowedTools: meta["allowed-tools"]?
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty } ?? [],
            body: body,
            sourcePath: url.path
        )
    }

    // MARK: - Parsing helpers

    /// `---` 〜 `---` の frontmatter を本文と分離する。frontmatter が無ければ
    /// `("", whole)` を返す。
    nonisolated private static func splitFrontmatter(_ text: String) -> (String, String) {
        let trimmed = text.hasPrefix("\n") ? String(text.drop { $0 == "\n" }) : text
        guard trimmed.hasPrefix("---") else { return ("", text) }
        let afterFirst = trimmed.dropFirst(3)
        // 改行直後にメタが始まる前提
        let postNewline: Substring
        if afterFirst.hasPrefix("\r\n") {
            postNewline = afterFirst.dropFirst(2)
        } else if afterFirst.hasPrefix("\n") {
            postNewline = afterFirst.dropFirst()
        } else {
            return ("", text)
        }
        guard let endRange = postNewline.range(of: "\n---") else { return ("", text) }
        let frontmatter = String(postNewline[..<endRange.lowerBound])
        var rest = postNewline[endRange.upperBound...]
        // 直後の改行を吸収
        if rest.hasPrefix("\r\n") {
            rest = rest.dropFirst(2)
        } else if rest.hasPrefix("\n") {
            rest = rest.dropFirst()
        }
        return (frontmatter, String(rest))
    }

    /// シンプルな `key: value` 行をパースする。フル YAML ではなく、Claude Code の
    /// frontmatter で実際に使われる平坦なキーだけ拾う。値の前後クォートは外す。
    nonisolated private static func parseFrontmatter(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let str = String(line)
            guard let colonIdx = str.firstIndex(of: ":") else { continue }
            let key = str[..<colonIdx].trimmingCharacters(in: .whitespaces)
            var value = String(str[str.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            } else if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    /// シェル風に簡易トークナイズ ("..." と '...' は1トークン)。
    private func tokenize(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quoting: Character?
        for char in input {
            if let quote = quoting {
                if char == quote {
                    quoting = nil
                } else {
                    current.append(char)
                }
                continue
            }
            if char == "\"" || char == "'" {
                quoting = char
                continue
            }
            if char.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(char)
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }
}

// MARK: - Model

struct SlashCommand: Identifiable, Hashable {
    let name: String
    let namespace: String?
    let scope: Scope
    let description: String?
    let argumentHint: String?
    let allowedTools: [String]
    let body: String
    let sourcePath: String

    enum Scope: Hashable {
        case global
        case project(UUID)
    }

    var id: String {
        "\(scopeKey):\(slashName)"
    }

    var slashName: String {
        if let ns = namespace { return "\(ns):\(name)" }
        return name
    }

    var scopeLabel: String {
        switch scope {
        case .global: return "global"
        case .project: return "project"
        }
    }

    private var scopeKey: String {
        switch scope {
        case .global: return "global"
        case let .project(id): return "project:\(id.uuidString)"
        }
    }
}
