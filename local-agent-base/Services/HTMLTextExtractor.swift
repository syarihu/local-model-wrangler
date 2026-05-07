import Foundation

/// HTML / charset / MIME に関する best-effort text extraction を提供する
/// 名前空間。`web_fetch` と将来の他ツールで再利用するために
/// `BuiltinWebFetchTool` から切り出した。
///
/// 各メソッドは pure function で副作用なし。HTML parser を持ち込まず正規表現
/// + state machine の組み合わせで対応するのは、外部依存を増やさない方針 +
/// この用途の出力は LLM が読む best-effort plain text で十分という設計判断。
enum HTMLTextExtractor {
    enum DecodeResult {
        case success(String)
        case failure(String)
    }

    /// MIME prefix が text 系 allowlist に含まれるか判定する。Content-Type の
    /// charset 修飾は除外して prefix だけ比較する (例: `text/html; charset=...`)。
    static func isMimeAllowed(contentType: String, allowedPrefixes: [String]) -> Bool {
        let lower = contentType.lowercased()
        return allowedPrefixes.contains { lower.hasPrefix($0) }
    }

    /// Content-Type が HTML 系 (text/html / application/xhtml+xml) か判定する。
    static func isHTMLContentType(_ contentType: String) -> Bool {
        let lower = contentType.lowercased()
        return lower.hasPrefix("text/html") || lower.hasPrefix("application/xhtml+xml")
    }

    /// Content-Type ヘッダから charset 値を抽出する。`text/html; charset=Shift_JIS`
    /// のような形式に対応。引用符付き値も `"` を除去して返す。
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

    /// レスポンス body を文字列にデコードする。
    /// 優先順位:
    ///   1. Content-Type の charset 指定
    ///   2. HTML `<meta charset>` sniff (HTML5 / HTML4 両対応)
    ///   3. UTF-8 / Shift_JIS / EUC-JP / ISO-2022-JP / ISO-Latin1 fallback
    /// ISO-Latin1 はどんなバイト列も decode できるので最後の保険として常に成功する。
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

