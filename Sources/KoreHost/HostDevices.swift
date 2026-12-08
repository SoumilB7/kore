import Foundation
import KoreTrust
import LinkProtocol

// Phase 18: the box's devices as the link sees them: `devices.set` from an owner Mac,
// `devices.pending` to owner Macs, a revoked device's links ended at once, the grant upgrade's
// owners moved to the device, and `usage.since`.
extension HostDaemon {
    /// `devices.set{rev, records}`: only from an owner Mac proven over KoreNet. The links of
    /// devices no longer in the book end with `bye revoked` at once (the rest would at their next
    /// command anyway).
    func devicesSet(_ data: Data, from client: LinkClient) {
        guard let set = DevicesWire.decode(DevicesWire.Set.self, data) else {
            return client.sendRaw(DevicesWire.encode(DevicesWire.Result(id: StreamWire.id(data) ?? "", ok: false, rev: devices.rev, message: "A malformed devices.set.")))
        }
        guard client.ownerMac, let peer = client.peer, client.current() != nil else {
            client.denied(DevicesWire.set)
            return client.sendRaw(DevicesWire.encode(DevicesWire.Result(id: set.id, ok: false, rev: devices.rev, message: "Only an owner Mac sets this box's devices.")))
        }
        let before = devices.all()
        let waiting = devices.pending()
        do {
            let next = set.merge == true
                ? try devices.merge(records: set.records, removed: set.removed ?? [], rev: set.rev, from: peer, at: now())
                : try devices.set(rev: set.rev, records: set.records, from: peer, at: now())
            let ids = Set(next.devices.map(\.id))
            for gone in before where !ids.contains(gone.id) {
                HostJournal.audit("revoke", ["device": gone.id.uuidString.lowercased(), "kind": gone.kind.rawValue, "by": peer.device.uuidString.lowercased()])
            }
            for added in next.devices where !before.contains(where: { $0.id == added.id }) {
                HostJournal.audit("allow", ["device": added.id.uuidString.lowercased(), "kind": added.kind.rawValue, "by": peer.device.uuidString.lowercased()])
            }
            // What it still holds that was removed here (H1): kept out, and the Mac says so.
            let held = (try? devices.book.revoked()) ?? []
            let out = held.filter { gone in set.records.contains { gone.blocks($0) } }.map(\.wire)
            for gone in out { HostJournal.audit("kept out", ["device": gone.id.uuidString.lowercased(), "by": peer.device.uuidString.lowercased()]) }
            client.sendRaw(DevicesWire.encode(DevicesWire.Result(id: set.id, ok: true, rev: next.rev, revoked: out.isEmpty ? nil : out)))
            named(set.name, by: peer.device)
            endRevoked()
            dropRevokedBuild()
            // A device waiting here that the set allowed leaves the list: the owner Macs hear.
            if devices.pending() != waiting { pushPending() }
        } catch {
            client.sendRaw(DevicesWire.encode(DevicesWire.Result(id: set.id, ok: false, rev: devices.rev, message: "\(error)")))
        }
    }

