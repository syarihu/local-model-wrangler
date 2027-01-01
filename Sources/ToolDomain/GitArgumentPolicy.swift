import Foundation

/// Allowlist of the arguments the read-only `git` tool passes on. Pure: the
/// caller does the path check on the returned operands.
///
/// Arguments are read as UTF-8 bytes, as git reads them. A `Character` based
/// comparison would treat a `-` followed by a combining mark as something else.
///
/// Accepted limits: git works on the whole repository that contains `cwd`, so
/// its history, uncommitted changes and untracked file names are visible even when
/// the registered target is a folder below its root. Programs named by the user's own git config
/// (`diff.external`, textconv, ssh for `remote show`) still run, as the folder
/// trust covers them. git may also refresh its own caches, such as the file times
/// `describe --dirty` updates in the index or objects a partial clone fetches.
enum GitArgumentPolicy {
    enum OptionKind {
        /// No value.
        case flag
        /// Optional value in the same token; never takes the next one.
        case attached
        /// Optional digits in the same token.
        case digits
        /// Value in the same token, or the next one.
        case value
        /// `value` that names a file to read, so it is path checked. It must be
        /// absolute: git resolves it from the repository root, not from `cwd`.
        case path
        /// Takes the next token whenever there is one.
        case nextIfPresent
    }

    struct Checked {
        /// Arguments to run.
        let args: [String]
        /// Tokens git may read as paths.
        let operands: [String]
        /// Names that must be configured remotes: git takes any other name for a
        /// repository path.
        let remoteNames: [String]
    }

    struct Refusal: Error {
        let message: String
    }

    static func check(_ args: [String]) -> Result<Checked, Refusal> {
        guard let subcommand = args.first, let table = tables[subcommand] else {
            return .failure(Refusal(message: "Error: git subcommand is not allowed"))
        }
        var parser = Parser(subcommand: subcommand, table: table, rest: Array(args.dropFirst()))
        do {
            try parser.parse()
            let isRemote = subcommand == "remote"
            return try .success(Checked(
                args: finalArgs(args, parser: parser),
                operands: isRemote ? [] : parser.operands + parser.pathValues + magicPaths(parser),
                remoteNames: isRemote ? remoteNames(parser) : []
            ))
        } catch let refusal as Refusal {
            return .failure(refusal)
        } catch {
            return .failure(Refusal(message: "Error: git arguments could not be checked"))
        }
    }

    /// `diff` can open the file a pathspec names, without its magic prefix, so
    /// that path is checked too. One from the repository root is refused, as the
    /// root is not known here.
    private static func magicPaths(_ parser: Parser) throws -> [String] {
        guard parser.subcommand == "diff" else { return [] }
        return try parser.operands.compactMap { operand in
            let bytes = Array(operand.utf8)
            guard bytes.first == UInt8(ascii: ":") else { return nil }
            let magic: ArraySlice<UInt8>
            var path: ArraySlice<UInt8>
            let fromRoot: Bool
            if bytes.dropFirst().first == UInt8(ascii: "(") {
                guard let end = bytes.firstIndex(of: UInt8(ascii: ")")) else { return nil }
                magic = bytes[2 ..< end]
                path = bytes[(end + 1)...]
                fromRoot = magic.split(separator: UInt8(ascii: ",")).contains { $0.elementsEqual("top".utf8) }
            } else {
                magic = bytes.dropFirst().prefix { "!^/".utf8.contains($0) }
                path = bytes[magic.endIndex...]
                if path.first == UInt8(ascii: ":") { path = path.dropFirst() }
                fromRoot = magic.contains(UInt8(ascii: "/"))
            }
            if fromRoot {
                throw Refusal(message: "Error: git diff cannot use '\(operand)'; write the path relative to cwd")
            }
            return String(bytes: path, encoding: .utf8)
        }
    }

