import Foundation
import KoreCore

@MainActor
enum KoreUsageRefresh {
    private static var pending: [String: Task<Void, Never>] = [:]
    package static let delay: Duration = .seconds(5)

    package static func soon(_ cli: String) {
        guard !KoreLog.keepsNothing else { return }
        pending[cli]?.cancel()
        pending[cli] = Task.detached(priority: .utility) {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await KoreUsage.shared.refresh(cli: cli)
        }
    }
}
