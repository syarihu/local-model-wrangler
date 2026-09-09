import Foundation
@testable import ToolDomain

actor TestContextLock {
    static let shared = TestContextLock()

    func withContext<T: Sendable>(
        _ env: ToolEnvironment,
        operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        let previous = ToolContext.current
        ToolContext.current = env
        defer { ToolContext.current = previous }
        return try await operation()
    }
}