    /// `branch` and `tag` create a ref from a name unless they are listing.
    private static func finalArgs(_ args: [String], parser: Parser) throws -> [String] {
        let subcommand = parser.subcommand
        guard subcommand == "branch" || subcommand == "tag", !parser.operands.isEmpty else { return args }
        var listing: Set<String> = ["--list", "-l", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at"]
        if subcommand == "tag" { listing.insert("-n") }
        guard !parser.seen.isDisjoint(with: listing) else {
            throw Refusal(message: "Error: git \(subcommand) only lists; '\(parser.operands[0])' needs "
                + "--list (to match a pattern)")
        }
        return [subcommand, "--list"] + args.dropFirst()
    }

    private static func remoteNames(_ parser: Parser) throws -> [String] {
        // `remote` takes a verb and remote names, never URLs.
        guard let verb = parser.operands.first else { return [] }
        guard verb == "show" || verb == "get-url" else {
            throw Refusal(message: "Error: git remote '\(verb)' is not allowed. Use -v, show <name> or get-url <name>")
        }
        for name in parser.operands.dropFirst() where !isRemoteName(name) {
            throw Refusal(message: "Error: git remote \(verb) takes a remote name, not '\(name)'")
        }
        return Array(parser.operands.dropFirst())
    }

    private static func isRemoteName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        func isWord(_ byte: UInt8) -> Bool {
            isDigit(byte) || byte == UInt8(ascii: "_") || (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(byte | 0x20)
        }
        guard let first = bytes.first, isWord(first) else { return false }
        return bytes.allSatisfy { isWord($0) || ".-/".utf8.contains($0) }
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
    }

    /// Whether a format asks for a signature, which makes git start gpg.
    private static func verifiesSignature(format: String) -> Bool {
        let bytes = Array(format.utf8)
        var index = 0
        while index < bytes.count {
            defer { index += 1 }
            guard bytes[index] == UInt8(ascii: "%") else { continue }
            var rest = bytes[(index + 1)...]
            if rest.first == UInt8(ascii: "%") {
                index += 1
                continue
            }
            if rest.first == UInt8(ascii: "(") {
                rest = rest.dropFirst()
                if rest.first == UInt8(ascii: "*") { rest = rest.dropFirst() }
                if rest.starts(with: "signature".utf8) { return true }
                continue
            }
            if let modifier = rest.first, "+- ".utf8.contains(modifier) { rest = rest.dropFirst() }
            if rest.first == UInt8(ascii: "G") { return true }
        }
        return false
    }
}

// MARK: - Parsing

private extension GitArgumentPolicy {
    struct Parser {
        let subcommand: String
        let table: [String: OptionKind]
        var rest: [String]
        var operands: [String] = []
        var pathValues: [String] = []
        var seen: Set<String> = []

        mutating func parse() throws {
            var optionsEnded = false
            while !rest.isEmpty {
                let token = rest.removeFirst()
                let bytes = Array(token.utf8)
                guard bytes.first == UInt8(ascii: "-") else {
                    operands.append(token)
                    continue
                }
                if bytes.count == 1 {
                    throw refusal("argument '-' is not allowed")
                }
                if optionsEnded {
                    throw refusal("argument '\(token)' after '--' is not allowed; write ./\(token)")
                }
                if bytes == Array("--".utf8) {
                    optionsEnded = true
                } else if bytes[1] == UInt8(ascii: "-") {
                    try parseLong(token, bytes: bytes)
                } else {
                    try parseShort(token, bytes: bytes)
                }
            }
        }

        private mutating func parseLong(_ token: String, bytes: [UInt8]) throws {
            let equals = bytes.firstIndex(of: UInt8(ascii: "="))
            let nameBytes = bytes[..<(equals ?? bytes.endIndex)]
            let name = text(nameBytes)
            guard nameBytes.allSatisfy({ $0 < 0x80 }), let kind = table[name] else {
                throw notAllowed(name)
            }
            seen.insert(name)
            let attached = equals.map { text(bytes[($0 + 1)...]) }
            switch kind {
            case .flag, .digits:
                if attached != nil { throw refusal("option '\(name)' takes no value") }
            case .attached:
                if let attached { try checkValue(attached, of: name) }
            case .value, .path:
                let value = try attached ?? separateValue(of: name)
                try checkValue(value, of: name)
                if kind == .path {
                    if value.utf8.first != UInt8(ascii: "/") {
                        throw refusal("option '\(name)' needs an absolute path, not '\(value)'")
                    }
                    pathValues.append(value)
                }
            case .nextIfPresent:
                if attached == nil, !rest.isEmpty { _ = try separateValue(of: name) }
            }
        }

        private mutating func parseShort(_ token: String, bytes: [UInt8]) throws {
            let letters = bytes.dropFirst()
            if ["log", "show", "shortlog"].contains(subcommand), letters.allSatisfy(GitArgumentPolicy.isDigit) {
                return
            }
            var index = 1
            while index < bytes.count {
                let byte = bytes[index]
                let name = "-" + String(UnicodeScalar(byte))
                guard byte < 0x80, let kind = table[name] else {
                    throw notAllowed(byte < 0x80 ? name : token)
                }
                seen.insert(name)
                index += 1
                let attached = text(bytes[index...])
                switch kind {
                case .flag:
                    continue
                case .digits:
                    if !bytes[index...].allSatisfy(GitArgumentPolicy.isDigit) { throw notAllowed(token) }
                case .attached:
                    break
                case .value, .path, .nextIfPresent:
                    let value = try attached.isEmpty ? separateValue(of: name) : attached
                    // git does not read every cluster the same way, so a value
                    // that follows one is path checked in case git takes it as a path.
                    if attached.isEmpty, index > 2 { pathValues.append(value) }
                }
                return
            }
        }

