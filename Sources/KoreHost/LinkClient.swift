import Foundation
import KoreTrust
import LinkProtocol
import src

@MainActor
final class LinkClient {
    private let socket: any LinkWire
    unowned let host: HostDaemon
    private let nonce = LinkProof.random(32)
    private(set) var grant: Grant?
    private(set) var device: DeviceRecord?
    private var upgraded: GrantControl?
    private(set) var peer: VerifiedPeer?
    let route: Binding.Route
    private(set) var proven = false
    private(set) var sentRev = 0
    private var helloAt: LinkMessage.Cursor?
    private var following: [String: (last: Int, txRev: Int, first: String?)] = [:]
    private var helloWait: DispatchWorkItem?
    private var streaming: Set<String> = []
    private var uploads = LinkUploads()
    private var catchUps: [CatchUp] = []

    private struct CatchUp {
        var chatId: String
        var log: String
        var reset: Bool
        var items: ArraySlice<StreamItem>
        var loading = false
        var follow = false
    }
    private var watches: FolderWatches?
    private var searching: SearchRun?
    private var copies: [String: CopyRun] = [:]
    private var usages: [String: UsageRun] = [:]
    private var syncs: [String: SyncWatch] = [:]
    private(set) var onScreen = true
    private(set) var lookingAt: String?
    private var clisHeld: String?
    private var listsHeld: Set<String>?
    private(set) var shownTabs: [String: String] = [:]
    private(set) var shownAt = 0
    private var missed = false
    private var owedTx: [String: OwedTx] = [:]
    private var raises: LinkRaiseGate?
    private(set) var caps: Set<String> = []
    private(set) var proto: LinkVersion?
    private(set) var clientInfo: (name: String, build: String)?
    private var sentControl: GrantControl?
    private var raiseRevs: [Data: (chatId: String, rev: Int)] = [:]

    init(socket: any LinkWire, host: HostDaemon) {
        self.socket = socket
        self.host = host
        route = .ssh
    }

    init(wire: any LinkWire, host: HostDaemon, device: DeviceRecord, peer: VerifiedPeer, route: Binding.Route) {
        socket = wire
        self.host = host
        self.device = device
        self.peer = peer
        self.route = route
    }

    var deviceId: UUID? { device?.id ?? grant?.device }

    var holder: String? { deviceId.map { $0.uuidString.lowercased() } ?? grant?.name }

    var callKey: String? {
        if let deviceId { return "device|" + deviceId.uuidString.lowercased() }
        return grant.map { "grant|" + $0.name }
    }

    var rowMark: String? { device != nil ? holder : grant?.name }

    var control: GrantControl? {
        if let device { return GrantControl(device.allowed).map { Self.clamped($0, device) } }
        return grant?.control
    }

    static func clamped(_ control: GrantControl, _ record: DeviceRecord) -> GrantControl {
        var control = control
        if record.kind == .mac, !record.owner { control = min(control, .act) }
        return control
    }

    var mayFullAccess: Bool { control == .full && device?.kind != .phone }

    var isPhone: Bool { device?.kind == .phone }

    var ownerMac: Bool { peer != nil && device?.kind == .mac && device?.owner == true }

    var said: KeyValuePairs<String, String?> {
        ["device": deviceId.map { $0.uuidString.lowercased() }, "grant": grant?.name, "route": device != nil ? route.rawValue : nil]
    }

