import Foundation
import KoreCore

@MainActor
package final class PlanQuietReads {
    package static let shared = PlanQuietReads()

    package static let settle: Duration = .seconds(8)

    package var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    // Never read a login while it is moving between devices: refresh tokens rotate and one copy would be lost.
    package var allowed: @MainActor (String) -> Bool = { cli in !CLIProfiles.moving.value.contains { $0.hasPrefix(cli + "/") } }

    private var pending: [String: Task<Void, Never>] = [:]

    package init() {}

    package static func key(_ cli: String, _ account: String?) -> String { cli + "/" + (account ?? "?") }

    package func busy(_ cli: String, account: String?) {
        pending.removeValue(forKey: Self.key(cli, account))?.cancel()
    }

    package func ended(_ cli: String, account: String?, read: @escaping @MainActor () async -> Void) {
        let key = Self.key(cli, account)
        pending[key]?.cancel()
        let sleep = sleep
        pending[key] = Task { [weak self] in
            do { try await sleep(Self.settle) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.pending[key] = nil
            guard self.allowed(cli) else { return }
            await read()
        }
    }

    package func waiting(_ cli: String, account: String?) -> Bool { pending[Self.key(cli, account)] != nil }
}
