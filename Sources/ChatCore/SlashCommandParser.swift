import Foundation
import Model

/// Pure functions for scanning, parsing, matching, and expanding Claude Code-compatible slash commands.
public enum SlashCommandParser: Sendable {
    /// Separates the `---`…`---` frontmatter from the body. Returns
    /// `("", whole)` if there is no frontmatter.
    public static func splitFrontmatter(_ text: String) -> (String, String) {
        let trimmed = text.hasPrefix("\n") ? String(text.drop { $0 == "\n" }) : text
        guard trimmed.hasPrefix("---") else { return ("", text) }
        let afterFirst = trimmed.dropFirst(3)
        // Assumes the metadata starts right after a newline.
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
        // Absorb the immediately following newline.
        if rest.hasPrefix("\r\n") {
            rest = rest.dropFirst(2)
        } else if rest.hasPrefix("\n") {
            rest = rest.dropFirst()
        }
        return (frontmatter, String(rest))
    }

    /// Parses simple `key: value` lines. Not full YAML — only picks up the flat
    /// keys actually used in Claude Code frontmatter. Strips surrounding quotes
    /// from the value.
    public static func parseFrontmatter(_ text: String) -> [String: String] {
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

    /// Simple shell-like tokenization ("..." and '...' count as one token).
    public static func tokenize(_ input: String) -> [String] {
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

    /// Returns the body with `$ARGUMENTS` / `$1`–`$9` substituted by arguments.
    public static func expand(_ command: SlashCommand, arguments: String) -> String {
        let tokens = tokenize(arguments)
        let pattern = #"\$(ARGUMENTS|[1-9])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return command.body
        }
        let nsString = command.body as NSString
        let matches = regex.matches(in: command.body, range: NSRange(location: 0, length: nsString.length))
        guard !matches.isEmpty else { return command.body }

        var result = ""
        var lastLocation = 0
        for match in matches {
            let prefixRange = NSRange(location: lastLocation, length: match.range.location - lastLocation)
            result += nsString.substring(with: prefixRange)
            let varName = nsString.substring(with: match.range(at: 1))
            if varName == "ARGUMENTS" {
                result += arguments
            } else if let num = Int(varName), num >= 1, num <= 9 {
                let tokenIndex = num - 1
                if tokenIndex < tokens.count {
                    result += tokens[tokenIndex]
                } else {
                    result += nsString.substring(with: match.range)
                }
            }
            lastLocation = match.range.location + match.range.length
        }
        if lastLocation < nsString.length {
            result += nsString.substring(with: NSRange(location: lastLocation, length: nsString.length - lastLocation))
        }
        return result
    }

    /// Scans a directory for markdown slash commands.
    public static func scan(directory: URL, scope: SlashCommand.Scope) -> [SlashCommand] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        // ~/.claude/commands is often a symlink into a dotfiles repo, so the
        // enumerator returns nothing unless we resolve it before scanning.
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

    /// Parses a single markdown slash command file.
    public static func parseCommand(at url: URL, base: URL, scope: SlashCommand.Scope) -> SlashCommand? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let (frontmatter, body) = splitFrontmatter(raw)
        let meta = parseFrontmatter(frontmatter)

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

    /// Returns commands matching the query (the remainder after `/`). Prefers prefix matches.
    public static func match(
        commands: [SlashCommand],
        query: String,
        limit: Int = 8
    ) -> [SlashCommand] {
        let needle = query.lowercased()
        if needle.isEmpty {
            return Array(commands.prefix(limit))
        }
        let prefix = commands.filter { $0.slashName.lowercased().hasPrefix(needle) }
        let contained = commands.filter { cmd in
            let name = cmd.slashName.lowercased()
            let desc = cmd.description?.lowercased() ?? ""
            return !name.hasPrefix(needle) && (name.contains(needle) || desc.contains(needle))
        }
        return Array((prefix + contained).prefix(limit))
    }
}
