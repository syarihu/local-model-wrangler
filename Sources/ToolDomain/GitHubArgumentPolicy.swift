import Foundation

/// Refusals for the read-only `gh` tool, on top of its command allowlist: no
/// browser, and no jq expression that reads the process environment.
enum GitHubArgumentPolicy {
    /// Short flags without a value, per command. Any other letter takes the
    /// rest of its token as the value.
    private static let booleanLetters: [String: String] = [
        "pr view": "cw", "pr list": "dw", "pr diff": "w", "pr checks": "w", "pr status": "c",
        "issue view": "cw", "issue list": "w",
        "search prs": "w", "search issues": "w", "search code": "w", "search commits": "w", "search repos": "w",
        "run view": "vw", "run list": "a",
        "repo view": "w", "release view": "w", "label list": "w"
    ]

    /// Returns the refusal, or nil. `args` starts with the family and action.
    static func refusal(for args: [String]) -> String? {
        let command = args.prefix(2).joined(separator: " ")
        // `gh run list -w` is `--workflow`; that command has no web option.
        let hasWeb = command != "run list"
        let booleans = Array((booleanLetters[command] ?? "").utf8)
        let tokens = args.dropFirst(2).map { Array($0.utf8) }

        for (index, token) in tokens.enumerated() {
            let next = index + 1 < tokens.count ? tokens[index + 1] : []
            // `--` may be the value of the option before it; then keep going.
            if token == Array("--".utf8), index == 0 || tokens[index - 1].first != UInt8(ascii: "-") { break }
            var expression: [UInt8] = []
            if token == Array("--web".utf8) || token.starts(with: "--web=".utf8) {
                if hasWeb { return webRefusal(command) }
            } else if token == Array("--jq".utf8) {
                expression = next
            } else if token.starts(with: "--jq=".utf8) {
                expression = Array(token.dropFirst(5))
            } else if token.count > 1, token[0] == UInt8(ascii: "-"), token[1] != UInt8(ascii: "-") {
                for position in 1 ..< token.count {
                    let letter = token[position]
                    if letter == UInt8(ascii: "w"), hasWeb { return webRefusal(command) }
                    if booleans.contains(letter) { continue }
                    if letter == UInt8(ascii: "q") {
                        let rest = token.dropFirst(position + 1)
                        expression = rest.isEmpty ? next : Array(rest)
                    }
                    break
                }
            }
            if readsEnvironment(expression) {
                return "Error: gh \(command) jq expression cannot use 'env' or '$ENV'"
            }
        }
        return nil
    }

    private static func webRefusal(_ command: String) -> String {
        "Error: gh \(command) option '--web' / '-w' is not allowed (no browser). Read the output here instead"
    }

    /// Whether the expression has the word `env` or `ENV` after `$`.
    private static func readsEnvironment(_ expression: [UInt8]) -> Bool {
        func isIdentifier(_ byte: UInt8) -> Bool {
            byte == UInt8(ascii: "_") || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                || (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(byte | 0x20)
        }
        let words = expression.split(omittingEmptySubsequences: false) { !isIdentifier($0) }
        for word in words {
            if word.elementsEqual("env".utf8) { return true }
            if word.elementsEqual("ENV".utf8), word.startIndex > 0,
               expression[word.startIndex - 1] == UInt8(ascii: "$") {
                return true
            }
        }
        return false
    }
}
