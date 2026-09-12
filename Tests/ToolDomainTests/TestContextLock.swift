import Foundation
@testable import ToolDomain

extension ToolEnvironment {
    /// Environment that lets every scope and approval check through.
    ///
    /// ToolDomain fails closed when `scopeChecker` / `approvalHandler` are unset
    /// (see `ToolHelpers.ensurePathInScope`), so even a test that only exercises a
    /// tool's own argument handling has to install an environment. Using this named
    /// value keeps "this test is deliberately not exercising scope/approval" visible
    /// at the call site.
    static let permissiveForTests = ToolEnvironment(
        scopeChecker: { _, _ in nil },
        approvalHandler: { _, _, _, _, _, _, _ in .approved }
    )
}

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
