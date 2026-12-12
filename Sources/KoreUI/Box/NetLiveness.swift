import AppKit
import Foundation
import HostClient

@MainActor
enum NetLiveness {
    private static var observers: [NSObjectProtocol] = []
    private static var wake: LinkWake?

    static func start() {
        guard observers.isEmpty else { return }
        _ = NetworkWatch.shared
        let net = KoreNetSwitch(
            defaults: .standard, directory: .shared, rekeyer: NodeRekeyer(migration: NodeMigration()),
            environment: { NetEnvironment.standard() })
        KoreNetSwitch.shared = net
        BoxUpgrades.shared.openURL = { StoryHost.open($0) }
        net.upgrades = BoxUpgrades.shared
        HostConnection.sshNet = net
        net.start()
        LinkTaps.netStarted?(net)
        if Devices.shared.claims == nil { Devices.shared.claims = TailnetClaims() }
        Task.detached(priority: .utility) {
            let migration = NodeMigration()
            _ = try? migration.resume()
            _ = try? migration.repair(directory: .shared)
            await MainActor.run {
                BoxList.shared.reload()
                BoxList.shared.dropOrphans()
            }
        }
        wake = LinkWake(center: NSWorkspace.shared.notificationCenter, name: NSWorkspace.didWakeNotification)
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                HostConnection.probeAll("activate")
                BoxList.shared.lookAgainOnReturn()
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .koreNodeWillRekey, object: nil, queue: .main) { note in
            guard let old = note.userInfo?["old"] as? String else { return }
            MainActor.assumeIsolated { FileCarries.shared.rekeying(old) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .koreNodeRekeyed, object: nil, queue: .main) { note in
            guard let old = note.userInfo?["old"] as? String, let new = note.userInfo?["new"] as? String else { return }
            MainActor.assumeIsolated { FileCarries.shared.rekeyed(old, new) }
        })
    }
}
