import Foundation
import LMWProtocol
import Network

/// Socket client for the app's CLI bridge. Owns the NWConnection, decodes
/// NDJSON frames on a private queue, and exposes server messages as an
/// AsyncStream. `lineBuffer` and `eventContinuation` are confined to `queue`
/// (all NWConnection callbacks land there), hence @unchecked Sendable.
final class LMWClient: @unchecked Sendable {
    enum ClientError: Error, LocalizedError {
        case connectFailed(String)

        var errorDescription: String? {
            switch self {
            case let .connectFailed(reason): return reason
            }
        }
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "lmw-client")
    private var lineBuffer = LMWLineBuffer()
    private var eventContinuation: AsyncStream<CLIServerMessage>.Continuation?
    /// Whether `connect()`'s continuation has been resumed. Queue-confined
    /// (stateUpdateHandler runs on `queue`).
    private var connectResumed = false
    let events: AsyncStream<CLIServerMessage>

    init() {
        connection = NWConnection(
            to: .unix(path: LMWProtocol.socketURL.path),
            using: .tcp
        )
        var continuation: AsyncStream<CLIServerMessage>.Continuation!
        events = AsyncStream { continuation = $0 }
        eventContinuation = continuation
    }

    /// Resolves once the socket is ready, throws if it cannot be reached
    /// (most commonly: the Mac app is not running).
    func connect() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if !self.connectResumed {
                        self.connectResumed = true
                        self.receiveNext()
                        cont.resume()
                    }
                case let .waiting(error), let .failed(error):
                    // For a Unix socket, `.waiting` means the path is missing
                    // or refusing — there is nothing to wait for.
                    if !self.connectResumed {
                        self.connectResumed = true
                        cont.resume(throwing: ClientError.connectFailed(error.localizedDescription))
                        self.connection.cancel()
                    } else {
                        self.finish()
                    }
                case .cancelled:
                    if self.connectResumed {
                        self.finish()
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    /// Awaits local processing of the frame so e.g. `bye` is flushed before
    /// the process exits.
    func send(_ message: CLIClientMessage) async {
        guard let data = try? LMWProtocol.encodeFrame(message) else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            connection.send(content: data, completion: .contentProcessed { _ in
                cont.resume()
            })
        }
    }

    func close() {
        connection.cancel()
    }

    // MARK: - Receive (queue-confined)

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                guard let lines = self.lineBuffer.append(data) else {
                    self.finish()
                    return
                }
                for line in lines where !line.isEmpty {
                    if let message = try? LMWProtocol.decoder().decode(CLIServerMessage.self, from: line) {
                        self.eventContinuation?.yield(message)
                    }
                }
            }
            if isComplete || error != nil {
                self.finish()
                return
            }
            self.receiveNext()
        }
    }

    private func finish() {
        eventContinuation?.finish()
        eventContinuation = nil
        connection.cancel()
    }
}
