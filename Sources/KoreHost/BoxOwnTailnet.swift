import Foundation
import KoreTrust
import LinkProtocol
import Tailnet

extension HostPaths {
    var tailnetOwn: URL { state.appendingPathComponent("tailnet-own.json") }
    var tailnetPin: URL { state.appendingPathComponent("kore-tailnet.sha256") }
}

package struct BoxOwnRecord: Codable, Equatable, Sendable {
    package var own: NetNodeWire.Own
    package var expiry: Date?
    package var nodeKey: String?

    package init(own: NetNodeWire.Own, expiry: Date? = nil, nodeKey: String? = nil) {
        self.own = own
        self.expiry = expiry
        self.nodeKey = nodeKey
    }

    package static func read(_ paths: HostPaths) -> BoxOwnRecord? {
        guard let data = try? PrivateFile.read(paths.tailnetOwn) else { return nil }
        return try? JSONDecoder().decode(BoxOwnRecord.self, from: data)
    }

    package func write(_ paths: HostPaths) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? HostPaths.privateFolder(paths.state)
        try? PrivateFile.write(data, to: paths.tailnetOwn)
    }

    package static func wait(
        _ paths: HostPaths, within: TimeInterval, untilSignedIn: Bool, now: () -> Date = Date.init, pause: () -> Void = { usleep(250_000) }
    ) -> BoxOwnRecord? {
        let end = now().addingTimeInterval(within)
        var last = read(paths)
        while now() < end {
            if let own = last?.own, own.signedIn || (!untilSignedIn && own.page != nil) { return last }
            pause()
            last = read(paths)
        }
        return last
    }

    @discardableResult
    package static func join(wait: (TimeInterval, Bool) -> BoxOwnRecord?, say: (String) -> Void) -> Bool {
        guard let first = wait(25, false)?.own else {
            say("Kore's tailnet hasn't started yet: run `kore-host status`, then `kore-host join` again.")
            return false
        }
        if first.signedIn {
            say(first.line)
            return true
        }
        guard let page = first.page else {
            say(first.line + ": run `kore-host join` again in a moment.")
            return false
        }
        say("Sign in to Kore's tailnet for this box, with the account your Mac uses:")
        say("  " + page)
        guard let after = wait(600, true)?.own, after.signedIn else {
            say("Not signed in yet: open the page above, then run `kore-host join` again.")
            return false
        }
        say(after.line)
        return true
    }

    package static func unreadable(_ paths: HostPaths) {
        BoxOwnRecord(own: .signedOut(.unreadable)).write(paths)
    }
}

extension HostDaemon {
    package var ownTailnet: NetNodeWire.Own? { ownRecord?.own }

    func ownStatus(_ status: TailnetStatus) {
        let before = ownRecord?.own
        let page = status.authURL.flatMap { $0.hasPrefix("https://") ? $0 : nil }
        guard let own = NetNodeWire.Own.heard(
            running: status.backendState == .running, needsLogin: status.backendState == .needsLogin, login: status.login, page: page,
            keyExpiry: status.selfNode?.keyExpiry, before: before, now: now()) else { return }
        var said = own
        if !own.signedIn, before?.why == .unreadable { said.why = .unreadable }
        let key = status.backendState == .running ? status.selfNode?.publicKey : nil
        ownHeard(said, expiry: own.signedIn ? status.selfNode?.keyExpiry : nil, nodeKey: key)
    }

    package func ownHeard(_ own: NetNodeWire.Own, expiry: Date? = nil, nodeKey: String? = nil) {
        let next = BoxOwnRecord(own: own, expiry: own.signedIn ? (expiry ?? ownRecord?.expiry) : nil, nodeKey: nodeKey ?? ownRecord?.nodeKey)
        guard next != ownRecord else { return }
        let was = ownRecord?.own
        ownRecord = next
        next.write(paths)
        if was?.state != own.state || was?.why != own.why || was?.login != own.login {
            HostJournal.note("korenet own", ["state": own.state.rawValue, "why": own.why?.rawValue ?? "", "login": own.login ?? ""])
        }
        armOwnExpiry()
        netNodeChanged()
        if was?.signedIn == true, !own.signedIn, koreTailnet == nil, net?.tailnet != nil { prepareOwn() }
    }

