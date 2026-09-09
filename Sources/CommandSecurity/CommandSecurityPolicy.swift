import Foundation

/// Security policy that identifies potentially dangerous or destructive shell commands.
///
/// Centralizes deny-list patterns, Unicode normalization, and child-shell unwrapping
/// so that dangerous command detection can be unit-tested in isolation without process execution.
public enum CommandSecurityPolicy {
    private static let commandPositionPrefix = #"(?:^|[\r\n;&|(]|`|\$\(|\\)"#

    private static let envPrefixToken: String = #"""
    (?:[_A-Za-z][_A-Za-z0-9]*=\S+|"[_A-Za-z][_A-Za-z0-9]*=[^"]*"|'[_A-Za-z][_A-Za-z0-9]*=[^']*'|-[A-Za-z0-9]*[uCP](?:\s+\S+|\S+)|--(?:unset|chdir)(?:=\S+|\s+\S+)|--[A-Za-z][A-Za-z0-9-]*(?:=\S+)?|-[A-RT-Za-rt-z0-9][A-RT-Za-rt-z0-9-]*|--)
    """#.trimmingCharacters(in: .whitespacesAndNewlines)

    private static let envPrefixTokenNoTerminator: String = #"""
    (?:[_A-Za-z][_A-Za-z0-9]*=\S+|"[_A-Za-z][_A-Za-z0-9]*=[^"]*"|'[_A-Za-z][_A-Za-z0-9]*=[^']*'|-[A-Za-z0-9]*[uCP](?:\s+\S+|\S+)|--(?:unset|chdir)(?:=\S+|\s+\S+)|--[A-Za-z][A-Za-z0-9-]*(?:=\S+)?|-[A-RT-Za-rt-z0-9][A-RT-Za-rt-z0-9-]*)
    """#.trimmingCharacters(in: .whitespacesAndNewlines)

    private static var envPrefixOptional: String {
        #"(?:(?:\S*/)?env(?:\s+\#(envPrefixToken))*\s+)*"#
    }

    private static let alwaysDangerousPatterns: [(NSRegularExpression, String)] = {
        let raw: [(String, String)] = [
            // 1. sudo / su / doas: privilege escalation in command position (with optional path prefix like /usr/bin/sudo)
            (
                #"(?i)\#(commandPositionPrefix)\s*\#(envPrefixOptional)(?:\S*/)?(?:sudo|doas|pkexec|su)(\s|$)"#,
                "Privilege escalation (`sudo` / `su` / `doas` / `pkexec`) — must be approved explicitly even in auto mode."
            ),
            // 2. Remote code execution: curl ... | sh, wget ... | bash, etc.
            (
                #"(?i)(?:curl|wget|fetch)\s+[^|]*\|\s*(?:sh|bash|zsh|python|ruby|node|perl)(\s|$)"#,
                "Remote code execution (download piped into shell interpreter) — must be approved."
            ),
            (
                #"(?i)(?:bash|sh|zsh)\s+<\s*\(\s*(?:curl|wget|fetch)"#,
                "Remote code execution via process substitution (`<(curl ...)`) — must be approved."
            ),
            (
                #"(?i)(?:^|[\s\r\n;&|])\s*(?:eval|source|\.)\s+[^;&|\r\n]*(?:\$\(\s*(?:curl|wget|fetch)|<\s*\(\s*(?:curl|wget|fetch))"#,
                "Remote code execution via `eval`/`source`/`.` of `curl`/`wget` output — must be approved."
            ),
            // 3. Destructive rm -rf of root / home / wildcard (bundled -rf/-fr or separated flags -r -f / --recursive --force, quoted targets)
            (
                #"(?i)\brm\s+[^|;&\r\n]*(?:-\S*[rR]\S*[fF]\S*|-\S*[fF]\S*[rR]\S*|(?:-\S*[rR]\S*|--recursive)[^|;&\r\n]*(?:-\S*[fF]\S*|--force)|(?:-\S*[fF]\S*|--force)[^|;&\r\n]*(?:-\S*[rR]\S*|--recursive))[^|;&\r\n]*\s+["']?(?:/|/\*|~|~/?\*?|\$HOME|\$\{HOME\})["']?(\s|$)"#,
                "Catastrophic recursive delete (`rm -rf` of /, ~, or $HOME) — must be approved."
            ),
            // 4. Raw disk / filesystem destruction
            (
                #"(?i)\bdd\s+"#,
                "Raw disk / file copy via `dd` — symlink bypass risk; must be approved in auto mode."
            ),
            (
                #"(?i)\bmkfs(?:\.[a-z0-9]+)?\b"#,
                "Filesystem creation (`mkfs`) — must be approved."
            ),
            (
                #"(?i)\bdiskutil\s+(?:eraseDisk|eraseVolume|secureErase|partitionDisk|reformat)\b"#,
                "Disk destruction via `diskutil eraseDisk` etc. — must be approved."
            ),
            // 5. Recursive permission change on a system path
            (
                #"(?i)\b(?:chmod|chown|chgrp)\s+(?:-\S*[rR]\S*\s+)+[^|;&\r\n]*?\s(/|/System|/usr|/etc|/Library|/bin|/sbin|/private)(?:\s|/|$)"#,
                "Recursive permission/ownership change on a system path — must be approved."
            ),
            // 6. Fork bomb
            (
                #":\s*\(\s*\)\s*\{\s*:\s*\|\s*:\s*&\s*\}\s*;\s*:"#,
                "Fork bomb pattern — must be approved."
            ),
            // 7. Inline interpreter execution
            (
                #"(?i)\#(commandPositionPrefix)\s*\#(envPrefixOptional)(?:\S*/)?(?:python(?:[23](?:\.\d+)?)?|perl(?:5)?|ruby|node|osascript|php|Rscript|deno|bun|tclsh|lua)\s+(?:(?!-[A-Za-z]*[cer][A-Za-z]*\b)-\S+(?:\s+(?:'[^']*'|"[^"]*"|[^-\s]\S*))?\s+)*-[A-Za-z]*[cer][A-Za-z]*\b"#,
                "Inline interpreter execution (`python -c`, `perl -e`, `node -e`, etc.) — payload is opaque to deny-list, must be approved."
            ),
            // 8. env -S / env --split-string argv injection
            (
                #"(?i)\#(commandPositionPrefix)\s*(?:\S*/)?env\b(?:\s+\#(envPrefixTokenNoTerminator))*\s+(?:["']?-[A-Za-z0-9]*S["']?(?:\s+\S+|\S+)|["']?--split-string["']?(?:["']?=["']?\S+|\s+\S+))"#,
                "`env -S` / `env --split-string` injects argv tokens (e.g. `env -S '-i sudo'`) — must be approved."
            )
        ]
        return raw.compactMap { pattern, reason in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, reason)
        }
    }()

    private static let childShellWrapperRegex: NSRegularExpression? = {
        let pattern = #"(?i)\b\#(envPrefixOptional)(?:bash|sh|zsh|fish|ksh)(?:\s+(?:--[A-Za-z][A-Za-z0-9-]*(?:=\S+)?|-[A-Za-bd-z][A-Za-bd-z0-9-]*))*\s+-[A-Za-z]*c[A-Za-z]*\s+(?:'([^']*)'|"([^"]*)"|\$'([^']*)')"#
        return try? NSRegularExpression(pattern: pattern)
    }()

    /// Returns a normalized version of the command string with Unicode
    /// normalization applied and invisible/zero-width characters stripped.
    public static func normalizeForDangerCheck(_ command: String) -> String {
        let nfkc = command.precomposedStringWithCompatibilityMapping
        var result = ""
        result.reserveCapacity(nfkc.count)
        for scalar in nfkc.unicodeScalars {
            if scalar.properties.generalCategory == .format { continue }
            if scalar.value == 0xFEFF { continue } // BOM
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    /// Returns a reason if the command matches any dangerous pattern, or nil if safe.
    public static func dangerousReason(forCommand command: String) -> String? {
        let normalized = normalizeForDangerCheck(command)
        if let reason = matchTopLevelDangerPattern(normalized) {
            return reason
        }
        if let wrapperRegex = childShellWrapperRegex {
            let nsString = normalized as NSString
            let range = NSRange(location: 0, length: nsString.length)
            for match in wrapperRegex.matches(in: normalized, range: range) {
                for groupIdx in 1 ..< match.numberOfRanges {
                    let r = match.range(at: groupIdx)
                    guard r.location != NSNotFound else { continue }
                    let inner = nsString.substring(with: r)
                    if let innerReason = matchTopLevelDangerPattern(inner) {
                        return "(via child shell): \(innerReason)"
                    }
                }
            }
        }
        return nil
    }

    public static func isDangerous(command: String) -> Bool {
        dangerousReason(forCommand: command) != nil
    }

    private static func matchTopLevelDangerPattern(_ command: String) -> String? {
        let range = NSRange(command.startIndex ..< command.endIndex, in: command)
        for (regex, reason) in alwaysDangerousPatterns {
            if regex.firstMatch(in: command, range: range) != nil {
                return reason
            }
        }
        return nil
    }
}
