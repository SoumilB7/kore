import Foundation
import HostClient
import KoreCore
import Network
import Observation

@MainActor @Observable
package final class NetworkWatch {
    package static let shared = NetworkWatch()
    static let changed = Notification.Name("KoreNetworkChanged")

    private(set) var isOnline = true
    @ObservationIgnored private var pinned: Bool?
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored package let paths = PathChanges()

    private init() {
        guard !KoreLog.isTestProcess else { return }
        monitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            let seen = PathChanges.Path(
                satisfied: online, interfaces: Set(path.availableInterfaces.map(\.name) + path.gateways.map { "gw " + $0.debugDescription }))
            Task { @MainActor in
                NetworkWatch.shared.observed(online)
                NetworkWatch.shared.paths.observe(seen)
            }
        }
        monitor.start(queue: DispatchQueue(label: "kore.network"))
    }

    private func observed(_ online: Bool) {
        guard pinned == nil else { return }
        set(online)
    }

    package func pin(_ online: Bool?) {
        pinned = online
        if let online { set(online) } else { set(KoreLog.isTestProcess || monitor.currentPath.status == .satisfied) }
    }

    private func set(_ online: Bool) {
        guard online != isOnline else { return }
        isOnline = online
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    func online() async {
        while !isOnline, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(250)) }
    }
}