    func begin() {
        socket.start(max: LinkFrame.inboundMax, frame: { [weak self] data in self?.received(data) }, ended: { [weak self] in self?.gone() })
        socket.drained = { [weak self] in
            self?.sendCatchUps()
            self?.sendSyncPieces()
            if let self { self.host.terminals.drained(self) }
        }
        if let device {
            proven = true
            clisHeld = (socket as? NetLinkWire)?.clisHash
            listsHeld = (socket as? NetLinkWire)?.commandLists.map(Set.init)
            caps = Set((socket as? NetLinkWire)?.linkCaps ?? [])
            if host.offersDeflate, (socket as? NetLinkWire)?.linkCaps.contains(LinkZip.cap) == true { zipOut = true }
            standby = host.offersStandby && (socket as? NetLinkWire)?.linkCaps.contains(LinkStandby.hint) == true
            if !standby { host.replace(self) }
            HostJournal.audit("connect", ["device": device.id.uuidString.lowercased(), "name": device.name, "route": route.rawValue, "control": control?.rawValue])
            if let wire = socket as? NetLinkWire, wire.resumed, wire.awaitingCursors {
                held = []
                wire.cursorsSettled = { [weak self] in self?.welcomed() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak wire] in
                    MainActor.assumeIsolated {
                        guard let wire, let settled = wire.cursorsSettled else { return }
                        wire.cursorsSettled = nil
                        settled()
                    }
                }
            } else {
                welcomed()
            }
            if ownerMac { host.sendPending(to: self) }
            return
        }
        send(.challenge(nonce: nonce))
        let wait = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard self?.proven == false else { return }
                HostJournal.note("refused", ["reason": "no hello in 10 s"])
                self?.end(.slow)
            }
        }
        helloWait = wait
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: wait)
    }

    let linkBytes = LinkBytes()
    private(set) var zipOut = false

    private(set) var standby = false
    var retired = false
    var routes: Bool { !standby && !retired }

    @discardableResult
    private func put(_ payload: Data) -> Bool {
        let payload = Self.within(payload)
        let out = zipOut ? LinkZip.pack(payload) : payload
        linkBytes.sent(payload, wire: out.count)
        return socket.send(out)
    }

    private func put(_ message: LinkMessage) {
        guard let data = try? message.encoded() else { return }
        put(data)
    }

    func send(_ message: LinkMessage) {
        guard held == nil else { return hold(.message(message)) }
        put(message)
    }

    private var held: [Held]?
    private enum Held {
        case message(LinkMessage)
        case raw(Data)
    }

    private func hold(_ item: Held) {
        switch item {
        case .message(.bye):
            if case .message(let message) = item { put(message) }
        case .message(.delta):
            break
        default:
            held?.append(item)
        }
    }

    private func unreadable(_ error: any Error) -> GrantControl? {
        HostJournal.note("device list unreadable", ["device": deviceId.map { $0.uuidString.lowercased() }, "grant": grant?.name, "reason": "\(error)"])
        end(.unreadable)
        return nil
    }

    func end(_ reason: LinkMessage.ByeReason) {
        helloWait?.cancel()
        (socket as? NetLinkWire)?.reason = reason.rawValue
        send(.bye(reason))
        socket.close()
        gone()
    }

    private func gone() {
        helloWait?.cancel()
        for watch in syncs.values {
            if let client = syncClient, watch.keeps, watch.resumable { host.park(watch, client: client) } else { watch.stop() }
        }
        syncs = [:]
        watches?.stop()
        watches = nil
        searching?.cancel()
        searching = nil
        for copy in copies.values { copy.cancel() }
        copies = [:]
        for usage in usages.values { usage.cancel() }
        usages = [:]
        syncPieces = []
        boxAsksEnded()
        host.ended(self)
        for chatId in streaming { host.unfollowed(chatId) }
        streaming = []
        for chatId in following.keys { host.txFollowersChanged(chatId) }
    }

    private var unsent: [String: Date] = [:]
    static let heldMax = LinkPolicy.maxBlobs * 2
    static let heldFor: TimeInterval = 600

    private func sweepHeld() {
        let now = host.now()
        uploads.sweep(at: now)
        unsent = unsent.filter { now.timeIntervalSince($0.value) < Self.heldFor }
    }

    private func uploadFailed(_ uploadId: String, _ failure: LinkUploads.Failure) {
        send(.result(.init(id: "blob.put:" + uploadId, ok: false, code: failure.code, message: failure.message)))
    }

    func follows(_ chatId: String) -> Bool { following[chatId] != nil }

    func streams(_ chatId: String) -> Bool { streaming.contains(chatId) }

    func sendRaw(_ data: Data) {
        guard held == nil else { return hold(.raw(data)) }
        put(data)
    }

    var backlog: Int { socket.backlog }

    private(set) var roundTrip: Duration?
    private(set) var flaky = false
    var backlogSeen: Int?
    var pace: LinkPace { LinkPace.of(roundTrip: roundTrip, flaky: flaky, backlog: backlogSeen ?? backlog) }

    func events(_ hc: HostChat, _ items: [StreamItem], reset: Bool) {
        guard reset || !items.isEmpty else { return }
        let follow = reset && catchUps.contains { $0.chatId == hc.id && !$0.loading && $0.follow }
        if reset { catchUps.removeAll { $0.chatId == hc.id && !$0.loading } }
        if let at = catchUps.firstIndex(where: { $0.chatId == hc.id }) {
            catchUps[at].items += items
            if reset, !catchUps[at].loading { catchUps[at].reset = true }
        } else {
            catchUps.append(CatchUp(chatId: hc.id, log: hc.stream.id, reset: reset, items: items[...], follow: follow))
        }
        sendCatchUps()
    }

    func catchUpStarts(_ chatId: String, log: String) {
        catchUps.removeAll { $0.chatId == chatId }
        catchUps.append(CatchUp(chatId: chatId, log: log, reset: false, items: [], loading: true, follow: true))
    }

    func catchUpRead(_ hc: HostChat, _ items: [StreamItem], reset: Bool) {
        guard let at = catchUps.firstIndex(where: { $0.chatId == hc.id && $0.loading }) else { return events(hc, items, reset: reset) }
        let last = items.last?.s ?? Int.min
        catchUps[at].items = items[...] + catchUps[at].items.filter { $0.s > last }
        catchUps[at].reset = reset
        catchUps[at].log = hc.stream.id
        catchUps[at].loading = false
        sendCatchUps()
    }

    private func sendCatchUps() {
        while let at = catchUps.firstIndex(where: { !$0.loading }), socket.backlog < HostSocket.lowWater {
            var next = catchUps.remove(at: at)
            var part: [Data] = []
            var size = 0
            while let item = next.items.first {
                let data = StreamWire.encoded(item)
                if !part.isEmpty, size + data.count > StreamWire.frameBudget { break }
                part.append(data)
                size += data.count + 1
                next.items = next.items.dropFirst()
            }
            put(StreamWire.frame(chatId: next.chatId, log: next.log, reset: next.reset, live: next.follow && next.items.isEmpty, encoded: part))
            if !next.items.isEmpty {
                next.reset = false
                catchUps.insert(next, at: at)
            }
        }
    }

    func current() -> GrantControl? {
        if let device {
            let read: DeviceRecord?
            do {
                read = try host.devices.book.record(device.id)
            } catch {
                return unreadable(error)
            }
            if let now = read, now.identityKey != device.identityKey {
                HostJournal.audit("rekeyed", ["device": device.id.uuidString.lowercased()])
                end(.rekeyed)
                return nil
            }
            guard let now = read, let control = GrantControl(now.allowed) else {
                HostJournal.audit("revoke", ["device": device.id.uuidString.lowercased(), "name": device.name])
                end(.revoked)
                return nil
            }
            guard !now.isPaused else {
                HostJournal.audit("paused", ["device": device.id.uuidString.lowercased()])
                end(.paused)
                return nil
            }
            self.device = now
            return Self.clamped(control, now)
        }
        guard let grant else { return nil }
        guard let now = GrantStore(host.paths.grants).current(grant.name, secret: grant.secret, at: host.now()) else {
            HostJournal.note("revoked", ["grant": grant.name])
            end(.auth)
            return nil
        }
        if let id = now.device {
            let read: DeviceRecord?
            do {
                read = try host.devices.book.record(id)
            } catch {
                return unreadable(error)
            }
            guard let record = read, let control = GrantControl(record.allowed) else {
                HostJournal.audit("revoke", ["device": id.uuidString.lowercased(), "grant": now.name])
                end(.revoked)
                return nil
            }
            guard !record.isPaused else {
                end(.paused)
                return nil
            }
            self.grant = now
            upgraded = min(Self.clamped(control, record), now.control)
            return upgraded
        }
        self.grant = now
        return now.control
    }

    func denied(_ kind: String) {
        HostJournal.audit("denied", ["device": deviceId.map { $0.uuidString.lowercased() }, "grant": grant?.name, "kind": kind])
    }

    private struct CallID: Decodable { let id: String }

    private func stream(_ type: String, _ data: Data) {
        if type == DevicesWire.set { return host.devicesSet(data, from: self) }
        if type == RekeyWire.ask { return host.deviceRekey(data, from: self) }
        if type == Reallow.ask { return host.devicesReallow(data, from: self) }
        if type == ServiceWire.answer { return host.serviceAnswered(data, from: self) }
        if type == NetSwitchWire.set { return host.netSet(data, from: self) }
        if type == UsageWire.since { return host.usageSince(data, from: self) }
        if type == UpdateWire.keep { return host.updateKeep(data, from: self) }
        if type == UpdateWire.update { return host.updateNow(data, from: self) }
        if type == UpdateWire.push { return host.updatePush(data, from: self) }
        if type == JobWire.ask { return host.job(data, from: self) }
        if type == UpdateWire.piece { return host.updatePiece(data, from: self) }
        guard let control = current() else { return }
        guard control == .full, !(isPhone && type == "chat.call") else {
            denied(type)
            if type == "chat.call" {
                let id = (try? JSONDecoder().decode(CallID.self, from: data))?.id ?? ""
                sendRaw(StreamWire.encode(ChatCallResult(id: id, ok: false, code: .deniedControl, message: "Driving a chat needs a grant with full control.")))
            }
            return
        }
        switch type {
        case "chat.follow":
            guard let request = try? JSONDecoder().decode(ChatFollow.self, from: data) else { return }
            streaming.insert(request.chatId)
            host.follow(self, request)
        case "chat.unfollow":
            guard let request = try? JSONDecoder().decode(ChatUnfollow.self, from: data) else { return }
            streaming.remove(request.chatId)
            host.unfollowed(request.chatId)
        case "chat.call":
            host.call(data, from: self)
        case BoxToolResult.type:
            host.toolAnswered(data, from: self)
        default:
            break
        }
    }

    private func received(_ frame: Data) {
        guard let data = try? LinkZip.unpack(frame, max: LinkFrame.inboundMax) else { return end(.invalid) }
        linkBytes.received(data, wire: frame.count)
        let type = proven ? LinkBytes.type(data) : ""
        if type == LinkZip.capsType {
            if LinkZip.saysCaps(data), host.offersDeflate { zipOut = true }
            return
        }
        if type == LinkStandby.takeType {
            standby = false
            host.took(self)
            return
        }
        if type == LinkPace.type {
            guard let said = LinkPace.read(data) else { return }
            (roundTrip, flaky) = (said.roundTrip, said.flaky)
            return
        }
        guard let message = try? LinkMessage.decode(data) else { return end(.invalid) }
        guard proven else { return hello(message) }
        if let control, control != .full, let holder {
            switch host.rateLimits[holder, default: HostLimits()].admit(message, at: host.now()) {
            case .ok: break
            case .drop: return
            case .refuse(let id): return send(.result(.init(id: id, ok: false, code: .rateLimited)))
            case .end:
                HostJournal.note("rate limited", said)
                return end(.rateLimited)
            }
        }
        if device != nil, let incoming = LinkRaiseWire.incoming(data) { return raise(incoming) }
        switch message {
        case .bye:
            host.terminals.closeAll(of: self)
            socket.close()
            gone()
        case .txOpen(let chatId, let last):
            guard let hc = host.chat(chatId) else {
                return send(.result(.init(id: "tx.open:" + chatId, ok: false, code: .goneChat, message: "No such chat on this box.")))
            }
            following[chatId] = (min(max(last ?? 60, 1), 2000), 0, nil)
            hc.txFollowed = true
            page(hc, last: nil)
            host.readInPast(hc, watch: control != .act && control != .full)
        case .txMore(let chatId, let count):
            guard let hc = host.chat(chatId) else { return }
            prepend(hc, count: max(count, 1))
        case .txClose(let chatId):
            following[chatId] = nil
            owedTx[chatId] = nil
            host.txFollowersChanged(chatId)
        case .entryMore(let id, let chatId, let entryId, let field, let offset):
            entryMore(id: id, chatId: chatId, entryId: entryId, field: field, offset: offset)
        case .cardMore(let id, let chatId, let cardId, let offset):
            let text = host.chat(chatId)?.chat?.approvals.pending.first { $0.id == cardId }.flatMap(HostMeta.fullContent) ?? ""
            let piece = LinkProjection.piece(text, from: offset)
            send(.cardChunk(id: id, text: piece.text, offset: piece.offset, total: piece.total))
        case .presence(let onScreen, let chatId):
            presence(onScreen, chatId: chatId)
        case .logsChunk:
            break
        case .unknown(let type) where BoxAsk.types.contains(type):
            boxAsk(type, data)
        case .unknown(let type):
            stream(type, data)
        case .blobPutBegin(let uploadId, let name, let mime, let size, let sha256):
            guard let control = current() else { return }
            guard control != .watch else {
                denied("blob.put")
                return uploadFailed(uploadId, .init(.deniedControl, LinkPolicy.watchOnly))
            }
            sweepHeld()
            if control != .full, unsent.count >= Self.heldMax {
                return uploadFailed(uploadId, .init(.busy, "Too many files waiting to be sent."))
            }
            let limited = control != .full ? holder : nil
            if let limited, !host.rateLimits[limited, default: HostLimits()].uploadFits(size, at: host.now()) {
                return uploadFailed(uploadId, .init(.rateLimited, "That's 256 MB of files this hour, the most. Try again later."))
            }
            if let failure = uploads.begin(uploadId, name: name, mime: mime, size: size, sha256: sha256, at: host.now()) { return uploadFailed(uploadId, failure) }
            if let limited { host.rateLimits[limited, default: HostLimits()].uploadBegan(size, at: host.now()) }
        case .blobPutChunk(let uploadId, let index, let data):
            if let failure = uploads.chunk(uploadId, index: index, base64: data, at: host.now()) { uploadFailed(uploadId, failure) }
        case .blobPutEnd(let uploadId):
            switch uploads.end(uploadId, at: host.now()) {
            case .failure(let failure): uploadFailed(uploadId, failure)
            case .success(let file):
                guard let blob = host.keep(file) else { return uploadFailed(uploadId, .init(.busy, "The box couldn't keep the file.")) }
                if control != .full { unsent[blob] = host.now() }
                send(.result(.init(id: "blob.put:" + uploadId, ok: true, blobId: blob)))
            }
        case .blobGet(let id, let chatId, let ref, let variant, let offset):
            blobGet(id: id, chatId: chatId, ref: ref, variant: variant, offset: offset)
        case .diffGet(let id, let chatId, let turnId, let path):
            guard let control = current() else { return }
            guard control != .watch else {
                denied("diff.get")
                return send(.result(.init(id: "diff.get:" + id, ok: false, code: .deniedControl, message: LinkPolicy.watchOnly)))
            }
            guard let hc = host.chat(chatId) else { return send(.result(.init(id: "diff.get:" + id, ok: false, code: .goneChat, message: "That chat isn't on the box any more."))) }
            guard let change = hc.change(turn: turnId, path: path) else {
                return send(.result(.init(id: "diff.get:" + id, ok: false, code: .invalid, message: "That turn didn't change that file.")))
            }
            let (hunks, more) = LinkProjection.hunks(change)
            send(.diffHunks(id: id, path: path, hunks: hunks, more: more))
        case .txEarlier(let chatId):
            earlier(chatId)
        case .historyList(let id, let windowId, let query, let archived, let offset):
            guard let control = current() else { return }
            guard control != .watch else {
                denied("history.list")
                return send(.result(.init(id: "history.list:" + id, ok: false, code: .deniedControl, message: LinkPolicy.watchOnly)))
            }
            Task { [weak self] in
                guard let self else { return }
                let all = await host.history(windowId: windowId, query: query, archived: archived)
                let page = Array(all.dropFirst(max(offset, 0)).prefix(50))
                send(.historyPage(id: id, windowId: windowId, sessions: page, more: all.count > max(offset, 0) + page.count))
            }
        case .cmd(let id, .control(let kind, let args)):
            switch kind.route {
            case .sync(.syncWatch), .sync(.syncUnwatch):
                if kind == .syncWatch, let watch = args.watch, !watch.isEmpty {
                    return resumeSync(folder: args.folder, watch: watch, seen: args.seen, id: id)
                }
                if let client = syncClient, let folder = args.folder.map(HostDaemon.standard) { _ = host.unpark(client: client, folder: folder, id: nil) }
                send(.result(sync(kind, folder: args.folder, id: id)))
                if kind == .syncWatch, let folder = args.folder.map(HostDaemon.standard), let watch = syncs[folder] {
                    syncPace = args.pace.map { max($0, Self.paceFloor) }
                    watch.keeps = args.watch != nil
                    if args.tree == true { watch.hashes = host.hashes(folder) }
                    watch.start()
                }
            case .sync(.syncTree):
                syncTree(args, id: id)
            case .layout(let op):
                layout(op, args, id: id)
            case .move(let op):
                moves(kind, op, args, id: id)
            case .login(let op):
                logins(kind, op, args, id: id)
            case .files, .pipe:
                files(kind, args, id: id)
            case .window(.windowShown):
                send(.result(shown(args, id: id)))
            case .folders(.folderTrust) where !caps.contains(LinkMessage.Client.deviceIds):
                HostJournal.note("folder trust refused", ["grant": grant?.name, "reason": "no device-ids"])
                send(.result(.init(id: id, ok: false, code: .conflict, message: HostDaemon.trustOwnedLine)))
            case .window(let op) where Self.layoutOps.contains(op) && host.layoutActive && !caps.contains(LayoutExport.authorityCap):
                send(.result(.init(id: id, ok: false, code: .invalid, message: LayoutResult.updateKore)))
            case .chat, .window, .history, .account, .folders, .arsenalStopAll, .arsenalSwitch, .macStayAwake, .authGh, .chatCopyVia:
                general(id, .control(kind, args))
            }
        case .cmd(let id, let command):
            general(id, command)
        default:
            break
        }
    }

    private func general(_ id: String, _ command: LinkCommand) {
        var command = command
        guard let control = current() else { return }
        if control != .full, case .send(let chatId, _, let blobs) = command, !blobs.isEmpty {
            sweepHeld()
            guard blobs.allSatisfy({ unsent[$0] != nil || host.chat(chatId)?.draftFile($0) != nil }) else {
                return send(.result(.init(id: id, ok: false, code: .goneBlob, message: "A file wasn't uploaded, or expired. Attach it again.")))
            }
        }
        var taken: [String] = []
        if control != .full, case .control(.chatSetDraft, var args) = command, let files = args.files {
            sweepHeld()
            args.files = files.map { file in
                var file = file
                if let blob = file.blob, unsent[blob] != nil { taken.append(blob) } else { file.blob = nil }
                return file
            }
            command = .control(.chatSetDraft, args)
        }
        let result = host.apply(command, id: id, control: control, phone: device?.kind == .phone) { [weak self] result in self?.send(.result(result)) }
        if let result {
            if result.ok, case .send(_, _, let blobs) = command { for blob in blobs { unsent[blob] = nil } }
            if result.ok { for blob in taken { unsent[blob] = nil } }
            if result.code == .deniedControl { denied(command.type) }
            if case .control(.folderAdd, let args) = command {
                HostJournal.audit("folder add", [
                    "device": device?.id.uuidString.lowercased() ?? grant?.name, "control": control.rawValue, "path": args.path,
                    "ok": result.ok ? "1" : "0",
                ])
            }
            send(.result(result))
        }
    }

    private func hello(_ message: LinkMessage) {
        guard case .hello(let proto, let client, let proof, _, let name) = message else { return end(.invalid) }
        guard proto.major == LinkProto.major else {
            HostJournal.note("refused", ["grant": name, "reason": "link \(proto.major).\(proto.minor)"])
            return end(.version)
        }
        guard let name, let grant = GrantStore(host.paths.grants).load(name), let secret = Data(base64Encoded: grant.secret),
            LinkProof.check(proof, secret: secret, nonce: nonce), !grant.expired(at: host.now())
        else {
            HostJournal.note("refused", ["grant": name, "reason": "auth"])
            return end(.auth)
        }
        self.grant = grant
        clisHeld = client.clisHash
        listsHeld = client.commandLists.map(Set.init)
        caps = Set(client.caps ?? [])
        helloAt = client.at
        self.proto = proto
        clientInfo = (client.name, client.build)
        if host.offersDeflate, caps.contains(LinkZip.cap) { zipOut = true }
        guard current() != nil else { return }
        host.replace(self)
        helloWait?.cancel()
        proven = true
        HostJournal.note("connect", ["grant": grant.name, "control": control?.rawValue, "device": grant.device.map { $0.uuidString.lowercased() }])
        welcomed()
    }

    private func welcomed() {
        let waited = held ?? []
        held = nil
        defer {
            for item in waited {
                switch item {
                case .message(let message): put(message)
                case .raw(let data): put(data)
                }
            }
        }
        let control = control ?? .watch
        send(.welcome(host.welcome(control: control)))
        sendState(control, from: resumeFrom(control))
        send(host.attention.ledger.state(after: attentionAfter()))
        if control == .full, let node = host.netNode(enrolled: deviceId) { sendRaw(StreamWire.encode(node)) }
    }

    private func sendState(_ control: GrantControl, from: Int?) {
        let full = control == .full
        let carried = host.linkClis
        let clis = control >= .act && !carried.isEmpty ? carried : nil
        let hash = clis.map(LinkExtras.hash)
        let held = hash != nil && hash == clisHeld
        var extras = host.snapshotExtras(clis: held ? nil : clis)
        extras.clisHash = hash
        let rev = sent(host.revs.rev)
        sentControl = control
        if let holder { host.linkedControl[holder] = control }
        if let from, let changes = host.revs.since(from) {
            var metas: [ChatMeta] = []
            var removed = changes.removed
            for id in changes.chats.sorted() {
                if let hc = host.chat(id) { metas.append(HostMeta.meta(hc, raise: full)) } else { removed.insert(id) }
            }
            HostJournal.note("caught up", ["device": holder, "from": "\(from)", "to": "\(rev)", "chats": "\(metas.count)", "removed": "\(removed.count)"])
            return send(
                .delta(
                    rev: rev, windows: changes.windows ? host.windows : nil, chats: metas.isEmpty ? nil : named(metas),
                    removed: removed.isEmpty ? nil : removed.sorted(), extras: changes.extras ? extras : nil, since: from))
        }
        send(.snapshot(rev: rev, windows: host.windows, chats: named(host.chats.map { HostMeta.meta($0, raise: full) }), extras: extras))
    }

    private func resumeFrom(_ control: GrantControl) -> Int? {
        let from: Int?
        if let at = helloAt ?? (socket as? NetLinkWire)?.linkAt {
            from = at.epoch == host.epoch ? at.rev : nil
        } else if let wire = socket as? NetLinkWire, wire.resumed {
            from = LinkResume.rev(wire.cursors)
        } else {
            from = nil
        }
        guard let from, let holder, host.linkedControl[holder] == control else { return nil }
        return from
    }

    private func attentionAfter() -> Int {
        guard let wire = socket as? NetLinkWire, let aid = LinkResume.aid(wire.cursors), aid <= host.attention.ledger.aid else { return 0 }
        return aid
    }

    private func gate() -> LinkRaiseGate? {
        if let raises { return raises }
        guard let binding = (socket as? NetLinkWire)?.bindingDigest else { return nil }
        let made = LinkRaiseGate(binding: binding, clock: { [host] in MainActor.assumeIsolated { host.now() } })
        raises = made
        return made
    }

    private func raise(_ incoming: LinkRaiseWire.Incoming) {
        guard current() != nil else { return }
        let who = deviceId.map { $0.uuidString.lowercased() }
        switch incoming {
        case .challenge(let ask):
            guard let gate = gate() else { return send(.result(.init(id: "raise.chal:" + ask.id, ok: false, code: .raiseMode))) }
            let (reply, nonce) = gate.challenged(ask)
            if LinkRaiseGate.arsenalTier(ask.modeId) != nil, let hc = host.chat(ask.chatId) {
                if raiseRevs.count >= Self.raiseRevsMost { raiseRevs.removeAll() }
                raiseRevs[nonce] = (hc.id, hc.record.arsenalRev ?? 0)
            }
            sendRaw(reply)
        case .raise(let id, let signed):
            let bound = raiseRevs.removeValue(forKey: signed.nonce)
            guard let gate = gate() else { return send(.result(.init(id: id, ok: false, code: .raiseMode))) }
            if case .refused(let code, let message) = gate.verify(signed, raiseKey: device?.raiseKey) {
                HostJournal.audit("raise", ["device": who, "mode": signed.modeId, "ok": "0"])
                return send(.result(.init(id: id, ok: false, code: code, message: message)))
            }
            HostJournal.audit("raise", ["device": who, "mode": signed.modeId, "ok": "1"])
            if signed.modeId == LinkRaiseWire.revokeMac, let phone = device {
                return host.revokeMac(id, mac: signed.chatId, by: phone) { send(.result($0)) }
            }
            let tier = LinkRaiseGate.arsenalTier(signed.modeId)
            if tier == "device" { return send(.result(.init(id: id, ok: false, code: .raiseMode, message: LinkPolicy.deviceAtMacLine))) }
            let command: LinkCommand =
                if let tier {
                    .control(.chatSetArsenal, Self.phoneTier(signed.chatId, tier, rev: bound.flatMap { host.chat(signed.chatId)?.id == $0.chatId ? $0.rev : nil }))
                } else {
                    .setMode(chatId: signed.chatId, modeId: signed.modeId)
                }
            if let result = host.apply(command, id: id, control: .full, phone: true, fingerprint: tier == nil, reply: { [weak self] result in self?.send(.result(result)) }) {
                send(.result(result))
            }
        case .key(let id, _):
            send(.result(.init(id: "raise.key:" + id, ok: false, code: .deniedControl, message: "A new fingerprint key is allowed on your Mac.")))
        case .malformed(let id, let type):
            send(.result(.init(id: type == LinkRaiseWire.raise ? id : "\(type):\(id)", ok: false, code: .invalid)))
        }
    }

    static let raiseRevsMost = 32

    static func phoneTier(_ chatId: String, _ tier: String, rev: Int?) -> ControlArgs {
        var args = ControlArgs(chatId: chatId, tier: tier)
        args.rev = rev
        return args
    }

    func takesPushes() -> Bool {
        if !onScreen { missed = true }
        return onScreen
    }

    private func presence(_ onScreen: Bool, chatId: String?) {
        lookingAt = chatId
        let back = onScreen && !self.onScreen
        self.onScreen = onScreen
        guard onScreen else { return }
        if back, missed, let control = current() {
            missed = false
            sendState(control, from: sentControl == control ? sentRev : nil)
            if let chatId, owedTx[chatId] != nil, let hc = host.chat(chatId) { page(hc, last: nil) }
            return
        }
        if let chatId { catchUp(chatId) }
    }

    struct OwedTx {
        var upserts = Set<String>()
        var removed = Set<String>()
        var turns = Set<String>()
        var order = false
        var whole = false
        static let most = 200

        mutating func add(upserts: [LinkEntry], removed: [String], order: Bool, turns: [LinkTurn]) {
            guard !whole else { return }
            self.upserts.formUnion(upserts.map(\.id))
            self.removed.formUnion(removed)
            self.turns.formUnion(turns.map(\.id))
            self.order = self.order || order
            if self.upserts.count > Self.most { self = OwedTx(whole: true) }
        }
    }

    private func catchUp(_ chatId: String) {
        guard let owed = owedTx[chatId], let hc = host.chat(chatId), var follow = following[chatId] else { return }
        if owed.whole {
            send(.txReset(chatId: chatId))
            return page(hc, last: nil)
        }
        owedTx[chatId] = nil
        let entries = hc.entries
        let present = Set(entries.map(\.id))
        let turns = owed.turns.sorted().compactMap { hc.turns[$0] }
        follow.txRev += 1
        following[chatId] = follow
        send(.txDelta(.init(
            chatId: chatId, txRev: follow.txRev, upserts: entries.filter { owed.upserts.contains($0.id) }, removed: owed.removed.subtracting(present).sorted(),
            order: owed.order ? entries.map(\.id) : nil, turns: turns.isEmpty ? nil : turns)))
    }

    private func shown(_ args: ControlArgs, id: String) -> LinkMessage.Result {
        guard let control = current() else { return .init(id: id, ok: false, code: .deniedControl, message: LinkPolicy.watchOnly) }
        if case .deny(let code, let message) = LinkPolicy.checkBox(.windowShown, args, nil, control: control == .full ? .full : .standard) {
            if code == .deniedControl { denied(ControlKind.windowShown.rawValue) }
            return .init(id: id, ok: false, code: code, message: message)
        }
        guard let windowId = args.windowId else { return .init(id: id, ok: false, code: .invalid, message: "Name the window.") }
        let chatId = args.chatId.flatMap { host.chat($0) }.flatMap { HostDaemon.windowID($0.record.folder) == windowId ? $0.id : nil }
        guard shownTabs[windowId] != chatId else { return .init(id: id, ok: true) }
        if let chatId {
            shownTabs[windowId] = chatId
            shownAt = host.nextShown()
        } else {
            shownTabs[windowId] = nil
        }
        host.shownChanged()
        return .init(id: id, ok: true)
    }

    var shownName: String { device?.name ?? grant?.name ?? "the Mac" }

    func select(windowId: String, chatId: String) { sendRaw(StreamWire.encode(WindowShown.Select(windowId: windowId, chatId: chatId))) }

    private func files(_ kind: ControlKind, _ args: ControlArgs, id: String) {
        guard let control = current() else { return }
        if control == .act, kind == .fsList || kind == .fsMkdir { return homeFolders(kind, args, id: id) }
        if case .deny(let code, let message) = LinkPolicy.checkBox(kind, args, nil, control: control == .full ? .full : .standard) {
            if code == .deniedControl { denied(kind.rawValue) }
            return sendRaw(StreamWire.encode(FilesResult.refused(id, code, message)))
        }
        let home = HostPaths.home(host.sessionEnv).path
        let files = HostFiles(home: home, served: host.config.folders)
        if kind == .fsWatch { return sendRaw(StreamWire.encode(watch(args.folders ?? [], files: files, id: id))) }
        let op: FileControl
        switch kind.route {
        case .files(let file): op = file
        case .pipe(let pipeOp): return pipe(kind, pipeOp, args, id: id)
        default: return sendRaw(StreamWire.encode(FilesResult.refused(id, .invalid, LinkPolicy.notTaken)))
        }
        if kind == .fsCancel {
            let copy = args.copyId.flatMap { copies[$0] }
            copy?.cancel()
            let usage = args.copyId.flatMap { usages[$0] }
            usage?.cancel()
            return sendRaw(StreamWire.encode(copy == nil && usage == nil ? FilesResult.refused(id, .goneFile, "That copy isn't running.") : FilesResult(id: id, ok: true)))
        }
        let counting = UsageRun(progress: { [weak self] usage in
            let frame = StreamWire.encode(FilesUsage(id: id, usage: usage))
            Task { @MainActor in self?.sendRaw(frame) }
        })
        if kind == .fsUsage { usages[id] = counting }
        let copying = CopyRun { [weak self] bytes, total in
            let frame = StreamWire.encode(FilesProgress(id: id, bytes: bytes, total: total))
            Task { @MainActor in self?.sendRaw(frame) }
        }
        if kind == .fsCopy { copies[id] = copying }
        let upload: URL? = kind == .fsWrite ? args.blob.flatMap { host.blobs[$0] } : nil
        if kind == .fsWrite, args.blob != nil, upload == nil {
            return sendRaw(StreamWire.encode(FilesResult.refused(id, .goneBlob, "That upload isn't on the box any more.")))
        }
        let trash = host.filesTrash ?? HostFiles.Trash.standard(home: home)
        let run = SearchRun { [weak self] hits in
            let page = StreamWire.encode(FilesHits(id: id, hits: hits))
            Task { @MainActor in self?.sendRaw(page) }
        }
        if kind == .fsSearch {
            searching?.cancel()
            searching = run
        }
        if kind == .fsWork {
            return sendRaw(StreamWire.encode(files.work(id: id, path: args.path ?? "", look: { [host] in host.lastWorkSeen($0) })))
        }
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> FilesResult in
                switch op {
                case .fsList: return files.list(id: id, path: args.path, hidden: args.hidden == true)
                case .fsRead:
                    if let offset = args.offset { return files.bytes(id: id, path: args.path ?? "", offset: offset, max: args.max, base: args.base) }
                    return files.read(id: id, path: args.path ?? "", max: args.max, base: args.base)
                case .fsMkdir: return files.mkdir(id: id, path: args.path ?? "")
                case .fsWrite:
                    let bytes: Data? =
                        if let upload { try? Data(contentsOf: upload) } else if let text = args.text { Data(text.utf8) } else { args.data.flatMap { Data(base64Encoded: $0) } }
                    guard let bytes else { return .refused(id, .invalid, "Nothing to write.") }
                    return files.write(id: id, path: args.path ?? "", bytes: bytes, base: args.base)
                case .fsCreate: return files.create(id: id, path: args.path ?? "", dir: args.dir == true)
                case .fsRename: return files.rename(id: id, from: args.from ?? "", to: args.to ?? "")
                case .fsDelete where args.landing == true: return files.trashLanding(id: id, path: args.path ?? "", trash: trash)
                case .fsDelete: return files.delete(id: id, path: args.path ?? "", trash: trash)
                case .fsStat: return files.statFolder(id: id, path: args.path ?? "")
                case .fsFind: return files.find(id: id, path: args.path ?? "")
                case .syncApply: return files.apply(id: id, root: args.root ?? "", deletes: args.deletes ?? [], mkdirs: args.mkdirs ?? [])
                case .fsCopy: return files.copy(id: id, from: args.from ?? "", to: args.to ?? "", run: copying, resume: args.resume == true)
                case .fsCount: return files.count(id: id, path: args.path ?? "")
                case .fsUsage: return files.usage(id: id, path: args.path ?? "", run: counting)
                case .fsSearch:
                    return files.search(id: id, root: args.root ?? "", query: args.query ?? "", text: args.mode == "text", max: args.max, run: run)
                case .fsWatch, .fsCancel, .fsWork: return .refused(id, .invalid, LinkPolicy.notTaken)
                }
            }.value
            if kind == .fsCopy { self?.copies[id] = nil }
            if kind == .fsUsage { self?.usages[id] = nil }
            self?.sendRaw(Self.fitted(result))
            if kind == .syncApply {
                HostJournal.note("sync.apply", [
                    "folder": args.root, "ok": result.ok ? "1" : "0", "deleted": result.deleted.map(String.init), "made": result.made.map(String.init),
                    "skipped": result.skipped.map(String.init), "code": result.code?.rawValue,
                ])
            } else if kind == .fsDelete, args.landing == true {
                HostJournal.note("landing trashed", ["ok": result.ok ? "1" : "0", "code": result.code?.rawValue])
            }
            if result.ok, let self {
                switch op {
                case .fsWrite, .fsCreate, .fsDelete: if let path = args.path { self.host.git.touched(path) }
                case .syncApply: if let root = args.root { self.host.git.touched(root) }
                case .fsRename: for path in [args.from, args.to].compactMap({ $0 }) { self.host.git.touched(path) }
                case .fsCopy: if let path = args.to { self.host.git.touched(path) }
                case .fsList, .fsRead, .fsMkdir, .fsSearch, .fsWatch, .fsCount, .fsCancel, .fsStat, .fsFind, .fsUsage, .fsWork: break
                }
            }
        }
    }

    private func pipe(_ kind: ControlKind, _ op: PipeControl, _ args: ControlArgs, id: String) {
        func answer(_ result: Result<Data?, HostPipes.Refusal>) {
            switch result {
            case .success(let ticket):
                var done = FilesResult(id: id, ok: true)
                done.ticket = ticket?.base64EncodedString()
                sendRaw(StreamWire.encode(done))
            case .failure(let refusal):
                sendRaw(StreamWire.encode(FilesResult.refused(id, refusal.code, refusal.message)))
            }
        }
        guard let device = deviceId, peer != nil else {
            return answer(.failure(HostPipes.Refusal(code: .deniedControl, message: "Copies over KoreNet need this device on KoreNet.")))
        }
        guard !isPhone else {
            denied(kind.rawValue)
            return answer(.failure(HostPipes.Refusal(code: .deniedControl, message: "Copies go from a Mac with full control.")))
        }
        let who = device.uuidString.lowercased()
        switch op {
        case .pipeOpen:
            let opened = host.pipes.open(argv: args.argv ?? [], device: device, served: host.config.folders)
            if case .failure(let refusal) = opened { HostJournal.audit("pipe", ["device": who, "refused": refusal.message]) }
            answer(opened.map { $0 })
        case .pipeExpect:
            guard ownerMac else { return answer(.failure(HostPipes.Refusal(code: .deniedControl, message: "Only an owner Mac sets up a copy between boxes."))) }
            guard let ticket = args.ticket.flatMap({ Data(base64Encoded: $0) }), let from = args.device.flatMap(UUID.init(uuidString:)) else {
                return answer(.failure(HostPipes.Refusal(code: .invalid, message: "Name the ticket and the box.")))
            }
            answer(host.pipes.expect(ticket: ticket, device: from, path: args.path ?? "", served: host.config.folders).map { nil })
        case .pipeSend:
            guard ownerMac else { return answer(.failure(HostPipes.Refusal(code: .deniedControl, message: "Only an owner Mac sets up a copy between boxes."))) }
            host.pipeSend(args, id: id, from: self)
        }
    }

    private func homeFolders(_ kind: ControlKind, _ args: ControlArgs, id: String) {
        let home = HostPaths.home(host.sessionEnv).path
        if case .deny(let code, let message) = LinkPolicy.checkHomeFolders(kind, args, home: home) {
            return sendRaw(StreamWire.encode(FilesResult.refused(id, code, message)))
        }
        let files = HostFiles(home: home, served: [])
        let who = device?.id.uuidString.lowercased() ?? grant?.name
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                kind == .fsMkdir ? files.mkdir(id: id, path: args.path ?? "") : files.folders(id: id, path: args.path)
            }.value
            if kind == .fsMkdir { HostJournal.audit("mkdir", ["device": who, "path": result.path ?? args.path, "ok": result.ok ? "1" : "0"]) }
            self?.sendRaw(StreamWire.encode(result))
        }
    }

    private func watch(_ asked: [String], files: HostFiles, id: String) -> FilesResult {
        var wanted: [(path: String, real: String)] = []
        for folder in asked {
            guard case .success(let place) = files.place(folder, .served), HostFiles.look(place.real)?.kind == .dir else { continue }
            wanted.append(place)
        }
        if wanted.isEmpty {
            watches?.stop()
            watches = nil
            return FilesResult(id: id, ok: true, watching: true)
        }
        let watches = self.watches ?? FolderWatches { [weak self] changed in
            self?.sendRaw(StreamWire.encode(changed))
            for folder in changed.folders { self?.host.git.touched(folder) }
        }
        self.watches = watches
        return FilesResult(id: id, ok: true, watching: watches.set(wanted))
    }

    private func logins(_ kind: ControlKind, _ op: LoginControl, _ args: ControlArgs, id: String) {
        guard let control = current() else { return }
        guard ownerMac else {
            denied(kind.rawValue)
            return sendRaw(StreamWire.encode(LoginMoveResult.refused(id, .deniedControl, LinkLogins.ownerOnly)))
        }
        if case .deny(let code, let message) = LinkPolicy.checkBox(kind, args, nil, control: control == .full ? .full : .standard) {
            if code == .deniedControl { denied(kind.rawValue) }
            return sendRaw(StreamWire.encode(LoginMoveResult.refused(id, code, message)))
        }
        let moves = host.loginMoves
        let phase = args.phase.flatMap(MovePhase.init(rawValue:))
        switch (op, phase) {
        case (.accountImport, .prepare?): sendRaw(StreamWire.encode(moves.importPrepare(args, id: id)))
        case (.accountImport, .commit?):
            Task { [weak self] in
                let result = await moves.importCommit(args, id: id)
                self?.sendRaw(StreamWire.encode(result))
            }
        case (.accountImport, .abort?): sendRaw(StreamWire.encode(moves.importAbort(args, id: id)))
        case (.accountExport, .prepare?): sendRaw(StreamWire.encode(moves.exportPrepare(args, id: id)))
        case (.accountExport, .commit?): sendRaw(StreamWire.encode(moves.exportCommit(args, id: id)))
        case (.accountExport, .abort?): sendRaw(StreamWire.encode(moves.exportAbort(args, id: id)))
        case (.accountFingerprints, _), (.accountImport, nil), (.accountExport, nil): sendRaw(StreamWire.encode(moves.fingerprints(args, id: id)))
        }
    }

    private func moves(_ kind: ControlKind, _ op: MoveControl, _ args: ControlArgs, id: String) {
        guard let control = current() else { return }
        if case .deny(let code, let message) = LinkPolicy.checkBox(kind, args, nil, control: control == .full ? .full : .standard) {
            if code == .deniedControl { denied(kind.rawValue) }
            return sendRaw(StreamWire.encode(MoveResult.refused(id, code, message)))
        }
        switch op {
        case .chatRelease:
            Task { [weak self, host] in
                guard let self else { return }
                let result = await host.release(args, id: id, from: self)
                self.sendRaw(StreamWire.encode(result))
            }
        case .chatAdopt:
            Task { [weak self, host] in
                guard let self else { return }
                let result = await host.adopt(args, id: id, from: self)
                self.sendRaw(StreamWire.encode(result))
            }
        case .chatMirror: sendRaw(StreamWire.encode(host.mirror(args, id: id, from: self)))
        case .chatCopy: sendRaw(StreamWire.encode(host.copyOut(args, id: id, from: self)))
        case .chatAdoptCopy: sendRaw(StreamWire.encode(host.adoptCopy(args, id: id, from: self)))
        case .windowSide:
            Task { [weak self, host] in
                let result = await host.side(args, id: id, from: self)
                self?.sendRaw(StreamWire.encode(result))
            }
        case .syncFlush: flushSync(args.folder.map(HostDaemon.standard) ?? "", id: id)
        }
    }

    private func flushSync(_ folder: String, id: String) {
        guard let watch = syncs[folder] else { return sendRaw(StreamWire.encode(MoveResult(id: id, ok: true, settled: true, watching: false))) }
        Task { [weak self] in
            let end = Date().addingTimeInterval(Self.flushWait)
            while watch.unsettled > 0, Date() < end {
                watch.flushNow()
                try? await Task.sleep(for: .milliseconds(50))
            }
            let left = watch.unsettled
            self?.sendRaw(StreamWire.encode(MoveResult(id: id, ok: true, settled: left == 0, pending: left, watching: true)))
        }
    }

    static let flushWait: TimeInterval = 10

    private func sync(_ kind: ControlKind, folder: String?, id: String) -> LinkMessage.Result {
        guard let control = current() else { return .init(id: id, ok: false, code: .deniedControl, message: "This link has ended.") }
        guard control != .watch else {
            denied(kind.rawValue)
            return .init(id: id, ok: false, code: .deniedControl, message: LinkPolicy.watchOnly)
        }
        if case .deny(let code, let message) = LinkPolicy.checkBox(kind, ControlArgs(folder: folder), nil, control: control == .full ? .full : .standard) {
            return .init(id: id, ok: false, code: code, message: message)
        }
        guard let folder = folder.map(HostDaemon.standard), host.serves(folder) else {
            return .init(id: id, ok: false, code: .goneFolder, message: "That folder isn't on this box.")
        }
        syncs.removeValue(forKey: folder)?.stop()
        guard kind == .syncWatch else { return .init(id: id, ok: true) }
        guard syncs.count < Self.maxWatches else {
            return .init(id: id, ok: false, code: .busy, message: "Too many folders are syncing on this connection.")
        }
        syncs[folder] = SyncWatch(folder: folder, gitEnv: host.sessionEnv) { [weak self] data in self?.sendSync(data) }
        return .init(id: id, ok: true)
    }

    static let maxWatches = 4

    private func layout(_ op: LayoutControl, _ args: ControlArgs, id: String) {
        if op == .chatReminder || op == .attnAck { return general(id, .control(op == .attnAck ? .attnAck : .chatReminder, args)) }
        guard let control = current() else { return send(.result(.init(id: id, ok: false, code: .deniedControl, message: "This link has ended."))) }
        let kind: ControlKind = op == .layoutImport ? .layoutImport : .layoutRollback
        if case .deny(let code, let message) = LinkPolicy.checkBox(kind, args, nil, control: control == .full ? .full : .standard) {
            denied(kind.rawValue)
            return send(.result(.init(id: id, ok: false, code: code, message: message)))
        }
        if op == .layoutRollback { return sendRaw(StreamWire.encode(host.layoutRollback(id: id, from: self))) }
        guard let export = args.layout else { return }
        sendRaw(StreamWire.encode(host.layoutImport(export, id: id, from: self)))
    }

    static let layoutOps: Set<WindowControl> = [.tabMove, .groupSet, .groupEdit, .groupUngroup, .groupClose, .boardNew, .boardAttach, .boardDetach, .boardSection, .boardClose]

    private func syncTree(_ args: ControlArgs, id: String) {
        guard let control = current() else { return send(.result(.init(id: id, ok: false, code: .deniedControl, message: "This link has ended."))) }
        guard control != .watch else {
            denied(ControlKind.syncTree.rawValue)
            return send(.result(.init(id: id, ok: false, code: .deniedControl, message: LinkPolicy.watchOnly)))
        }
        if case .deny(let code, let message) = LinkPolicy.checkBox(.syncTree, args, nil, control: control == .full ? .full : .standard) {
            return send(.result(.init(id: id, ok: false, code: code, message: message)))
        }
        guard let folder = args.folder.map(HostDaemon.standard), let watch = syncs[folder], args.watch == nil || args.watch == watch.id else {
            return send(.result(.init(id: id, ok: false, code: .goneWatch, message: "That watch isn't kept any more.")))
        }
        guard let listing = watch.treeListing(args.folders ?? []) else {
            return send(.result(.init(id: id, ok: false, code: .busy, message: "That folder's tree isn't ready.")))
        }
        let reply: [String: Any] = ["t": "result", "id": id, "ok": true, "tree": listing]
        sendRaw((try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data())
    }

    private var syncClient: String? { deviceId.map { $0.uuidString.lowercased() } ?? grant.map { "grant:" + $0.name } }

    func handOver(folder: String, id: String, client: String) -> SyncWatch? {
        guard syncClient == client, let watch = syncs[folder], watch.id == id else { return nil }
        syncs[folder] = nil
        return watch
    }

    private func resumeSync(folder: String?, watch id: String, seen: Int?, id command: String) {
        let gone = LinkMessage.Result(id: command, ok: false, code: .goneWatch, message: "That watch isn't kept any more.")
        guard let client = syncClient, let folder = folder.map(HostDaemon.standard), let control = current(), control != .watch, host.serves(folder),
              syncs[folder]?.id != id, syncs.count < Self.maxWatches
        else { return send(.result(gone)) }
        let watch = host.unpark(client: client, folder: folder, id: id)
            ?? host.connections.lazy.compactMap { [self] in $0 === self ? nil : $0.handOver(folder: folder, id: id, client: client) }.first
        guard let watch else { return send(.result(gone)) }
        guard watch.resumable, let seen, let missed = watch.since(seen) else {
            watch.stop()
            return send(.result(gone))
        }
        syncs.removeValue(forKey: folder)?.stop()
        syncs[folder] = watch
        send(.result(.init(id: command, ok: true)))
        let said = (try? JSONSerialization.data(
            withJSONObject: ["t": "sync.changed", "folder": folder, "paths": [Any](), "resumed": true, "watch": id], options: [.sortedKeys])) ?? Data()
        sendSync(said)
        for frame in missed { sendSync(frame) }
        watch.push = { [weak self] data in self?.sendSync(data) }
    }

    private var syncPieces: [Data] = []
    var syncPace: Int?
    private var syncSpent = 0
    private var refilling = false

    private func sendSync(_ data: Data) {
        syncPieces.append(data)
        sendSyncPieces()
    }

    private func sendSyncPieces() {
        while !syncPieces.isEmpty, socket.backlog < HostSocket.lowWater {
            if let pace = syncPace, syncSpent >= pace { return refillSync() }
            let piece = syncPieces.removeFirst()
            syncSpent += piece.count
            put(piece)
        }
    }

    static let paceFloor = 64 << 10
    static var paceTick: @MainActor () async -> Void = { try? await Task.sleep(for: .seconds(1)) }

    private func refillSync() {
        guard !refilling else { return }
        refilling = true
        Task { @MainActor [weak self] in
            await Self.paceTick()
            guard let self else { return }
            self.refilling = false
            self.syncSpent = max(0, self.syncSpent - (self.syncPace ?? self.syncSpent))
            self.sendSyncPieces()
        }
    }

    func sent(_ rev: Int) -> Int {
        sentRev = rev
        return rev
    }

    func delta(windows: [LinkWindow]?, chats: [ChatMeta]) {
        guard takesPushes() else { return }
        let rev = sent(host.revs.rev)
        let chats = held == nil ? named(chats) : chats
        send(.delta(rev: rev, windows: windows, chats: chats.isEmpty ? nil : chats, removed: nil))
    }

    private func named(_ metas: [ChatMeta]) -> [ChatMeta] {
        guard var lists = listsHeld else { return metas }
        let out = metas.map { meta -> ChatMeta in
            guard let commands = meta.commands else { return meta }
            var meta = meta
            let hash = LinkHash.of(commands)
            meta.commandsHash = hash
            if !lists.insert(hash).inserted { meta.commands = nil }
            return meta
        }
        listsHeld = lists
        return out
    }

    func page(_ hc: HostChat, last: Int?) {
        guard var follow = following[hc.id] else { return }
        owedTx[hc.id] = nil
        follow.txRev += 1
        following[hc.id] = follow
        var count = min(last ?? follow.last, hc.entries.count)
        while true {
            let shown = Array(hc.entries.suffix(count))
            let turnIds = Set(shown.compactMap(\.turn))
            let turns = turnIds.compactMap { hc.turns[$0] }.sorted { $0.startedAt < $1.startedAt }
            let page = LinkMessage.txPage(chatId: hc.id, txRev: follow.txRev, entries: shown, turns: turns, hasEarlier: hc.entries.count > shown.count)
            if count <= 1 || ((try? page.encoded())?.count ?? 0) <= Self.pageBudget {
                (follow.last, follow.first) = (shown.count, shown.first?.id)
                following[hc.id] = follow
                return send(page)
            }
            count /= 2
        }
    }

    static let pageBudget = 900 * 1024

    func prepend(_ hc: HostChat, count: Int) {
        guard var follow = following[hc.id] else { return }
        let entries = hc.entries
        let top = follow.first.flatMap { first in entries.firstIndex { $0.id == first } } ?? max(0, entries.count - follow.last)
        var take = min(count, top)
        while true {
            let older = Array(entries[(top - take)..<top])
            let turnIds = Set(older.compactMap(\.turn))
            let turns = turnIds.compactMap { hc.turns[$0] }.sorted { $0.startedAt < $1.startedAt }
            let delta = LinkMessage.txDelta(.init(
                chatId: hc.id, txRev: follow.txRev + 1, upserts: older, removed: [], order: take > 0 ? entries[(top - take)...].map(\.id) : nil,
                turns: turns.isEmpty ? nil : turns, hasEarlier: top - take > 0))
            if take <= 1 || ((try? delta.encoded())?.count ?? 0) <= Self.pageBudget {
                follow.txRev += 1
                follow.last = entries.count - (top - take)
                follow.first = take > 0 ? entries[top - take].id : follow.first
                following[hc.id] = follow
                return send(delta)
            }
            take /= 2
        }
    }

    func txDelta(_ hc: HostChat, upserts: [LinkEntry], removed: [String], order: [String]?, turns: [LinkTurn]) {
        guard var follow = following[hc.id] else { return }
        guard takesPushes(), owedTx[hc.id] == nil else {
            return owedTx[hc.id, default: OwedTx()].add(upserts: upserts, removed: removed, order: order != nil, turns: turns)
        }
        follow.txRev += 1
        following[hc.id] = follow
        send(.txDelta(.init(chatId: hc.id, txRev: follow.txRev, upserts: upserts, removed: removed, order: order, turns: turns.isEmpty ? nil : turns)))
    }

    func txReset(_ hc: HostChat) {
        guard following[hc.id] != nil else { return }
        guard takesPushes(), owedTx[hc.id] == nil else { return owedTx[hc.id] = OwedTx(whole: true) }
        send(.txReset(chatId: hc.id))
        page(hc, last: nil)
    }

    private func blobGet(id: String, chatId: String, ref: String, variant: LinkMessage.Variant, offset: Int) {
        guard current() != nil else { return }
        guard let hc = host.chat(chatId) else { return send(.result(.init(id: id, ok: false, code: .goneChat, message: "That chat isn't on the box any more."))) }
        let draft = hc.draftFile(ref).map { (name: $0.name, kind: LinkAttachment.Kind.image, path: Optional(host.draftURL($0.sha256).path), bytes: Data?.none) }
        guard let file = draft ?? hc.attachment(ref) else { return send(.result(.init(id: id, ok: false, code: .deniedRef, message: "That isn't an attachment in this chat."))) }
        Task { [weak self] in
            let read = await Task.detached(priority: .userInitiated) { HostBlobs.read(path: file.path, bytes: file.bytes, kind: file.kind, variant: variant) }.value
            guard let self else { return }
            switch read {
            case .failure(let failure): send(.result(.init(id: id, ok: false, code: failure.code, message: failure.message)))
            case .success(let got):
                let start = min(max(offset, 0), got.data.count)
                let piece = got.data[got.data.startIndex + start..<got.data.startIndex + min(start + HostBlobs.piece, got.data.count)]
                send(.blobChunk(id: id, mime: got.mime, offset: start, total: got.data.count, data: Data(piece).base64EncodedString()))
            }
        }
    }

    private func earlier(_ chatId: String) {
        guard let control = current() else { return }
        guard control != .watch else {
            denied("tx.earlier")
            return send(.result(.init(id: "tx.earlier:" + chatId, ok: false, code: .deniedControl, message: LinkPolicy.watchOnly)))
        }
        guard let hc = host.chat(chatId), following[chatId] != nil else {
            return send(.result(.init(id: "tx.earlier:" + chatId, ok: false, code: .goneChat, message: "Follow that chat first.")))
        }
        guard let chat = host.live(hc) else { return send(.result(.init(id: "tx.earlier:" + chatId, ok: false, code: .busy, message: "Too many CLIs are running on this box."))) }
        let backend = chat.connect()
        Task { [weak self] in
            try? await backend.start()
            let read = await backend.earlier()
            guard let self else { return }
            host.armIdle(hc)
            let added = hc.prependEarlier(read?.events ?? [])
            prepend(hc, count: max(added, 1))
        }
    }

    private func entryMore(id: String, chatId: String, entryId: String, field: LinkMessage.Field, offset: Int) {
        let entry = host.chat(chatId)?.chat?.transcriptView.entries.first { $0.id.uuidString == entryId }
        let text: String? =
            switch field {
            case .text: entry?.text
            case .input: entry?.input
            case .result: entry?.result
            case .unknown: nil
            }
        guard let text else { return send(.result(.init(id: id, ok: false, code: .goneChat, message: "That entry's whole text isn't here now."))) }
        let piece = LinkProjection.piece(text, from: offset)
        send(.entryChunk(id: id, text: piece.text, offset: piece.offset, total: piece.total))
    }
}

extension LinkClient {
    static func fitted(_ result: FilesResult) -> Data {
        var result = result
        var data = StreamWire.encode(result)
        while data.count > LinkFrame.outboundMax, result.kind == .text, let text = result.text, !text.isEmpty {
            let keep = Int(Double(text.utf8.count) * Double(LinkFrame.outboundMax - 4096) / Double(data.count) * 0.95)
            var cut = text.utf8.prefix(max(0, keep))
            while !cut.isEmpty, String(cut) == nil { cut = cut.dropLast() }
            result.text = String(cut) ?? ""
            result.truncated = true
            data = StreamWire.encode(result)
        }
        return within(data)
    }

    static func within(_ payload: Data) -> Data {
        guard payload.count > LinkFrame.outboundMax,
            let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
            object["t"] as? String == "result" || object["type"] as? String == "result", let id = object["id"] as? String
        else { return payload }
        let megabytes = String(format: "%.1f", Double(payload.count) / 1_048_576)
        HostJournal.note("answer too large", ["id": String(id.prefix(64)), "bytes": String(payload.count)])
        return StreamWire.encode(FilesResult.refused(id, .tooLarge, "Too large to send over the link (\(megabytes) MB)."))
    }
}
