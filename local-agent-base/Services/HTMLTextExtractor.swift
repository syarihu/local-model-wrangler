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
    /// `extractText` 入力の最大 scalar 数。`web_fetch` の curl 側 5MB cap と
     /// 揃える。raw HTML が cap を超える場合は冒頭だけ処理して残りは捨てる
     /// (truncated 表示は呼び出し側の責務)。`web_fetch` 経路では既に curl 側で
     /// 同等のガードが効いているが、HTMLTextExtractor を別経路で再利用したとき
     /// に DoS にならないよう extractText 単独でも cap を持つ。
     /// 外部から書き換えられる必要はないので private に閉じる。
    private static let maxInputScalars = 5 * 1024 * 1024

    static func extractText(html: String) -> String {
        let scalars = html.unicodeScalars
        // cap を超えた入力は先頭 maxInputScalars だけを処理対象にする。
        // `Array(scalars)` 展開前に切るのでメモリピークも cap 相当に抑える。
        let endIndex: String.UnicodeScalarView.Index = {
            if let limit = scalars.index(scalars.startIndex, offsetBy: maxInputScalars, limitedBy: scalars.endIndex) {
                return limit
            }
            return scalars.endIndex
        }()
        let view = Array(scalars[scalars.startIndex ..< endIndex])
        let count = view.count
        // truncate 後の scalar 数を基準に予約。truncate 前の `html.count` を
        // 使うと cap 超過入力で過大予約になる。
        var output = ""
        output.reserveCapacity(count / 2)
        var index = 0
        while index < count {
            let scalar = view[index]
            if scalar == "<" {
                // タグ / コメント開始。次の文字を見て分岐。
                if let match = matchBlockTag(view, at: index) {
                    // <script> / <style> / <noscript> 開始。
                    // **重要**: 開始タグ自身の closing `>` を **quote-aware** に
                    // 越えてから raw-text block の閉じタグ探索に入る。これを
                    // 怠ると `<script data-x="</script>">alert(1)</script>` の
                    // ような「開始タグの属性値内に偽 `</script>`」を本物の閉じ
                    // タグと誤認して block skip が早期終了し、後続の `alert(1)`
                    // が plain text として LLM に流れる injection 経路ができる。
                    let afterStart = skipUntilClose(view, from: index + match.consumed)
                    index = skipUntilClosingTag(view, after: afterStart, tagName: match.tagName)
                    output.append(" ")
                    continue
                }
                if matchPrefix(view, at: index, prefix: "<!--") {
                    // コメント終わりまで skip。
                    index = skipUntil(view, from: index + 4, marker: "-->", markerLen: 3)
                    output.append(" ")
                    continue
                }
                // 普通のタグ。`>` まで quote-aware に skip。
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

    /// ブロックタグ table。`<` 込みの長さ計算で使う scalar 配列を予め作っておく
     /// ことで、`String → Character → Unicode.Scalar` の経路を踏まずに per-scalar
     /// 比較できる。tag 名追加時はここに 1 行足すだけで全 helper に反映される。
    private static let blockTagTable: [(name: String, scalars: [Unicode.Scalar])] = {
        let names = ["script", "style", "noscript"]
        return names.map { name in
            (name: name, scalars: Array(name.unicodeScalars))
        }
    }()

    private struct BlockTagMatch {
        /// `<scriptX...` の `X` 位置までの consumed 量 (= `<` + tag 名)。
        let consumed: Int
        /// 同名閉じ tag 照合用の lowercase tag 名。
        let tagName: [Unicode.Scalar]
    }

    /// `index` 位置から始まるブロックタグ (`<script` / `<style` / `<noscript`) を検出。
    /// 一致したら consumed 量と tag 名を返す。case-insensitive。
    private static func matchBlockTag(_ view: [Unicode.Scalar], at index: Int) -> BlockTagMatch? {
        for (_, tagScalars) in blockTagTable {
            // `<` の次のバイトから tag 名 + 区切り (空白 / `>` / `/`) をマッチ。
            let needed = tagScalars.count + 1 // `<` を含めた長さ
            if index + needed > view.count { continue }
            // `<` 自体は呼び出し側で確認済み。tag 名を case-insensitive で比較。
            var matched = true
            for offset in 0 ..< tagScalars.count {
                let lowerScalar = lowerASCII(view[index + 1 + offset])
                if lowerScalar != tagScalars[offset] { matched = false; break }
            }
            if !matched { continue }
            // tag 名直後が tag 区切りであることを確認。`/` は self-closing
            // のため start tag では許可するが、end tag 側 (skipUntilClosingTag)
            // は HTML5 の挙動に合わせて `/` を境界から外す (旧 regex
            // `</script\s*>` 互換、`</script/foo>` を閉じ tag 扱いしない)。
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

    /// ブロックタグの中身を skip して **同名** 終了タグ `</tag>` の後ろの
     /// インデックスを返す。`from` はブロックタグ名直後の位置。
     ///
     /// 閉じ tag は **必ず開始 tag と同名** (case-insensitive) であることを照合する。
     /// 旧実装は「最初の `</...>`」で抜けていたが、`<script>document.write('</a>foo</script>')</script>`
     /// のように script body 内で別 tag の閉じ表現が出現するケースで本物の
     /// `</script>` まで届かず、続く部分が plain text として LLM へ流れる
     /// LLM プロンプトインジェクションの入口になりうる。同名照合で塞ぐ。
    private static func skipUntilClosingTag(_ view: [Unicode.Scalar], after from: Int, tagName: [Unicode.Scalar]) -> Int {
        let count = view.count
        let tagLen = tagName.count
        var index = from
        while index < count {
            // `</` を探す。
            if view[index] == "<", index + 1 < count, view[index + 1] == "/" {
                let nameStart = index + 2
                if nameStart + tagLen <= count {
                    var matched = true
                    for offset in 0 ..< tagLen
                        where lowerASCII(view[nameStart + offset]) != tagName[offset] {
                        matched = false
                        break
                    }
                    // end tag 直後が tag 区切り (`>` / 空白 / 改行) であることを
                    // 確認する。HTML5 仕様で end tag に `/` 直後は parse error
                    // 扱い (`</script/foo>` は閉じ tag とみなさない)。旧 regex
                    // `</script\s*>` も `/` を許可していなかったので、それに揃える。
                    if matched, nameStart + tagLen < count {
                        let after = view[nameStart + tagLen]
                        let isBoundary = after == ">" || after == "\n" || after == "\r"
                            || CharacterSet.whitespaces.contains(after)
                        if isBoundary {
                            // 終端 `>` まで skip。`</script   >` のような空白挟みも吸収。
                            var cursor = nameStart + tagLen
                            while cursor < count, view[cursor] != ">" {
                                cursor += 1
                            }
                            if cursor < count {
                                cursor += 1 // `>` の次へ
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

    /// **quote-aware** にタグの closing `>` までを skip して、`>` の次の
     /// インデックスを返す。属性値の `"..."` / `'...'` 中の `>` は無視する
     /// (HTML5 attribute value parsing 準拠)。
     ///
     /// 旧実装は素朴な `view[index] != ">"` ループだったため、
     /// `<a href="x>y">link</a>` のような quoted attribute 中の `>` で早期
     /// 終了し、後続の plain text を不正に拾う問題があった。さらに raw-text
     /// block (`<script data-x="</script>">...</script>`) では「開始タグの
     /// 属性値内の偽 `</script>`」を本物の閉じタグと誤認する LLM injection
     /// 経路にも繋がっていた。両方を 1 つの helper の quote-aware 化で塞ぐ。
    private static func skipUntilClose(_ view: [Unicode.Scalar], from: Int) -> Int {
        let count = view.count
        var index = from
        var quote: Unicode.Scalar?
        while index < count {
            let scalar = view[index]
            if let active = quote {
                // quoted 内: 同じ quote 文字で閉じる。`>` は ignore。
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
