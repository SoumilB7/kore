import AppKit
import Foundation
import HostClient
import KoreCore
import KoreTrust
import KoreUI
import Observation
import Tailnet

extension KoreNetSwitch: MacNetHost {
    package var macName: String { env?.macName() ?? "Mac" }

    package func identityReader() -> (@Sendable () throws -> (device: UUID, signer: any IdentitySigner))? {
        guard let env else { return nil }
        let identities = identities
        return {
            let identity = try identities.get(env)
            return (identity.device, identity.signer)
        }
    }
}

@MainActor
package enum MacNetSwitch {
    package static func install() {
        LinkTaps.netStarted = { net in
            MacNet.shared?.retire()
            MacNet.shared = follow(net)
        }
        MacPeers.installLoginPlaces()
        UsageTaps.request = { session, provider, request in
            guard MacNet.shared != nil else { return }
            MacUsageLedger.shared.request(session: session, provider: provider, request)
        }
        PlanSnapshotLog.appended.value = { snapshot in
            Task { @MainActor in
                guard MacNet.shared != nil else { return }
                MacUsageLedger.shared.plan(snapshot)
            }
        }
        HostConnection.usageCatchUp = {
            await HostConnection.catchUpBoxUsage()
            await MacPeers.shared.catchUpUsage()
        }
        HostConnection.devicesCatchUp = { MacNet.shared?.catchUp($0) }
        HostConnection.devicesResult = { _, result in MacNet.shared?.took(result) }
        sleepWatch = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MacNet.shared?.sleeps() }
        }
    }

    private static var sleepWatch: NSObjectProtocol?

    @discardableResult
    package static func follow(
        _ net: KoreNetSwitch, feed: LinkFeed = .shared, asks: DeviceAsks = DeviceAsks(), clock: @escaping @Sendable () -> Date = { Date() }
    ) -> MacNet {
        let mac = MacNet(host: net, feed: feed, asks: asks, clock: clock)
        net.directoryChanged = { [weak mac] in mac?.pushDirectory() }
        net.boxRenamed = { [weak mac] in mac?.catchUpBoxes() }
        net.issuedChanged = { [weak mac] in mac?.phonesChanged() }
        net.phonesLook = { [weak mac] in mac?.refresh() }
        net.willMove = { [weak mac] in mac?.moving() }
        watch(net, mac)
        apply(net.state, to: mac)
        return mac
    }

    struct Look: Equatable {
        var state: NetState
        var backend: BackendState?
        var addresses: [String]

        @MainActor init(_ net: KoreNetSwitch) {
            state = net.state
            backend = net.status?.backendState
            addresses = net.status?.selfNode?.tailscaleIPs ?? []
        }
    }

    private static func watch(_ net: KoreNetSwitch, _ mac: MacNet) {
        let seen = Look(net)
        withObservationTracking {
            _ = net.state
            _ = net.status
        } onChange: { [weak net, weak mac] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let net, let mac else { return }
                    if Look(net) != seen { apply(net.state, to: mac) }
                    watch(net, mac)
                }
            }
        }
    }

    static func apply(_ state: NetState, to mac: MacNet) {
        switch state {
        case .off: mac.stop()
        case .choosing: break
        default: mac.refresh()
        }
    }
}