    /// HTML を best-effort で plain text に変換する。state machine の 1 パスで
    /// 走査することで、regex 5 連発の旧実装にあった catastrophic backtracking
    /// リスクと O(n)*5 の計算量を回避する。
    /// 処理:
    /// - `<script>` / `<style>` / `<noscript>` ブロックは中身ごと丸ごと無視
    /// - `<!-- ... -->` コメントは無視
    /// - 残りのタグは `>` まで skip して空白に置換
    /// - HTML エンティティ (`&amp;` 等) と数値参照 (`&#nnn;` / `&#xHH;`) を decode
    /// - 連続空白を 1 つに畳む
    static func extractText(html: String) -> String {
        var output = ""
        output.reserveCapacity(html.count / 2)
        let view = Array(html.unicodeScalars)
        let count = view.count
        var index = 0
        while index < count {
            let scalar = view[index]
            if scalar == "<" {
                // タグ / コメント開始。次の文字を見て分岐。
                if let blockTagLen = matchBlockTag(view, at: index) {
                    // <script> / <style> / <noscript> 開始。閉じタグまで skip。
                    index = skipUntilClosingTag(view, after: index + blockTagLen, blockTagLen: blockTagLen)
                    output.append(" ")
                    continue
                }
                if matchPrefix(view, at: index, prefix: "<!--") {
                    // コメント終わりまで skip。
                    index = skipUntil(view, from: index + 4, marker: "-->", markerLen: 3)
                    output.append(" ")
                    continue
                }
                // 普通のタグ。`>` まで skip。
                index = skipUntilClose(view, from: index + 1)
                output.append(" ")
                continue
            }
            output.unicodeScalars.append(scalar)
            index += 1
        }
        // entity decode (主要なものだけ)。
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
        // 連続空白 / 制御 / NBSP を 1 つの space に畳む。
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

    /// `<meta ...>` タグ全体を切り出す regex (file-scope に hoist して 1 度だけ
    /// compile する)。
    private static let metaTagRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "<meta\\s+([^>]*)>",
        options: [.caseInsensitive]
    )
    /// HTML5 standalone 宣言 (`<meta charset="utf-8">`) の charset 抽出。先頭か
    /// 空白の直後の `charset=` のみ拾い、`content="...; charset=..."` の中身は
    /// 拾わない。
    private static let standaloneCharsetRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?:^|\\s)charset\\s*=\\s*[\"']?([\\w\\-]+)",
        options: [.caseInsensitive]
    )
    /// HTML4 http-equiv 宣言 (`<meta http-equiv="Content-Type" content="...; charset=Shift_JIS">`)
    /// の `content=...` 値内の charset 抽出。
    private static let contentCharsetRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "content\\s*=\\s*[\"']?[^\"'>]*charset\\s*=\\s*([\\w\\-]+)",
        options: [.caseInsensitive]
    )
    /// 属性名 `content=` の存在判定 (境界を考慮、`data-content=` を弾く)。
    private static let contentAttrRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?:^|\\s)content\\s*=",
        options: [.caseInsensitive]
    )
    /// 属性名 `http-equiv=` の存在判定 (境界を考慮、`http-equiv-foo=` を弾く)。
    private static let httpEquivAttrRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?:^|\\s)http-equiv\\s*=",
        options: [.caseInsensitive]
    )

    /// HTML 本文先頭から charset 宣言を sniff する。先頭 1024 バイトだけを
    /// ISO-Latin1 (lossless) で読んで <meta> タグを順に走査し、文書中で最初に
    /// 出現した有効な charset 宣言を返す。
    /// 形式判別はタグごとに `content=` / `http-equiv=` 属性の有無で行い、形式に
    /// 対応した regex でだけ抽出する (HTML5 standalone と HTML4 http-equiv の
    /// 責務分離)。属性名判定は境界 regex で `data-content=` 等の誤検知を避ける。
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

    /// HTML 数値文字参照 (`&#nnn;` / `&#xHH;`) を Unicode scalar に decode する。
    /// surrogate range (D800-DFFF) は `Unicode.Scalar(value)` が nil を返すので
    /// 自動的にスキップ (= 出力に含めない)。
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

    /// `index` 位置から始まるブロックタグ (`<script` / `<style` / `<noscript`) を検出。
    /// 一致したらそのタグ名の長さ (= `<` 含む文字数。case-insensitive) を返す。
    private static func matchBlockTag(_ view: [Unicode.Scalar], at index: Int) -> Int? {
        let blockTags = ["script", "style", "noscript"]
        for tag in blockTags {
            // `<` の次のバイトから tag 名 + 区切り (空白 / `>` / `/`) をマッチ。
            let needed = tag.count + 1 // `<` を含めた長さ
            if index + needed > view.count { continue }
            // `<` 自体は呼び出し側で確認済み。tag 名を case-insensitive で比較。
            var matched = true
            for (offset, char) in tag.enumerated() {
                let scalar = view[index + 1 + offset]
                let lowerScalar = lowerASCII(scalar)
                if lowerScalar != char.unicodeScalars.first { matched = false; break }
            }
            if !matched { continue }
            // tag 名直後が tag 区切りであることを確認。
            let afterIndex = index + needed
            if afterIndex >= view.count { continue }
            let after = view[afterIndex]
            if after == ">" || CharacterSet.whitespaces.contains(after)
                || after == "/" || after == "\n" || after == "\r" {
                return needed
            }
        }
        return nil
    }

    /// ブロックタグの中身を skip して終了タグ `</tag>` の後ろのインデックスを返す。
    /// `from` はブロックタグ名直後の位置。検索キーは tag 長から逆算した `</`。
    private static func skipUntilClosingTag(_ view: [Unicode.Scalar], after from: Int, blockTagLen _: Int) -> Int {
        // blockTagLen は `<` 込みの tag 長 (例: `<script` で 7)。閉じ tag は
        // `</script>` のように同名で追ってくる。tag 名は from から `<` を逆算
        // して再構築するのは煩雑なので、ここでは「次の `</` を探して、その後ろを
        // tag 名と照合する」方式にする。
        var index = from
        while index < view.count {
            if view[index] == "<", index + 1 < view.count, view[index + 1] == "/" {
                // 閉じ tag 候補。`</tag>` の終端 `>` までスキップ。
                let closeStart = index
                while index < view.count, view[index] != ">" {
                    index += 1
                }
                if index < view.count {
                    index += 1 // `>` の次へ
                }
                // ブロックタグの中身に偽の `</...>` が混ざっていることはほぼ無い
                // (script / style / noscript は閉じ tag を 1 つ持つだけのことが多い)
                // ので、最初の `</...>` で抜ける単純化を採用。完璧ではないが
                // best-effort。
                _ = closeStart
                return index
            }
            index += 1
        }
        return index
    }

    /// 通常タグ用: `>` までを skip して、`>` の次のインデックスを返す。
    private static func skipUntilClose(_ view: [Unicode.Scalar], from: Int) -> Int {
        var index = from
        while index < view.count, view[index] != ">" {
            index += 1
        }
        if index < view.count {
            index += 1
        }
        return index
    }

    /// 任意のマーカー (e.g. `-->`) 出現後のインデックスを返す。マーカーが見つから
    /// なければ end まで進む。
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

    /// 入力位置が指定 prefix で始まるか (case-sensitive で十分: `<!--` のみ判定用)。
    private static func matchPrefix(_ view: [Unicode.Scalar], at index: Int, prefix: String) -> Bool {
        let prefixScalars = Array(prefix.unicodeScalars)
        if index + prefixScalars.count > view.count { return false }
        for offset in 0 ..< prefixScalars.count where view[index + offset] != prefixScalars[offset] {
            return false
        }
        return true
    }

    /// ASCII 大文字を小文字に変換する scalar 限定の lower 化。タグ名比較で
    /// `String.lowercased()` を呼ぶより高速で副作用が少ない。
    private static func lowerASCII(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let value = scalar.value
        if value >= 0x41, value <= 0x5A {
            return Unicode.Scalar(value + 0x20) ?? scalar
        }
        return scalar
    }
}