    /// `device.rekey` (RC1): a device moving to a new identity key, its old key and new one both
    /// signing the handover, over a session it proved over KoreNet with the old key (never an SSH
    /// grant). Taken, the book's key swaps (compare-and-swap, the rev rises), the journal says so,
    /// and every link of that device ends with `bye rekeyed`: it dials again with the new key.
    /// Refused, the answer is the one line why (its clock off says by how much).
    func deviceRekey(_ data: Data, from client: LinkClient) {
        guard let ask = DevicesWire.decode(RekeyWire.Ask.self, data) else {
            return client.sendRaw(DevicesWire.encode(RekeyWire.Result(id: StreamWire.id(data) ?? "", ok: false, rev: devices.rev, message: "A malformed device.rekey.")))
        }
        let handover = ask.handover
        let id = handover.device.uuidString.lowercased()
        guard client.current() != nil else { return }
        do {
            let proven = client.route == .tailnet ? client.peer?.device : nil
            switch try RekeyWire.check(ask, proven: proven, records: devices.all(), now: now()) {
            case .already:
                client.sendRaw(DevicesWire.encode(RekeyWire.Result(id: ask.id, ok: true, rev: devices.rev)))
            case .swap:
                // Marked an enclave key with it: the one handover this record takes (R1-N1).
                let next = try devices.book.swapKey(handover.device, from: handover.oldKey, to: handover.newKey, enclave: true)
                HostJournal.rekey(device: handover.device, how: "handover", old: handover.oldKey, new: handover.newKey)
                let name = next.devices.first { $0.id == handover.device }?.name ?? "A Mac"
                HostRekeys.note(name, grant: "", at: now(), paths: paths, how: "handover", device: handover.device)
                client.sendRaw(DevicesWire.encode(RekeyWire.Result(id: ask.id, ok: true, rev: next.rev)))
                // Its links proved the old key: each ends now, before a command reads the book
                // and takes the new key for a revoke.
                for link in provenClients where link.deviceId == handover.device { link.end(.rekeyed) }
                tellKeyChanges()
            }
        } catch RekeyWire.Refusal.ownerNeeded {
            // Signed by both keys and proven, but its key moved once already: kept for the owner
            // on this box, never taken here.
            let name = devices.all().first { $0.id == handover.device }?.name ?? "A Mac"
            HostRekeys.ask(.init(device: handover.device, name: name, oldKey: handover.oldKey, newKey: handover.newKey, at: Int(now().timeIntervalSince1970)), paths: paths)
            HostJournal.audit("deny", ["device": id, "reason": "rekey: needs the owner"])
            let why = RekeyWire.Refusal.ownerNeeded.description + " On \(deviceName): kore-host devices rekey \(DeviceRecord.code(handover.device))"
            client.sendRaw(DevicesWire.encode(RekeyWire.Result(id: ask.id, ok: false, rev: devices.rev, message: why)))
        } catch {
            let why = (error as? RekeyWire.Refusal)?.description ?? "\(error)"
            HostJournal.audit("deny", ["device": id, "reason": "rekey: \(why)"])
            client.sendRaw(DevicesWire.encode(RekeyWire.Result(id: ask.id, ok: false, rev: devices.rev, message: why)))
        }
    }

    /// Key changes noted since the last told (a handover here, the owner's console): each linked
    /// owner device (Macs and phones, never the device itself) hears it, in the one plain line
    /// it shows (R1-N1, R1-N2).
    func tellKeyChanges() {
        let fresh = HostRekeys.read(paths).filter { $0.how != nil && !keyChangesTold.contains(HostRekeys.told($0)) }
        for change in fresh {
            keyChangesTold.insert(HostRekeys.told(change))
            guard let device = change.device else { continue }
            let told = DevicesWire.encode(RekeyWire.Changed(device: device, name: change.name, at: Date(timeIntervalSince1970: Double(change.at))))
            for link in provenClients where link.deviceId != device && [.mac, .phone].contains(link.device?.kind) { link.sendRaw(told) }
        }
    }

    /// `net.set{on}`: an owner Mac switches the box's KoreNet off (on any route), or on again
    /// over SSH only. A full grant's SSH link (`attach --as`, before or just after its Mac
    /// enrolled) may switch it on too: that grant has a shell here already. The answer goes before
    /// the switch (off ends the tailnet links).
    func netSet(_ data: Data, from client: LinkClient) {
        guard let ask = DevicesWire.decode(NetSwitchWire.Set.self, data) else { return }
        func answer(_ ok: Bool, _ message: String? = nil) {
            client.sendRaw(DevicesWire.encode(NetSwitchWire.Result(id: ask.id, ok: ok, on: config.netOn, message: message)))
        }
        let control = client.current()
        let fullSSH = ask.on && client.route == .ssh && client.peer == nil && control == .full
        guard client.ownerMac || fullSSH, control != nil else {
            client.denied(NetSwitchWire.set)
            return answer(false, "Only an owner Mac switches this box's KoreNet.")
        }
        guard !ask.on || client.route == .ssh else { return answer(false, "Turning KoreNet on needs SSH or the box's own kore-host.") }
        guard ask.on != config.netOn else { return answer(true) }
        var next = config
        next.net = ask.on
        do {
            try next.save(paths.config)
        } catch {
            return answer(false, "\(error)")
        }
        HostJournal.audit("net", ["on": ask.on ? "1" : "0", "device": client.deviceId.map { $0.uuidString.lowercased() }])
        let done = DevicesWire.encode(NetSwitchWire.Result(id: ask.id, ok: true, on: ask.on))
        guard ask.on else {
            client.sendRaw(done)
            return reloadNet()
        }
        // On: answered once the first look at Tailscale is applied, so the Mac's relink that
        // follows hears this box's node key in its `net.node`.
        reloadNet()
        Task { @MainActor [weak self] in
            await self?.net?.settled()
            client.sendRaw(done)
        }
    }