        private mutating func separateValue(of name: String) throws -> String {
            let hint = name.utf8.starts(with: "--".utf8) ? "\(name)=value" : "\(name)value"
            guard let value = rest.first else {
                throw refusal("option '\(name)' needs a value; write \(hint)")
            }
            // git takes the next token as a sort key even when it begins with `-`.
            let bytes = Array(value.utf8)
            if bytes.first == UInt8(ascii: "-"), name != "--sort" || bytes == Array("--".utf8) {
                throw refusal("option '\(name)' cannot take '\(value)' as its value; write \(hint)")
            }
            rest.removeFirst()
            return value
        }

        /// The slices start and end next to ASCII bytes, so they are valid UTF-8.
        private func text(_ bytes: ArraySlice<UInt8>) -> String {
            String(bytes: bytes, encoding: .utf8) ?? ""
        }

        private func checkValue(_ value: String, of name: String) throws {
            if ["--format", "--pretty", "--group"].contains(name), GitArgumentPolicy.verifiesSignature(format: value) {
                throw refusal("option '\(name)' cannot use signature placeholders")
            }
            if name == "--diff-merges", ["remerge", "r"].contains(value) {
                throw refusal("option '--diff-merges' cannot use remerge, which writes objects")
            }
            if name == "--sort", value.range(of: "signature", options: .literal) != nil {
                throw refusal("option '--sort' cannot sort by signature")
            }
        }

        private func notAllowed(_ name: String) -> Refusal {
            refusal("option '\(name)' is not allowed. Only read-only options work, with long names written in full")
        }

        private func refusal(_ reason: String) -> Refusal {
            Refusal(message: "Error: git \(subcommand) \(reason)")
        }
    }
}

// MARK: - Option tables

extension GitArgumentPolicy {
    private static func options(_ kind: OptionKind, _ names: String) -> [String: OptionKind] {
        Dictionary(uniqueKeysWithValues: names.split(separator: " ").map { (String($0), kind) })
    }

    /// Later groups override earlier ones.
    private static func merged(_ groups: [String: OptionKind]...) -> [String: OptionKind] {
        groups.reduce(into: [:]) { table, group in table.merge(group) { _, new in new } }
    }

    private static let diffOptions = merged(
        options(.flag, "-p -u --patch -s --no-patch --numstat --shortstat --compact-summary --summary --raw "
            + "--patch-with-raw --patch-with-stat --name-only --name-status -z --cumulative --full-index --binary "
            + "--no-abbrev --minimal --patience --histogram --no-indent-heuristic --indent-heuristic --no-color "
            + "--no-color-moved --no-renames --rename-empty --no-rename-empty --check --find-copies-harder -D "
            + "--irreversible-delete --pickaxe-all --pickaxe-regex -R --no-relative -a --text --ignore-cr-at-eol "
            + "--ignore-space-at-eol -b --ignore-space-change -w --ignore-all-space --ignore-blank-lines -W "
            + "--function-context --exit-code --quiet --no-ext-diff --no-textconv --no-prefix --default-prefix "
            + "--ita-invisible-in-index"),
        options(.attached, "-U --unified --stat --dirstat -X --abbrev --color --color-moved --word-diff "
            + "--color-words -B --break-rewrites -M --find-renames -C --find-copies --relative --ignore-submodules "
            + "--submodule"),
        options(.value, "--stat-width --stat-name-width --stat-count --stat-graph-width --diff-algorithm "
            + "--anchored --color-moved-ws --word-diff-regex --ws-error-highlight -l --diff-filter -S -G "
            + "--find-object --skip-to --rotate-to -I --ignore-matching-lines --inter-hunk-context --src-prefix "
            + "--dst-prefix --line-prefix")
    )

    private static let diffOnlyOptions = options(
        .flag, "--cached --staged --merge-base -0 -1 -2 -3 --base --ours --theirs -q --cc --no-index"
    )

    private static let revisionOptions = merged(
        options(.flag, "--all-match --invert-grep -i --regexp-ignore-case --basic-regexp -E --extended-regexp -F "
            + "--fixed-strings -P --perl-regexp --merges --no-merges --no-min-parents --no-max-parents "
            + "--first-parent --exclude-first-parent-only --not --all --reflog --ignore-missing --boundary "
            + "--left-only --right-only --cherry --cherry-mark --cherry-pick --left-right --simplify-by-decoration "
            + "--simplify-merges --full-history --dense --sparse --show-pulls --date-order --author-date-order "
            + "--topo-order --reverse --do-walk -g --walk-reflogs --merge"),
        options(.attached, "--min-parents --max-parents --branches --tags --remotes --ancestry-path --no-walk"),
        options(.value, "-n --max-count --skip --since --after --until --before --since-as-filter --author "
            + "--committer --grep --grep-reflog --glob --exclude")
    )

