import Foundation

@MainActor
public final class ServerHealthMonitor {
    public static let shared = ServerHealthMonitor()

    private var monitors: [String: MonitorState] = [:]
    private let maxFailures = 3

    private struct MonitorState {
        var timer: Timer?
        var consecutiveFailures: Int = 0
        var generation: Int = 0
        var healthURL: String
        var callback: @Sendable (Bool) -> Void
    }

    public init() {}

    // MARK: - Single Monitor (legacy, used by ProcessManager)

    public func startMonitoring(url: String = "http://localhost:8080/health", onStatusChange: @escaping @Sendable (Bool) -> Void) {
        startMonitoring(id: "__llm_server__", url: url, onStatusChange: onStatusChange)
    }

    public func stopMonitoring() {
        stopMonitoring(id: "__llm_server__")
    }

    // MARK: - Multi Monitor

    public func startMonitoring(id: String, url: String, onStatusChange: @escaping @Sendable (Bool) -> Void) {
        stopMonitoring(id: id)

        let generation = (monitors[id]?.generation ?? 0) + 1
        var state = MonitorState(healthURL: url, callback: onStatusChange)
        state.generation = generation

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            Task { @MainActor in
                self?.checkHealth(id: id, generation: generation)
            }
        }

        state.timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkHealth(id: id, generation: generation)
            }
        }

        monitors[id] = state
    }

    public func stopMonitoring(id: String) {
        monitors[id]?.timer?.invalidate()
        monitors.removeValue(forKey: id)
    }

    public func stopAll() {
        for (id, _) in monitors {
            stopMonitoring(id: id)
        }
    }

    private func checkHealth(id: String, generation: Int) {
        guard let state = monitors[id], state.generation == generation else { return }
        guard let url = URL(string: state.healthURL) else { return }

        URLSession.shared.dataTask(with: url) { [weak self] _, response, error in
            Task { @MainActor in
                guard let self, var currentState = self.monitors[id], currentState.generation == generation else { return }

                let healthy = (error == nil && response != nil)
                if healthy {
                    currentState.consecutiveFailures = 0
                    self.monitors[id] = currentState
                    currentState.callback(true)
                } else {
                    currentState.consecutiveFailures += 1
                    self.monitors[id] = currentState
                    if currentState.consecutiveFailures >= self.maxFailures {
                        currentState.callback(false)
                    }
                }
            }
        }.resume()
    }
}