    /// `devices.reallow` (S5, INV-15): an owner Mac, proven over KoreNet, re-allows a device
    /// removed on this box, signed with that Mac's approval key (Touch ID there) over this box,
    /// the device and the epoch of its removal. Taken, the device is no longer kept out and the
    /// box's epoch rises; the Mac's next push brings the record. Anything else keeps it out and
    /// says why in one line.
    func devicesReallow(_ data: Data, from client: LinkClient) {
        guard let ask = DevicesWire.decode(Reallow.Ask.self, data), let signature = Data(base64Encoded: ask.sig) else {
            return client.sendRaw(DevicesWire.encode(DevicesWire.Result(id: StreamWire.id(data) ?? "", ok: false, rev: devices.rev, message: "A malformed devices.reallow.")))
        }
        func refuse(_ line: String, _ reason: String) {
            HostJournal.audit("reallow refused", ["device": ask.device.uuidString.lowercased(), "by": client.deviceId?.uuidString.lowercased(), "reason": reason])
            client.sendRaw(DevicesWire.encode(DevicesWire.Result(id: ask.id, ok: false, rev: devices.rev, message: line)))
        }
        guard client.ownerMac, client.route == .tailnet, let peer = client.peer, client.current() != nil else {
            client.denied(Reallow.ask)
            return refuse("Only an owner Mac on KoreNet allows a device again here.", "not an owner Mac")
        }
        guard let box = serviceMachine else { return refuse("This box has no device identity yet.", "no identity") }
        do {
            let gone = try devices.book.reallow(ask.device, epoch: ask.epoch, box: box, signature: signature, from: peer)
            HostJournal.audit("reallow", ["device": gone.id.uuidString.lowercased(), "kind": gone.kind.rawValue, "epoch": "\(ask.epoch)", "by": peer.device.uuidString.lowercased()])
            client.sendRaw(DevicesWire.encode(DevicesWire.Result(id: ask.id, ok: true, rev: devices.rev)))
        } catch TrustError.refused(let why) {
            let name = (try? devices.book.record(peer.device))?.name ?? "this Mac"
            switch why {
            case "no approval key":
                refuse("\(deviceName) holds no approval key for \(name) yet: allow it on \(deviceName)'s console (kore-host devices allow \(DeviceRecord.code(ask.device))).", why)
            case "not removed here": refuse("It isn't kept out here any more.", why)
            case "an older removal": refuse("It was removed here again since: allow it again from its newest removal.", why)
            default: refuse("The re-allow didn't check: it stays out.", why)
            }
        } catch {
            refuse("\(error)", "io")
        }
    }

    /// A phone's signed removal of a lost Mac (`LinkRaiseWire.revokeMac`, checked by its raise
    /// key already): the Mac's links end at once, the journal says who. The phone is answered
    /// first: its own link may end next (a box no owner Mac is left on isn't stale, N3-1).
    func revokeMac(_ id: String, mac: String, by phone: DeviceRecord, answer: (LinkMessage.Result) -> Void) {
        guard let target = UUID(uuidString: mac) else { return answer(.init(id: id, ok: false, code: .invalid)) }
        do {
            let gone = try devices.revokeMac(target, by: phone)
            HostJournal.audit("revoke", ["device": mac.lowercased(), "kind": gone.kind.rawValue, "by": phone.id.uuidString.lowercased(), "how": "phone"])
            answer(.init(id: id, ok: true, message: "\(gone.name) removed from this box"))
            endRevoked()
            dropRevokedBuild()
        } catch {
            answer(.init(id: id, ok: false, code: .invalid, message: "\(error)"))
        }
    }

    /// `kore-host devices remove` changed the book, or `kore-host revoke` a grant (each signals
    /// SIGUSR1): links of devices gone end now, not at their next command (live follows never send
    /// one), and their shells with them.
    package func devicesChanged() {
        endRevoked()
        dropRevokedBuild()
        tellKeyChanges()
    }

