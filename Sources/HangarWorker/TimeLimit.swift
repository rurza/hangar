import Foundation

/// `body`'s value, or `error` once `limit` has passed on `clock`: `body` is cancelled then, and has ended when this
/// throws. What it runs must therefore stop when its task is cancelled, as a process of `LiveProcessRunner` does.
func withTimeLimit<Value: Sendable>(
    _ limit: Duration, clock: any Clock<Duration>, error: any Error, _ body: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value?.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await clock.sleep(for: limit)
            return nil
        }
        defer { group.cancelAll() }
        guard let first = try await group.next(), let value = first else { throw error }
        return value
    }
}
