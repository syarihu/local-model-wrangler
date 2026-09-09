import Foundation
@testable import ToolDomain

actor TestContextLock {
    static let shared = TestContextLock()

    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func lock() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func unlock() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isLocked = false
        }
    }

    func withContext<T: Sendable>(
        _ env: ToolEnvironment,
        operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        await lock()
        defer { unlock() }
        let previous = ToolContext.current
        ToolContext.current = env
        defer { ToolContext.current = previous }
        return try await operation()
    }
}
