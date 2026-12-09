import Foundation

// Rollback cut and history adoption must not interleave, or the CLI and history disagree on the cut point.
@MainActor
final class OneAtATime {
    private var last: Task<Void, Never>?

    package init() {}

    package func run<T: Sendable>(_ work: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
        let before = last
        let task = Task { @MainActor in
            await before?.value
            return try await work()
        }
        last = Task { @MainActor in _ = try? await task.value }
        return try await task.value
    }
}
