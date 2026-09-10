import Foundation
import NaturalLanguage

/// Asynchronously generates and sanitizes concise titles for chat sessions.
public enum SessionTitleGenerator: Sendable {
    /// Issues an auxiliary call to the local LLM to generate a short title for the session.
    public static func requestSessionTitle(
        baseURL: URL,
        modelName: String,
        userMessage: String,
        originalUserMessage: String,
        urlSession: URLSession = .shared
    ) async -> String? {
        // If the input is too long the summarization cost balloons, so pass only
        // the beginning.
        let snippet = String(userMessage.prefix(800))
        // Generate the title in the same language the user wrote in, matching the
        // chat reply-language policy. Detect from the request text; the Japanese
        // branch keeps the prompt tuned on-device for the 4B title model, and
        // anything else falls back to a concise English prompt.
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(snippet)
        let systemPrompt: String
        if recognizer.dominantLanguage == .japanese {
            systemPrompt = """
            あなたはチャットセッションのタイトル生成器です。
            ユーザーの最初の依頼内容から、最大20文字の簡潔な日本語タイトルを 1 行だけ返してください。
            - 記号・絵文字・かぎ括弧・前置き・末尾の句読点は付けない
            - 体言止めで、依頼の主題が分かるようにする
            - 出力はタイトル本体のみ
            """
        } else {
            systemPrompt = """
            You are a chat session title generator.
            From the user's first request, return a single concise English title of at most 5 words on one line.
            - No symbols, emoji, quotes, preamble, or trailing punctuation
            - Use a short noun phrase that conveys the topic of the request
            - Output only the title text
            """
        }
        let body: [String: Any] = [
            "max_tokens": 40,
            "messages": [
                ["content": systemPrompt, "role": "system"],
                ["content": snippet, "role": "user"]
            ],
            "model": modelName,
            "stream": false,
            "temperature": 0.2
        ]
        // CLAUDE.md convention: pin dict key order with `.sortedKeys`.
        guard let bodyData = try? JSONSerialization.data(
            withJSONObject: body,
            options: [.sortedKeys]
        ) else { return nil }

        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData
        request.timeoutInterval = 30

        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let message = first["message"] as? [String: Any],
                  let content = message["content"] as? String else { return nil }
            return sanitizeGeneratedTitle(content, originalUserMessage: originalUserMessage)
        } catch {
            return nil
        }
    }

    /// Cleans the string the LLM returned into a one-line title of at most 30
    /// characters with no extraneous symbols. On failure (empty, format
    /// collapse, verbatim input copy, etc.) returns nil and treats it as
    /// `.failed`.
    public static func sanitizeGeneratedTitle(
        _ raw: String,
        originalUserMessage: String
    ) -> String? {
        // Remove the reasoning block for models that emit `<think>...</think>`.
        var text = raw
        while let openRange = text.range(of: "<think>"),
              let closeRange = text.range(of: "</think>") {
            text.removeSubrange(openRange.lowerBound ..< closeRange.upperBound)
        }
        if let openRange = text.range(of: "<think>") {
            // Unclosed <think> tag caused by token cutoff (e.g. max_tokens reached during thinking).
            text.removeSubrange(openRange.lowerBound ..< text.endIndex)
        }

        // Format-collapse detection: Markdown headings or explanatory-text-like
        // output can't be salvaged. Reject patterns that are multi-line and start
        // with a Markdown symbol.
        let trimmedRaw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNewline = trimmedRaw.contains("\n")
        let startsLikeMarkdown = trimmedRaw.hasPrefix("##") ||
            trimmedRaw.hasPrefix("**") ||
            trimmedRaw.hasPrefix("# ") ||
            trimmedRaw.hasPrefix("---")
        if hasNewline, startsLikeMarkdown { return nil }

        // System-prompt leakage detection: observed cases on both 4B/1B where
        // characteristic words from the system prompt bleed into the output.
        let promptLeakageMarkers = [
            "タイトル生成器",
            "簡潔な日本語タイトル",
            "title generator",
            "concise English title"
        ]
        for marker in promptLeakageMarkers where trimmedRaw.contains(marker) {
            let isLeakage = trimmedRaw == marker
                || trimmedRaw.hasPrefix(marker)
                || hasNewline
            if isLeakage { return nil }
        }

        // Take the first non-empty line.
        let firstLine = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        // Strip leading text and symbols.
        let strip = CharacterSet(charactersIn: "「」『』\"'`*_# 　：:。、.")
        var trimmed = firstLine.trimmingCharacters(in: strip)
        // Strip a "タイトル: xxx" / "Title: xxx" style prefix.
        if let colon = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }),
           trimmed.distance(from: trimmed.startIndex, to: colon) <= 6 {
            trimmed = String(trimmed[trimmed.index(after: colon)...])
                .trimmingCharacters(in: strip)
        }
        guard !trimmed.isEmpty else { return nil }

        // Verbatim-input detection: if overlap between title candidate and input
        // is 80% or more, regard summarization as failed.
        let normalizedInput = originalUserMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedInput.count >= 12, trimmed.count >= 12 {
            let inputPrefix = String(normalizedInput.prefix(min(trimmed.count, normalizedInput.count)))
            if trimmed.hasPrefix(inputPrefix) { return nil }
        }

        if trimmed.count > 30 {
            trimmed = String(trimmed.prefix(30))
        }
        return trimmed
    }
}