    private static let logOutputOptions = merged(
        options(.flag, "--oneline --abbrev-commit --no-abbrev-commit --no-expand-tabs --no-notes --relative-date "
            + "--parents --children --graph --no-graph --no-decorate --clear-decorations --source --mailmap "
            + "--no-mailmap --use-mailmap --log-size --follow -m -c --cc --combined-all-paths --no-diff-merges "
            + "-q -t -r --root --full-diff --no-show-signature"),
        options(.attached, "--pretty --format --expand-tabs --notes --show-notes --show-linear-break --decorate"),
        options(.value, "--encoding --date --decorate-refs --decorate-refs-exclude -L --diff-merges")
    )

    /// Options accepted by each allowed subcommand.
    static let tables: [String: [String: OptionKind]] = [
        "diff": merged(diffOptions, diffOnlyOptions),
        "log": merged(diffOptions, revisionOptions, logOutputOptions),
        "show": merged(diffOptions, revisionOptions, logOutputOptions),
        "shortlog": merged(
            revisionOptions,
            options(.flag, "-s --summary -n --numbered -e --email --committer -c"),
            options(.attached, "-w --format --pretty --glob --exclude"),
            options(.value, "--group --date --encoding")
        ),
        "blame": merged(
            options(.flag, "-l -t -s -e -f -n -p -b -w --root --show-stats --show-name --show-number --show-email "
                + "--porcelain --line-porcelain --incremental --progress --no-progress --score-debug --color-lines "
                + "--color-by-age --minimal --first-parent --reverse"),
            options(.attached, "-M -C --abbrev"),
            options(.value, "-L --ignore-rev --diff-algorithm --date --since --after --until --before"),
            options(.path, "--ignore-revs-file")
        ),
        "status": merged(
            options(.flag, "-s --short -b --branch -v --verbose -z --long --no-column --renames --no-renames "
                + "--ahead-behind --no-ahead-behind --show-stash --no-show-stash"),
            options(.attached, "--porcelain -u --untracked-files --ignored --ignore-submodules --column "
                + "-M --find-renames")
        ),
        "branch": merged(
            options(.flag, "-a --all -r --remotes -v --verbose --show-current -l --list -i --ignore-case "
                + "--omit-empty --no-color --no-column --no-abbrev"),
            options(.attached, "--color --column --abbrev"),
            options(.value, "--sort --format --points-at"),
            options(.nextIfPresent, "--contains --no-contains --merged --no-merged")
        ),
        "tag": merged(
            options(.flag, "-l --list -i --ignore-case --omit-empty --no-color --no-column"),
            options(.attached, "--color --column"),
            options(.digits, "-n"),
            options(.value, "--sort --format"),
            options(.nextIfPresent, "--contains --no-contains --merged --no-merged --points-at")
        ),
        "ls-files": merged(
            options(.flag, "-d --deleted -m --modified -o --others -i --ignored -s --stage -u --unmerged -k "
                + "--killed -t -v -f -z --cached --directory --no-empty-directory --eol --full-name "
                + "--recurse-submodules --error-unmatch --exclude-standard --deduplicate --sparse --resolve-undo"),
            options(.attached, "--abbrev"),
            options(.value, "-x --exclude --format --with-tree")
        ),
        "rev-parse": merged(
            options(.flag, "--verify -q --quiet --symbolic --symbolic-full-name --sq --not --all --revs-only "
                + "--no-revs --flags --no-flags --show-toplevel --show-prefix --show-cdup --git-dir "
                + "--absolute-git-dir --git-common-dir --is-inside-work-tree --is-inside-git-dir "
                + "--is-bare-repository --is-shallow-repository --show-superproject-working-tree"),
            options(.attached, "--short --abbrev-ref --branches --tags --remotes --glob --exclude --disambiguate "
                + "--since --after --until --before --path-format --show-object-format"),
            options(.value, "--default --git-path")
        ),
        "describe": merged(
            options(.flag, "--all --tags --contains --long --always --exact-match --first-parent --debug"),
            options(.attached, "--dirty --broken --abbrev"),
            options(.value, "--candidates --match --exclude")
        ),
        "remote": options(.flag, "-v --verbose -n --push --all")
    ]
}
