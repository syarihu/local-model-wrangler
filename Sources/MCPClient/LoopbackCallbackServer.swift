import Foundation
import Network

/// One-shot loopback HTTP server used to receive an OAuth redirect on
/// `http://127.0.0.1:<port>/callback`. Listens on an ephemeral port, accepts a
/// single GET request, parses its query string, replies with a small HTML page,
/// then tears itself down.
///
/// The app is not sandboxed, so binding a localhost listener needs no entitlement.
public final class LoopbackCallbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "oauth-callback-server")

    /// Guards single-delivery of the result across the accept handler and timeout.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[String: String], Error>?
    private var finished = false
    /// Result that arrived before `waitForCallback()` installed its continuation
    /// (the browser redirect can land first), buffered for the late waiter.
    private var pendingResult: Result<[String: String], Error>?
    private var startContinuation: CheckedContinuation<Int, Error>?

    public nonisolated(unsafe) static var htmlResponseProvider: @Sendable () -> String = {
        """
        <!doctype html><html><head><meta charset="utf-8"><title>Authorization Successful</title></head>
        <body style="font-family:-apple-system,sans-serif;text-align:center;padding-top:60px">
        <h2>Authorization Successful</h2><p>You can close this tab and return to the app.</p></body></html>
        """
    }

    public enum CallbackError: Error, LocalizedError, Sendable {
        case timedOut
        case listenerFailed(String)

        /// Localization hook. The app target installs an `L10n`-backed renderer at
        /// launch; this module can't reach the app's string catalog, so it ships the
        /// English text below as the fallback.
        public nonisolated(unsafe) static var messageProvider: (@Sendable (CallbackError) -> String?)?

        public var errorDescription: String? {
            if let localized = Self.messageProvider?(self) { return localized }
            switch self {
            case .timedOut: return "OAuth callback timed out"
            case let .listenerFailed(msg): return "OAuth callback listener failed: \(msg)"
            }
        }
    }

    public init() throws {
        let params = NWParameters.tcp
        // Loopback only.
        params.requiredInterfaceType = .loopback
        listener = try NWListener(using: params)
    }

    /// Start listening and return the bound port. Must be called before
    /// `waitForCallback()`.
    public func start() async throws -> Int {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
            lock.lock()
            startContinuation = cont
            lock.unlock()

            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if let port = self.listener.port?.rawValue {
                        self.resumeStart(.success(Int(port)))
                    }
                case let .failed(error):
                    self.resumeStart(.failure(CallbackError.listenerFailed(error.localizedDescription)))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        }
    }

    /// Resume the `start()` continuation exactly once.
    private func resumeStart(_ result: Result<Int, Error>) {
        lock.lock()
        let cont = startContinuation
        startContinuation = nil
        lock.unlock()
        guard let cont else { return }
        switch result {
        case let .success(port): cont.resume(returning: port)
        case let .failure(error): cont.resume(throwing: error)
        }
    }

    /// Await the redirect's query parameters (e.g. `code`, `state`). Times out
    /// after `timeout` seconds. The listener is cancelled on completion.
    public func waitForCallback(timeout: TimeInterval = 300) async throws -> [String: String] {
        defer { listener.cancel() }
        return try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if let buffered = pendingResult {
                pendingResult = nil
                lock.unlock()
                Self.resume(cont, with: buffered)
                return
            }
            if finished {
                lock.unlock()
                cont.resume(throwing: CallbackError.timedOut)
                return
            }
            continuation = cont
            lock.unlock()

            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.complete(.failure(CallbackError.timedOut))
            }
        }
    }

    // MARK: - Connection handling

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self else { return }
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let query = Self.parseQuery(fromRequestLine: request)

            let body = Self.htmlResponseProvider()
            let response = """
            HTTP/1.1 200 OK\r
            Content-Type: text/html; charset=utf-8\r
            Content-Length: \(body.utf8.count)\r
            Connection: close\r
            \r
            \(body)
            """
            connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })

            self.complete(.success(query))
        }
    }

    /// Deliver the result exactly once. With no waiter installed yet, buffer it
    /// instead of dropping it.
    private func complete(_ result: Result<[String: String], Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let cont = continuation
        continuation = nil
        if cont == nil { pendingResult = result }
        lock.unlock()

        guard let cont else { return }
        Self.resume(cont, with: result)
    }

    private static func resume(
        _ cont: CheckedContinuation<[String: String], Error>,
        with result: Result<[String: String], Error>
    ) {
        switch result {
        case let .success(value): cont.resume(returning: value)
        case let .failure(error): cont.resume(throwing: error)
        }
    }

    /// Pull `?key=value&...` out of the HTTP request line
    /// (`GET /callback?code=...&state=... HTTP/1.1`).
    private static func parseQuery(fromRequestLine request: String) -> [String: String] {
        guard let firstLine = request.split(separator: "\r\n", omittingEmptySubsequences: true).first else { return [:] }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return [:] }
        let path = String(parts[1])
        guard let qIndex = path.firstIndex(of: "?") else { return [:] }
        let queryString = String(path[path.index(after: qIndex)...])

        var result: [String: String] = [:]
        for pair in queryString.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawKey = kv.first else { continue }
            let key = String(rawKey).removingPercentEncoding ?? String(rawKey)
            let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            result[key] = value
        }
        return result
    }
}