    /// Every link whose device (or whose grant's device) has gone from the book ends now.
    func endRevoked() {
        for connection in provenClients where connection.deviceId != nil { _ = connection.current() }
        // A revoked or paused device's pipes too, mid-copy: its carry pauses on the Mac.
        let book = devices.read()
        let live = Dictionary((book ?? []).map { ($0.id, $0.isPaused) }, uniquingKeysWith: { a, _ in a })
        pipes.stop { live[$0] ?? true }
        // Its shells too (FC2-4), and those of a grant revoked (`kore-host revoke`), but only on a
        // read: a book or grants folder it can't read ends nobody's processes.
        let grants = GrantStore(paths.grants).names()
        terminals.end(heldBy: { book == nil ? false : live[$0] ?? true }, grantGone: { name in grants.map { !$0.contains(name) } ?? false })
    }

    /// The pending list to one owner Mac (on its connect, when there's any).
    func sendPending(to client: LinkClient) {
        let list = devices.pending()
        guard !list.isEmpty else { return }
        client.sendRaw(DevicesWire.encode(DevicesWire.Pending(pending: list)))
    }

    /// The pending list changed: every owner Mac connected now hears it.
    func pushPending() {
        let message = DevicesWire.encode(DevicesWire.Pending(pending: devices.pending()))
        for connection in provenClients where connection.ownerMac { connection.sendRaw(message) }
    }

    /// The upgrade: what `grant` held (chats it owns, a move it holds, its shells) is its
    /// device's from now on.
    func rehome(grant: String, to device: UUID) {
        let id = device.uuidString.lowercased()
        for hc in chats + closedChats {
            if var owner = hc.record.owner, owner.host == grant {
                owner.host = id
                hc.setOwner(owner)
            }
            if var hold = hc.record.moving, hold.grant == grant {
                hold.grant = id
                hc.setMoving(hold)
            }
        }
        terminals.rehome(grant, to: id)
        if let limits = rateLimits.removeValue(forKey: grant) { rateLimits[id] = limits }
    }

    /// `usage.since{cursor}`: a page of the ledger after the cursor (a full link only: it's the
    /// Mac's usage bookkeeping).
    func usageSince(_ data: Data, from client: LinkClient) {
        guard let ask = try? JSONDecoder().decode(UsageWire.Since.self, from: data) else { return }
        guard client.current() == .full else {
            client.denied(UsageWire.since)
            return client.sendRaw(StreamWire.encode(UsageWire.Page(id: ask.id, lines: [], cursor: ask.cursor ?? 0, more: false)))
        }
        client.sendRaw(StreamWire.encode(usage.since(ask.cursor, id: ask.id, plan: ask.plan == true)))
    }

    /// This box's node key became known or changed: every full link hears `net.node` again.
    func netNodeChanged() {
        for connection in fullClients {
            if let node = netNode(enrolled: connection.deviceId) { connection.sendRaw(StreamWire.encode(node)) }
        }
    }

    /// Who this box is on KoreNet (`net.node`), for a full link after its welcome: an owner Mac
    /// pins the identity key and enrolls once. Nil before the box has an identity.
    func netNode(enrolled: UUID?) -> NetNodeWire.Node? {
        guard let identity = net?.identity else { return nil }
        let name = deviceName
        // The node key only while the port takes connections: a Mac dials as soon as it hears it.
        let nodeKey = net?.tailnet != nil && net?.listening == true ? net?.selfNode?.publicKey : nil
        return NetNodeWire.Node(
            device: identity.device, identityKey: identity.signer.publicKey, name: name, on: config.netOn, nodeKey: nodeKey, enrolled: enrolled,
            os: BoxOS.here.rawValue, tailnet: net?.tailnet == nil ? nil : (net?.userspace == true ? "kore" : "tailscale"),
            own: ownTailnet, nodeKeys: nodeKeys(listening: nodeKey))
    }

    /// Every node this box has, the one it listens on first: Kore's own (signed in), then
    /// installed Tailscale's as last seen. Nil while it knows none.
    func nodeKeys(listening: String?) -> [String]? {
        var keys: [String] = []
        for key in [listening, ownRecord?.own.signedIn == true ? ownRecord?.nodeKey : nil, installedNodeKey] {
            if let key, !key.isEmpty, !keys.contains(key) { keys.append(key) }
        }
        return keys.isEmpty ? nil : keys
    }
}
