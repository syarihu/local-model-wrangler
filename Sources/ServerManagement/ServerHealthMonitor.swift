import Foundation

@MainActor
public final class ServerHealthMonitor {
    public static let shared = ServerHealthMonitor()

    private var monitors: [String: MonitorState] = [:]
    private let maxFailures = 3
    /// Never reused, so that a late response to a replaced monitor is dropped.
    private var lastGeneration = 0

    private struct MonitorState {
        var timer: Timer?
        var consecutiveFailures: Int = 0
        var generation: Int = 0
        var healthURL: String
        var treats503AsLoading: Bool
        var callback: @Sendable (Bool) -> Void
    }

    public init() {}

    // MARK: - Single Monitor (legacy, used by ProcessManager)

    public func startMonitoring(
        url: String = "http://localhost:8080/health",
        treats503AsLoading: Bool = false,
        onStatusChange: @escaping @Sendable (Bool) -> Void
    ) {
        startMonitoring(id: "__llm_server__", url: url, treats503AsLoading: treats503AsLoading, onStatusChange: onStatusChange)
    }

    public func stopMonitoring() {
        stopMonitoring(id: "__llm_server__")
    }

    // MARK: - Multi Monitor

    public func startMonitoring(
        id: String,
        url: String,
        treats503AsLoading: Bool = false,
        onStatusChange: @escaping @Sendable (Bool) -> Void
    ) {
        stopMonitoring(id: id)

        lastGeneration += 1
        let generation = lastGeneration
        var state = MonitorState(healthURL: url, treats503AsLoading: treats503AsLoading, callback: onStatusChange)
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

    enum Reading: Equatable {
        case healthy
        case loading
        case unreachable
    }

    /// Any HTTP response counts as healthy, except that llama-server answers
    /// 503 while it is still loading the model.
    nonisolated static func reading(reachable: Bool, statusCode: Int?, treats503AsLoading: Bool) -> Reading {
        guard reachable else { return .unreachable }
        return treats503AsLoading && statusCode == 503 ? .loading : .healthy
    }

    private func checkHealth(id: String, generation: Int) {
        guard let state = monitors[id], state.generation == generation else { return }
        guard let url = URL(string: state.healthURL) else { return }

        URLSession.shared.dataTask(with: url) { [weak self] _, response, error in
            Task { @MainActor in
                guard let self, var currentState = self.monitors[id], currentState.generation == generation else { return }

                switch Self.reading(
                    reachable: error == nil && response != nil,
                    statusCode: (response as? HTTPURLResponse)?.statusCode,
                    treats503AsLoading: currentState.treats503AsLoading
                ) {
                case .healthy:
                    currentState.consecutiveFailures = 0
                    self.monitors[id] = currentState
                    currentState.callback(true)
                case .loading:
                    // Alive but not ready: neither a success nor a failure.
                    currentState.consecutiveFailures = 0
                    self.monitors[id] = currentState
                case .unreachable:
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
