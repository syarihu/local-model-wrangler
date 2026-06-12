import Foundation
import LMWProtocol
import Network

/// Unix-domain-socket listener that lets the `lmw` terminal client drive the
/// in-app chat (Docker Desktop model: the app is the always-running daemon,
/// the CLI is a thin front-end).
///
/// Socket: `~/.local-model-wrangler/cli.sock`, parent dir 0700 / socket 0600 —
/// filesystem permissions are the authentication boundary (same user only).
@MainActor
final class CLIBridgeServer {
    static let shared = CLIBridgeServer()

    private var listener: NWListener?
    private var connections: [CLIBridgeConnection] = []
    private let queue = DispatchQueue(label: "cli-bridge-server")

    private init() {}

    func start() {
        guard listener == nil else { return }
        let socketPath = LMWProtocol.socketURL.path
        do {
            try prepareSocketDirectory()
            // A socket file left behind by a crashed app blocks bind; it is
            // dead by definition (no other process serves this path).
            unlink(socketPath)

            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.unix(path: socketPath)
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params)
            self.listener = listener

            listener.stateUpdateHandler = { state in
                Task { @MainActor in
                    switch state {
                    case .ready:
                        // Tighten to owner-only after bind.
                        chmod(socketPath, 0o600)
                    case let .failed(error):
                        NSLog("CLIBridgeServer: listener failed: \(error.localizedDescription)")
                        CLIBridgeServer.shared.stop()
                    default:
                        break
                    }
                }
            }
            listener.newConnectionHandler = { [queue] connection in
                Task { @MainActor in
                    CLIBridgeServer.shared.accept(connection, queue: queue)
                }
            }
            listener.start(queue: queue)
        } catch {
            NSLog("CLIBridgeServer: failed to start: \(error.localizedDescription)")
            listener = nil
        }
    }

    func stop() {
        for connection in connections {
            connection.close(notifyClient: true)
        }
        connections.removeAll()
        listener?.cancel()
        listener = nil
        unlink(LMWProtocol.socketURL.path)
    }

    private func accept(_ nwConnection: NWConnection, queue: DispatchQueue) {
        let connection = CLIBridgeConnection(connection: nwConnection, queue: queue) { [weak self] closed in
            self?.connections.removeAll { $0 === closed }
        }
        connections.append(connection)
    }

    private func prepareSocketDirectory() throws {
        let dir = LMWProtocol.socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }
}
