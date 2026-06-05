import Foundation

/// Namespace providing best-effort text extraction for HTML / charset / MIME.
/// Split out from `BuiltinWebFetchTool` for reuse by `web_fetch` and future tools.
///
/// Each method is a pure function with no side effects. Handling this with a
/// combination of regex + state machine rather than bringing in an HTML parser is
/// a design choice: keep external dependencies down, and best-effort plain text
/// read by the LLM is sufficient for this purpose.
enum HTMLTextExtractor {
    enum DecodeResult {
        case success(String)
        case failure(String)
    }

    /// Decide whether the MIME prefix is in the text-type allowlist. Excludes the
    /// Content-Type charset qualifier and compares only the prefix (e.g.
    /// `text/html; charset=...`).
    static func isMimeAllowed(contentType: String, allowedPrefixes: [String]) -> Bool {
        let lower = contentType.lowercased()
        return allowedPrefixes.contains { lower.hasPrefix($0) }
    }

    /// Decide whether the Content-Type is HTML-ish (text/html / application/xhtml+xml).
    static func isHTMLContentType(_ contentType: String) -> Bool {
        let lower = contentType.lowercased()
        return lower.hasPrefix("text/html") || lower.hasPrefix("application/xhtml+xml")
    }

    /// Extract the charset value from the Content-Type header. Handles forms like
    /// `text/html; charset=Shift_JIS`. Quoted values are returned with `"` removed.
    static func parseCharset(from contentType: String) -> String? {
        let parts = contentType.split(separator: ";")
        for part in parts {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                let key = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "charset" {
                    return kv[1].trimmingCharacters(in: .whitespaces)
                        .replacingOccurrences(of: "\"", with: "")
                }
            }
        }
        return nil
    }

    /// Decode the response body into a string.
    /// Priority:
    ///   1. charset specified in Content-Type
    ///   2. HTML `<meta charset>` sniff (handles both HTML5 / HTML4)
    ///   3. UTF-8 / Shift_JIS / EUC-JP / ISO-2022-JP / ISO-Latin1 fallback
    /// ISO-Latin1 can decode any byte sequence, so it always succeeds as a last resort.
    static func decodeBody(data: Data, headerCharset: String?) -> DecodeResult {
        var encodings: [String.Encoding] = []
        if let headerCharset, let enc = encodingForCharset(headerCharset) {
            encodings.append(enc)
        }
        if let metaCharset = sniffHTMLMetaCharset(data: data),
           let enc = encodingForCharset(metaCharset),
           !encodings.contains(enc) {
            encodings.append(enc)
        }
        for fallback in [String.Encoding.utf8, .shiftJIS, .japaneseEUC, .iso2022JP, .isoLatin1] {
            if !encodings.contains(fallback) {
                encodings.append(fallback)
            }
        }
        for enc in encodings {
            if let decoded = String(data: data, encoding: enc) {
                return .success(decoded)
            }
        }
        return .failure("known encodings (\(encodings.count)) all failed")
    }

    /// Convert HTML to plain text on a best-effort basis. Scanning in a single
    /// state-machine pass avoids the catastrophic-backtracking risk and O(n)*5 cost
    /// of the old five-regex implementation.
    /// Processing:
    /// - `<script>` / `<style>` / `<noscript>` blocks are ignored entirely, contents included
    /// - `<!-- ... -->` comments are ignored
    /// - remaining tags are skipped up to `>` and replaced with whitespace
    /// - decode HTML entities (`&amp;` etc.) and numeric references (`&#nnn;` / `&#xHH;`)
    /// - collapse consecutive whitespace into one
    /// Max number of scalars for `extractText` input. Aligned with `web_fetch`'s
    /// curl-side 5MB cap. If raw HTML exceeds the cap, only the head is processed and
    /// the rest discarded (truncated display is the caller's responsibility). On the
    /// `web_fetch` path an equivalent guard already applies on the curl side, but
    /// extractText also has its own cap so reusing HTMLTextExtractor via another path
    /// can't cause a DoS.
    /// No need to mutate from outside, so kept private.
    private static let maxInputScalars = 5 * 1024 * 1024

    static func extractText(html: String) -> String {
        let scalars = html.unicodeScalars
        // For input over the cap, only the first maxInputScalars are processed.
        // Cutting before expanding `Array(scalars)` keeps the memory peak near the cap.
        let endIndex: String.UnicodeScalarView.Index = {
            if let limit = scalars.index(scalars.startIndex, offsetBy: maxInputScalars, limitedBy: scalars.endIndex) {
                return limit
            }
            return scalars.endIndex
        }()
        let view = Array(scalars[scalars.startIndex ..< endIndex])
        let count = view.count
        // Reserve based on the post-truncate scalar count. Using the pre-truncate
        // `html.count` would over-reserve for over-cap input.
        var output = ""
        output.reserveCapacity(count / 2)
        var index = 0
        while index < count {
            let scalar = view[index]
            if scalar == "<" {
                // Tag / comment start. Branch on the next character.
                if let match = matchBlockTag(view, at: index) {
                    // Start of <script> / <style> / <noscript>.
                    // **Important**: cross the start tag's own closing `>` in a
                    // **quote-aware** way before searching for the raw-text block's
                    // closing tag. Skipping this would mistake a fake `</script>`
                    // inside the start tag's attribute value — as in
                    // `<script data-x="</script>">alert(1)</script>` — for the real
                    // closing tag, ending the block skip early and creating an
                    // injection path where the trailing `alert(1)` flows to the LLM
                    // as plain text.
                    let afterStart = skipUntilClose(view, from: index + match.consumed)
                    index = skipUntilClosingTag(view, after: afterStart, tagName: match.tagName)
                    output.append(" ")
                    continue
                }
                if matchPrefix(view, at: index, prefix: "<!--") {
                    index = skipUntil(view, from: index + 4, marker: "-->", markerLen: 3)
                    output.append(" ")
                    continue
                }
                // Regular tag. Skip up to `>` in a quote-aware way.
                index = skipUntilClose(view, from: index + 1)
                output.append(" ")
                continue
            }
            output.unicodeScalars.append(scalar)
            index += 1
        }
        // Decode entities (major ones only).
        let entities: [(String, String)] = [
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&nbsp;", " ")
        ]
        for (entity, replacement) in entities {
            output = output.replacingOccurrences(of: entity, with: replacement, options: .caseInsensitive)
        }
        output = decodeNumericEntities(output)
        // Collapse consecutive whitespace / control / NBSP into a single space.
        var collapsed = ""
        collapsed.reserveCapacity(output.count)
        var inSpace = false
        for scalar in output.unicodeScalars {
            let isSpace = scalar == "\u{00A0}" || CharacterSet.whitespacesAndNewlines.contains(scalar)
            if isSpace {
                if !inSpace {
                    collapsed.append(" ")
                    inSpace = true
                }
            } else {
                collapsed.unicodeScalars.append(scalar)
                inSpace = false
            }
        }
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Charset name → String.Encoding

    static func encodingForCharset(_ charset: String) -> String.Encoding? {
        let normalized = charset.lowercased().replacingOccurrences(of: "_", with: "-")
        switch normalized {
        case "utf-8", "utf8": return .utf8
        case "iso-8859-1", "latin-1", "latin1": return .isoLatin1
        case "shift-jis", "shift_jis", "shiftjis", "sjis", "x-sjis": return .shiftJIS
        case "euc-jp", "eucjp", "x-euc-jp": return .japaneseEUC
        case "iso-2022-jp": return .iso2022JP
        case "windows-1252", "cp1252": return .windowsCP1252
        case "us-ascii", "ascii": return .ascii
        case "utf-16", "utf-16le", "utf-16be": return .utf16
        default: return nil
        }
    }

    // MARK: - HTML <meta charset> sniff (file-scope static regex)

    /// Regex that captures the whole `<meta ...>` tag (hoisted to file scope so it
    /// compiles only once).
    private static let metaTagRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "<meta\\s+([^>]*)>",
        options: [.caseInsensitive]
    )
    /// Extract charset from an HTML5 standalone declaration (`<meta charset="utf-8">`).
    /// Picks up only a `charset=` at the start or right after whitespace, not the
    /// contents of `content="...; charset=..."`.
    private static let standaloneCharsetRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?:^|\\s)charset\\s*=\\s*[\"']?([\\w\\-]+)",
        options: [.caseInsensitive]
    )
    /// Extract charset from inside the `content=...` value of an HTML4 http-equiv
    /// declaration (`<meta http-equiv="Content-Type" content="...; charset=Shift_JIS">`).
    private static let contentCharsetRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "content\\s*=\\s*[\"']?[^\"'>]*charset\\s*=\\s*([\\w\\-]+)",
        options: [.caseInsensitive]
    )
    /// Existence check for the `content=` attribute name (boundary-aware, rejects `data-content=`).
    private static let contentAttrRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?:^|\\s)content\\s*=",
        options: [.caseInsensitive]
    )
    /// Existence check for the `http-equiv=` attribute name (boundary-aware, rejects `http-equiv-foo=`).
    private static let httpEquivAttrRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?:^|\\s)http-equiv\\s*=",
        options: [.caseInsensitive]
    )

    /// Sniff a charset declaration from the start of the HTML body. Reads only the
    /// first 1024 bytes as ISO-Latin1 (lossless), scans <meta> tags in order, and
    /// returns the first valid charset declaration in the document.
    /// Format is distinguished per tag by the presence of `content=` / `http-equiv=`
    /// attributes, and extraction uses only the regex matching that format
    /// (separating HTML5 standalone from HTML4 http-equiv). Attribute-name checks use
    /// boundary regexes to avoid false positives like `data-content=`.
    private static func sniffHTMLMetaCharset(data: Data) -> String? {
        let head = data.prefix(1024)
        guard let text = String(data: head, encoding: .isoLatin1) else { return nil }
        guard let metaTagRegex else { return nil }

        let nsRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        let matches = metaTagRegex.matches(in: text, options: [], range: nsRange)
        for match in matches {
            guard let attrRange = Range(match.range(at: 1), in: text) else { continue }
            let attrs = String(text[attrRange])
            let attrsRange = NSRange(attrs.startIndex ..< attrs.endIndex, in: attrs)

            let hasContent = contentAttrRegex?
                .firstMatch(in: attrs, options: [], range: attrsRange) != nil
            let hasHTTPEquiv = httpEquivAttrRegex?
                .firstMatch(in: attrs, options: [], range: attrsRange) != nil

            if hasHTTPEquiv, attrs.lowercased().contains("content-type"),
               let regex = contentCharsetRegex,
               let charsetMatch = regex.firstMatch(in: attrs, options: [], range: attrsRange),
               let cap = Range(charsetMatch.range(at: 1), in: attrs) {
                return String(attrs[cap])
            }
            if !hasContent, !hasHTTPEquiv,
               let regex = standaloneCharsetRegex,
               let charsetMatch = regex.firstMatch(in: attrs, options: [], range: attrsRange),
               let cap = Range(charsetMatch.range(at: 1), in: attrs) {
                return String(attrs[cap])
            }
        }
        return nil
    }

    // MARK: - Numeric entity decoder (file-scope regex)

    private static let numericEntityRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "&#(x[0-9a-fA-F]+|[0-9]+);",
        options: []
    )

    /// Decode HTML numeric character references (`&#nnn;` / `&#xHH;`) into Unicode
    /// scalars. The surrogate range (D800-DFFF) is auto-skipped (= excluded from
    /// output) because `Unicode.Scalar(value)` returns nil for it.
    private static func decodeNumericEntities(_ text: String) -> String {
        guard let regex = numericEntityRegex else { return text }
        let nsRange = NSRange(text.startIndex ..< text.endIndex, in: text)
        var result = ""
        var lastEnd = text.startIndex
        regex.enumerateMatches(in: text, options: [], range: nsRange) { match, _, _ in
            guard let match, let fullRange = Range(match.range, in: text),
                  let codeRange = Range(match.range(at: 1), in: text)
            else { return }
            result += text[lastEnd ..< fullRange.lowerBound]
            let code = String(text[codeRange])
            let scalarValue: UInt32?
            if code.hasPrefix("x") || code.hasPrefix("X") {
                scalarValue = UInt32(code.dropFirst(), radix: 16)
            } else {
                scalarValue = UInt32(code, radix: 10)
            }
            if let value = scalarValue, let scalar = Unicode.Scalar(value) {
                result.append(Character(scalar))
            }
            lastEnd = fullRange.upperBound
        }
        result += text[lastEnd ..< text.endIndex]
        return result
    }

    // MARK: - State machine helpers for extractText

    /// Block-tag table. Precomputing the scalar arrays used for length calculations
    /// (including `<`) lets us compare per-scalar without going through the
    /// `String → Character → Unicode.Scalar` path. Adding a tag name is just one
    /// line here and reflects across all helpers.
    private static let blockTagTable: [(name: String, scalars: [Unicode.Scalar])] = {
        let names = ["script", "style", "noscript"]
        return names.map { name in
            (name: name, scalars: Array(name.unicodeScalars))
        }
    }()

    private struct BlockTagMatch {
        /// Amount consumed up to the `X` position of `<scriptX...` (= `<` + tag name).
        let consumed: Int
        /// Lowercase tag name for matching the same-name closing tag.
        let tagName: [Unicode.Scalar]
    }

    /// Detect a block tag (`<script` / `<style` / `<noscript`) starting at `index`.
    /// On a match, returns the consumed amount and tag name. Case-insensitive.
    private static func matchBlockTag(_ view: [Unicode.Scalar], at index: Int) -> BlockTagMatch? {
        for (_, tagScalars) in blockTagTable {
            // Match the tag name + delimiter (whitespace / `>` / `/`) from the byte after `<`.
            let needed = tagScalars.count + 1 // length including `<`
            if index + needed > view.count { continue }
            // `<` itself is already verified by the caller. Compare the tag name case-insensitively.
            var matched = true
            for offset in 0 ..< tagScalars.count {
                let lowerScalar = lowerASCII(view[index + 1 + offset])
                if lowerScalar != tagScalars[offset] { matched = false; break }
            }
            if !matched { continue }
            // Confirm that what follows the tag name is a tag delimiter. `/` is
            // allowed in start tags because it's self-closing, but on the end-tag
            // side (skipUntilClosingTag) `/` is dropped from the boundary to match
            // HTML5 behavior (compatible with the old regex `</script\s*>`; does not
            // treat `</script/foo>` as a closing tag).
            let afterIndex = index + needed
            if afterIndex >= view.count { continue }
            let after = view[afterIndex]
            if after == ">" || after == "/" || after == "\n" || after == "\r"
                || CharacterSet.whitespaces.contains(after) {
                return BlockTagMatch(consumed: needed, tagName: tagScalars)
            }
        }
        return nil
    }

    /// Skip the block tag's contents and return the index after the **same-name**
    /// closing tag `</tag>`. `from` is the position right after the block tag name.
    ///
    /// Verifies the closing tag is **always the same name as the start tag**
    /// (case-insensitive). The old implementation broke out at the "first `</...>`",
    /// but for cases like `<script>document.write('</a>foo</script>')</script>` where
    /// another tag's closing form appears inside the script body, it wouldn't reach
    /// the real `</script>`, and the following part flowing to the LLM as plain text
    /// could be an entry point for prompt injection. Same-name matching closes this.
    private static func skipUntilClosingTag(_ view: [Unicode.Scalar], after from: Int, tagName: [Unicode.Scalar]) -> Int {
        let count = view.count
        let tagLen = tagName.count
        var index = from
        while index < count {
            // Look for `</`.
            if view[index] == "<", index + 1 < count, view[index + 1] == "/" {
                let nameStart = index + 2
                if nameStart + tagLen <= count {
                    var matched = true
                    for offset in 0 ..< tagLen
                        where lowerASCII(view[nameStart + offset]) != tagName[offset] {
                        matched = false
                        break
                    }
                    // Confirm that what follows the end tag is a tag delimiter
                    // (`>` / whitespace / newline). Per the HTML5 spec a `/` right
                    // after an end tag is a parse error (`</script/foo>` is not a
                    // closing tag). The old regex `</script\s*>` also didn't allow
                    // `/`, so match that.
                    if matched, nameStart + tagLen < count {
                        let after = view[nameStart + tagLen]
                        let isBoundary = after == ">" || after == "\n" || after == "\r"
                            || CharacterSet.whitespaces.contains(after)
                        if isBoundary {
                            // Skip to the terminating `>`. Also absorbs interleaved whitespace like `</script   >`.
                            var cursor = nameStart + tagLen
                            while cursor < count, view[cursor] != ">" {
                                cursor += 1
                            }
                            if cursor < count {
                                cursor += 1 // move past `>`
                            }
                            return cursor
                        }
                    }
                }
            }
            index += 1
        }
        return count
    }

    /// Skip to the tag's closing `>` in a **quote-aware** way and return the index
    /// after `>`. Ignores `>` inside `"..."` / `'...'` attribute values (per HTML5
    /// attribute value parsing).
    ///
    /// The old implementation was a naive `view[index] != ">"` loop, so a `>` inside
    /// a quoted attribute like `<a href="x>y">link</a>` would terminate early and
    /// wrongly pick up the following plain text. In a raw-text block
    /// (`<script data-x="</script>">...</script>`) it also led to an LLM injection
    /// path by mistaking a fake `</script>` inside the start tag's attribute value
    /// for the real closing tag. Both are closed by making this one helper quote-aware.
    private static func skipUntilClose(_ view: [Unicode.Scalar], from: Int) -> Int {
        let count = view.count
        var index = from
        var quote: Unicode.Scalar?
        while index < count {
            let scalar = view[index]
            if let active = quote {
                // Inside quotes: close on the same quote char. Ignore `>`.
                if scalar == active {
                    quote = nil
                }
            } else {
                if scalar == "\"" || scalar == "'" {
                    quote = scalar
                } else if scalar == ">" {
                    return index + 1
                }
            }
            index += 1
        }
        return count
    }

    /// Return the index after an occurrence of an arbitrary marker (e.g. `-->`). If
    /// the marker isn't found, advance to the end.
    private static func skipUntil(_ view: [Unicode.Scalar], from: Int, marker: String, markerLen: Int) -> Int {
        let markerScalars = Array(marker.unicodeScalars)
        var index = from
        while index + markerLen <= view.count {
            var matched = true
            for offset in 0 ..< markerLen where view[index + offset] != markerScalars[offset] {
                matched = false
                break
            }
            if matched {
                return index + markerLen
            }
            index += 1
        }
        return view.count
    }

    /// Whether the input position starts with the given prefix (case-sensitive is
    /// enough: only used to detect `<!--`).
    private static func matchPrefix(_ view: [Unicode.Scalar], at index: Int, prefix: String) -> Bool {
        let prefixScalars = Array(prefix.unicodeScalars)
        if index + prefixScalars.count > view.count { return false }
        for offset in 0 ..< prefixScalars.count where view[index + offset] != prefixScalars[offset] {
            return false
        }
        return true
    }

    /// Scalar-only lowercasing that converts ASCII uppercase to lowercase. Faster
    /// and with fewer side effects than calling `String.lowercased()` for tag-name
    /// comparison.
    private static func lowerASCII(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let value = scalar.value
        if value >= 0x41, value <= 0x5A {
            return Unicode.Scalar(value + 0x20) ?? scalar
        }
        return scalar
    }
}