    func armOwnExpiry() {
        ownExpiryTimer?.cancel()
        ownExpiryTimer = nil
        guard let record = ownRecord, record.own.signedIn, let expiry = record.expiry else { return }
        let wait = expiry.timeIntervalSince(now())
        guard wait > 0 else { return ownHeard(.signedOut(.expired)) }
        let timer = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.ownRecord?.own.signedIn == true else { return }
                self.ownHeard(.signedOut(.expired))
            }
        }
        ownExpiryTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + min(wait, 400 * 86400), execute: timer)
    }

    func ownStillListed(_ status: TailnetStatus) {
        guard let record = ownRecord, record.own.signedIn, let key = record.nodeKey, !status.peers.isEmpty,
              koreTailnet == nil, ownStandby == nil, !ownPreparing, config.netOn, boxTailnet?.forced != true,
              !status.peers.contains(where: { $0.publicKey == key })
        else { return }
        HostJournal.note("korenet own", ["state": "removed", "node": key])
        ownRecord = BoxOwnRecord(own: record.own)
        ownHeard(.signedOut(.loggedOut))
        prepareOwn()
    }

    func prepareOwn() {
        guard let box = boxTailnet, !box.forced, ownStandby == nil, !ownPreparing, config.netOn else { return }
        if ownRecord?.own.signedIn == true, ownRecord?.nodeKey != nil { return }
        guard let helper = box.helper() else { return }
        ownPreparing = true
        let mine = tailnetChoices
        let stopping = koreStopping
        DispatchQueue.global(qos: .utility).async { [weak self] in
            stopping.wait()
            let made = try? box.start(helper, try box.key())
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else {
                        made?.stop()
                        return
                    }
                    self.ownPreparing = false
                    if let read = BoxOwnRecord.read(self.paths), read != self.ownRecord {
                        self.ownRecord = read
                        self.netNodeChanged()
                    }
                    guard let made else { return }
                    guard mine == self.tailnetChoices, self.config.netOn, self.koreTailnet == nil else {
                        DispatchQueue.global(qos: .utility).async { made.stop() }
                        return
                    }
                    HostJournal.note("korenet own", ["standby": "signing in beside tailscale"])
                    self.ownStandby = made.stop
                    self.watchOwnStandby(made.tailnet, mine)
                }
            }
        }
    }

    private func watchOwnStandby(_ tailnet: any Tailnet, _ mine: Int) {
        let events = tailnet.events()
        ownStandbyWatch = Task { [weak self] in
            let first = await Task.detached { try? tailnet.status() }.value
            guard let self, !Task.isCancelled, mine == self.tailnetChoices else { return }
            if self.ownStandbyHeard(first) { return }
            for await event in events {
                guard !Task.isCancelled, mine == self.tailnetChoices else { return }
                let status: TailnetStatus?
                switch event {
                case .status(let said): status = said
                case .state, .loginFinished: status = await Task.detached { try? tailnet.status() }.value
                default: continue
                }
                guard case .loginFinished = event else {
                    if self.ownStandbyHeard(status) { return }
                    continue
                }
                if self.ownStandbyLoggedIn(status) { return }
                for wait in TailnetEvent.signInRereads {
                    try? await Task.sleep(for: wait)
                    guard !Task.isCancelled, mine == self.tailnetChoices else { return }
                    if self.ownStandbyLoggedIn(await Task.detached { try? tailnet.status() }.value) { return }
                }
            }
        }
    }

    private func ownStandbyLoggedIn(_ status: TailnetStatus?) -> Bool {
        guard let status else { return false }
        if ownStandbyHeard(status) { return true }
        guard status.loggedIn else { return false }
        ownHeard(.signedIn(status.login), expiry: status.selfNode?.keyExpiry, nodeKey: status.selfNode?.publicKey)
        HostJournal.note("korenet own", ["standby": "signed in · stopped while tailscale runs"])
        if let stop = takeOwnStandby() { DispatchQueue.global(qos: .utility).async { stop() } }
        return true
    }

    private func ownStandbyHeard(_ status: TailnetStatus?) -> Bool {
        guard let status else { return false }
        ownStatus(status)
        guard status.signedIn else { return false }
        HostJournal.note("korenet own", ["standby": "signed in · stopped while tailscale runs"])
        if let stop = takeOwnStandby() { DispatchQueue.global(qos: .utility).async { stop() } }
        return true
    }

    func takeOwnStandby() -> (@Sendable () -> Void)? {
        ownStandbyWatch?.cancel()
        ownStandbyWatch = nil
        defer { ownStandby = nil }
        return ownStandby
    }
}
