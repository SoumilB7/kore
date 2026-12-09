import Foundation
import KoreTrust
import LinkProtocol
import src

/// One client of the box: on the box's socket (`attach`), the challenge and a hello proven with
/// its grant's secret; over KoreNet (`HostNet`), a device whose identity proof already held. Then
/// the snapshot, followed transcripts and commands. Nothing of it runs between messages.
@MainActor
final class LinkClient {
    private let socket: any LinkWire
    unowned let host: HostDaemon
    private let nonce = LinkProof.random(32)
    private(set) var grant: Grant?
    /// Phase 18: the device as its record says now (a KoreNet session's), and its proof.
    private(set) var device: DeviceRecord?
    /// An upgraded grant's control as its device's record last read it.
    private var upgraded: GrantControl?
    private(set) var peer: VerifiedPeer?
    /// How it came: KoreNet over the tailnet, or SSH (`attach`, either link).
    let route: Binding.Route
    private(set) var proven = false
    /// The box's revision (`HostRevs`) this client was last sent: what it holds.
    private(set) var sentRev = 0
    /// 0.3.14 (S4): the revision its attach hello said it holds, in this box run or another.
    private var helloAt: LinkMessage.Cursor?
    /// Followed chats: the window (entries from the end) and the transcript's revision.
    private var following: [String: (last: Int, txRev: Int)] = [:]
    private var helloWait: DispatchWorkItem?
    /// Chats whose events this full grant follows (link 1.5), and its uploads.
    private var streaming: Set<String> = []
    private var uploads = LinkUploads()
    /// Catch-ups still to send, a part at a time as the socket drains (a log can be megabytes).
    private var catchUps: [CatchUp] = []

    private struct CatchUp {
        var chatId: String
        var log: String
        var reset: Bool
        var items: ArraySlice<StreamItem>
        /// Its start is still being read off the main thread: live items wait behind it.
        var loading = false
        /// A follow's: its last frame says the client is live from there (`ChatEvents.live`).
        var follow = false
    }
    /// The explorer's open folders, watched for this client (`fs.watch`).
    private var watches: FolderWatches?
    /// The search running for this client, stopped by the next or by the link ending.
    private var searching: SearchRun?
    /// Running `fs.copy`s by their command's id (`fs.cancel` stops one).
    private var copies: [String: CopyRun] = [:]
    /// Folder Info counts under way (`fs.usage`), by command id.
    private var usages: [String: UsageRun] = [:]
    /// `sync.watch`es, by folder; they end with the link.
    private var syncs: [String: SyncWatch] = [:]
    /// 1.12 `presence`: whether the client's user is looking at it, and at which chat. Off screen,
    /// it's sent attention only; what it missed comes as a snapshot once it's back, with the page of
    /// the chat it looks at (`lookingAt`) if that one changed. Its other followed chats that changed
    /// stay owed (`owedTx`) until it looks at one: then it gets what that one owes, by its tx cursor
    /// (0.3.14, §7b: a phone back on screen no longer takes a page per followed chat). A client that
    /// never says is on screen.
    private(set) var onScreen = true
    private(set) var lookingAt: String?
    /// 0.3.13: the hash of the CLIs the client said in its hello it holds (`Client.clisHash`).
    private var clisHeld: String?
    /// 0.3.13: the "/" lists the client holds by hash: those its hello named, and each sent since.
    /// Nil: a client that named none (an older one), sent every meta with its list as before.
    private var listsHeld: Set<String>?
    /// 0.3.14 (D1, `window.shown`): the chat this Mac shows in each box window, by window id, and
    /// when it last said one (the box's count): the latest Mac to say is the one a window is on.
    private(set) var shownTabs: [String: String] = [:]
    private(set) var shownAt = 0
    private var missed = false
    /// What each followed chat changed while this client wasn't taking it, by chat id.
    private var owedTx: [String: OwedTx] = [:]
    /// Phase 18: a phone's raises on this session (over its binding B), made at its first ask.
    private var raises: LinkRaiseGate?
    /// 0.3.14: the client's own capabilities, from its hello (`LinkMessage.Client.caps`).
    private(set) var caps: Set<String> = []
    /// 0.3.14 (F2): an attach hello's link version and client (name, build), kept for what's
    /// decided by them; nil over KoreNet, which has no link hello. Gate on `caps`, never on a minor.
    private(set) var proto: LinkVersion?
    private(set) var clientInfo: (name: String, build: String)?
    /// The grant the state it was last sent was made for.
    private var sentControl: GrantControl?
    /// A phone's Arsenal raise: the tier's version when its challenge went, by the challenge's
    /// nonce, so the raise names the version it was signed over (M2). Spent with the nonce.
    private var raiseRevs: [Data: (chatId: String, rev: Int)] = [:]

    init(socket: any LinkWire, host: HostDaemon) {
        self.socket = socket
        self.host = host
        route = .ssh
    }

    /// A KoreNet session's device: proven before the link starts.
    init(wire: any LinkWire, host: HostDaemon, device: DeviceRecord, peer: VerifiedPeer, route: Binding.Route) {
        socket = wire
        self.host = host
        self.device = device
        self.peer = peer
        self.route = route
    }

    // MARK: Who

    /// The device this link counts as: its session's, or the one its grant's Mac enrolled as.
    var deviceId: UUID? { device?.id ?? grant?.device }

    /// Who holds what this link does (a chat's owner, a shell, a call's answer): the device's id,
    /// else the grant's name.
    var holder: String? { deviceId.map { $0.uuidString.lowercased() } ?? grant?.name }

    /// Answers kept per device (a resend over another route reads the same one), per grant
    /// before a Mac has enrolled.
    var callKey: String? {
        if let deviceId { return "device|" + deviceId.uuidString.lowercased() }
        return grant.map { "grant|" + $0.name }
    }

    /// The mark on the rows its calls send (`StreamItem.by`), which it skips live: the grant's
    /// name on the SSH link a 1.x Mac reads, the device's id over KoreNet.
    var rowMark: String? { device != nil ? holder : grant?.name }

    /// What it may do, as last read.
    var control: GrantControl? {
        if let device { return GrantControl(device.allowed).map { Self.clamped($0, device) } }
        return grant?.control
    }

    /// What a record's abilities come to here: a Mac that isn't an owner never runs (LS3-10: no
    /// terminals, updates, jobs or Full access; it reads and asks). An allowed phone on KoreNet
    /// keeps what it was allowed however long its Mac is away (D20, S5): no vouch, lease or
    /// renewal; a removal lands when the Mac or the console reaches the box.
    static func clamped(_ control: GrantControl, _ record: DeviceRecord) -> GrantControl {
        var control = control
        if record.kind == .mac, !record.owner { control = min(control, .act) }
        return control
    }

    /// A Mac with full control: it may put the box's chats in Full access (owner, 2026-11-22).
    /// A phone never does, whatever its grant.
    var mayFullAccess: Bool { control == .full && device?.kind != .phone }

    /// A phone: whatever its grant, never a box's terminal, pipe, raw chat call, update or jobs
    /// (KoreNet's hardening, owner 0.3.10b: one device's compromise mustn't reach the others').
    var isPhone: Bool { device?.kind == .phone }

    /// An owner Mac proven over KoreNet: may set the box's devices.
    var ownerMac: Bool { peer != nil && device?.kind == .mac && device?.owner == true }

    /// The journal's names for it.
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
            // A device says its caps in its KoreNet hello (a phone's `layout-authority`, S6d).
            caps = Set((socket as? NetLinkWire)?.linkCaps ?? [])
            // 0.3.14: a client whose KoreNet hello says it reads deflated frames gets them from
            // the welcome on (no link message can come before it).
            if host.offersDeflate, (socket as? NetLinkWire)?.linkCaps.contains(LinkZip.cap) == true { zipOut = true }
            // 0.3.14: dialled beside the device's live link (`LinkStandby`): that one stays until
            // this one takes over; meanwhile this one isn't routed to.
            standby = host.offersStandby && (socket as? NetLinkWire)?.linkCaps.contains(LinkStandby.hint) == true
            if !standby { host.replace(self) }
            HostJournal.audit("connect", ["device": device.id.uuidString.lowercased(), "name": device.name, "route": route.rawValue, "control": control?.rawValue])
            if let wire = socket as? NetLinkWire, wire.resumed, wire.awaitingCursors {
                // A resume: its cursors come first, then the welcome answers them. A client
                // with none sends something else first; at most a second goes by. Until then
                // nothing goes ahead of the welcome (`held`).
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
        // A client that hasn't proven itself in 10 s is closed: the one wait while it connects.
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

    /// Bytes on this link by frame type, each way, as sent and as they went (`LinkZip`).
    let linkBytes = LinkBytes()
    /// The client said it reads deflated frames (`LinkZip.capsType`): this one's large ones go so.
    private(set) var zipOut = false

    /// 0.3.14 (`LinkStandby`): dialled beside the device's live link, not routed to until its
    /// `link.take`.
    private(set) var standby = false
    /// Its device's newer link took over (`link.take`): it answers what it was asked, and nothing
    /// is routed to it until the Mac closes it.
    var retired = false
    /// What may be picked to carry a call, a chat's events or a shown window.
    var routes: Bool { !standby && !retired }

    /// Every frame to this client, deflated when it's large and the client reads them.
    @discardableResult
    private func put(_ payload: Data) -> Bool {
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

    /// What's sent to a resume before its welcome: it can't place anything ahead of it, so it
    /// waits and goes after it. A state change (`delta`) is dropped: the welcome's snapshot is
    /// newer. Its leaving goes at once.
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

    /// The device book couldn't be read: nothing is let through on a guess (LS3-6).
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
        // 0.3.14: a client that takes watches up again has them kept for its next link.
        for watch in syncs.values {
            if let client = syncClient, watch.keeps, watch.resumable { host.park(watch, client: client) } else { watch.stop() }
        }
        syncs = [:]
        watches?.stop()
        watches = nil
        searching?.cancel()
        searching = nil
        // A copy whose asker has gone stops, its partial copy removed.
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

    /// A device's finished uploads not yet sent (a full grant's aren't counted): at most
    /// `heldMax`, each kept `heldFor`, as a Mac keeps a phone's.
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

    /// Bytes waiting for this client: a terminal reads on only below `HostSocket.lowWater`.
    var backlog: Int { socket.backlog }

    /// 0.3.14 (§7b, `LinkPace`): the round trip the Mac said it measures (nil: not said, or a
    /// client that doesn't), and whether its link dropped lately.
    private(set) var roundTrip: Duration?
    private(set) var flaky = false
    /// The queue a test says it has (a real one fills only on a congested socket).
    var backlogSeen: Int?
    /// How often a chat it follows may stream to it: its link's, and this box's queue to it.
    var pace: LinkPace { LinkPace.of(roundTrip: roundTrip, flaky: flaky, backlog: backlogSeen ?? backlog) }

    /// A chat's items, in frames; this client's own rows are marked `by` it. Live items go at once
    /// (a part at most); a catch-up goes a part at a time, each once the socket has drained, and
    /// live items for that chat wait behind it.
    func events(_ hc: HostChat, _ items: [StreamItem], reset: Bool) {
        guard reset || !items.isEmpty else { return }
        // A follow's catch-up given way to a reset still ends with its mark.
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

    /// A follow's catch-up is being read: live items for the chat wait until it's in.
    func catchUpStarts(_ chatId: String, log: String) {
        catchUps.removeAll { $0.chatId == chatId }
        catchUps.append(CatchUp(chatId: chatId, log: log, reset: false, items: [], loading: true, follow: true))
    }

    /// The catch-up read: it goes first, then what came live meanwhile that it doesn't hold.
    func catchUpRead(_ hc: HostChat, _ items: [StreamItem], reset: Bool) {
        guard let at = catchUps.firstIndex(where: { $0.chatId == hc.id && $0.loading }) else { return events(hc, items, reset: reset) }
        let last = items.last?.s ?? Int.min
        catchUps[at].items = items[...] + catchUps[at].items.filter { $0.s > last }
        catchUps[at].reset = reset
        catchUps[at].log = hc.stream.id
        catchUps[at].loading = false
        sendCatchUps()
    }

    /// Sends waiting catch-ups a frame at a time, while the socket's queue is short: each frame
    /// filled to `StreamWire.frameBudget` by its items' real sizes.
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

    /// What the link may do as its grant's file or its device's record says now (read on every
    /// command), within its kind's cap whoever issued the record (a box only reads, a phone reads
    /// and asks): a revoked or changed one ends the connection, a lowered one takes effect at once.
    /// A read that fails ends the link too (LS3-6): it says so, and the device dials again.
    func current() -> GrantControl? {
        if let device {
            let read: DeviceRecord?
            do {
                read = try host.devices.book.record(device.id)
            } catch {
                return unreadable(error)
            }
            // Its key changed (a handover on another link, the owner's console): this link proved
            // the old one, so it ends, said as a rekey, and the device dials again with its key.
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
        // An upgraded grant is its device's: removing the device ends it as well.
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

    /// A command refused for what the link may do: the journal says the command's kind, never
    /// what it carried.
    func denied(_ kind: String) {
        HostJournal.audit("denied", ["device": deviceId.map { $0.uuidString.lowercased() }, "grant": grant?.name, "kind": kind])
    }

    /// A call's id alone, read off one that isn't run.
    private struct CallID: Decodable { let id: String }

    /// 1.5's messages, read by their type: full grants only.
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
                // Answered by the call's own id, as any refusal is: a caller waits on it.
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

    // MARK: In

    private func received(_ frame: Data) {
        // 0.3.14: a deflated frame read as it was sent; a broken one, or one past the limit, ends the link.
        guard let data = try? LinkZip.unpack(frame, max: LinkFrame.inboundMax) else { return end(.invalid) }
        linkBytes.received(data, wire: frame.count)
        // The client reads deflated frames too: from now its large ones go so.
        let type = proven ? LinkBytes.type(data) : ""
        if type == LinkZip.capsType {
            if LinkZip.saysCaps(data), host.offersDeflate { zipOut = true }
            return
        }
        // 0.3.14: the Mac moved over to this link (`LinkStandby`): the device's others are retired.
        if type == LinkStandby.takeType {
            standby = false
            host.took(self)
            return
        }
        // 0.3.14: the Mac's round trip, for how often a chat streams to it (`LinkPace`).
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
        // Phase 18: a phone's raises, read before the link's own messages.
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
            following[chatId] = (min(max(last ?? 60, 1), 2000), 0)
            hc.txFollowed = true
            page(hc, last: nil)
            // A session the box never logged (opened before it read history in, or run in a
            // terminal here): its history is read in, and the page sent again once it is.
            host.readInPast(hc, watch: control != .act && control != .full)
        case .txMore(let chatId, let count):
            guard let hc = host.chat(chatId), let follow = following[chatId] else { return }
            following[chatId]?.last = min(follow.last + max(count, 0), 2000)
            page(hc, last: nil)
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
            // A box never asks a phone for its log (0.3.12): it goes to the phone's Mac only.
            break
        case .unknown(let type) where BoxAsk.types.contains(type):
            boxAsk(type, data)
        case .unknown(let type):
            stream(type, data)
        case .blobPutBegin(let uploadId, let name, let mime, let size, let sha256):
            // A full grant, or a device that acts (a phone), within the Mac's limits for phones.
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
            // A turn's change to a file, as a Mac answers it (act and full grants).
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
            // A folder's closed chats and its CLIs' past sessions (1.9: act and full grants).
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
                // 0.3.14: a watch kept through a drop, taken up again, or nothing (`gone.watch`).
                if kind == .syncWatch, let watch = args.watch, !watch.isEmpty {
                    return resumeSync(folder: args.folder, watch: watch, seen: args.seen, id: id)
                }
                // A new watch, or none: one kept for this client from before ends.
                if let client = syncClient, let folder = args.folder.map(HostDaemon.standard) { _ = host.unpark(client: client, folder: folder, id: nil) }
                send(.result(sync(kind, folder: args.folder, id: id)))
                if kind == .syncWatch, let folder = args.folder.map(HostDaemon.standard), let watch = syncs[folder] {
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
        // A device's files are its own uploads, not yet sent and not expired (as on a Mac), or
        // the chat's draft pictures (D5, `draft:<sha256>`).
        if control != .full, case .send(let chatId, _, let blobs) = command, !blobs.isEmpty {
            sweepHeld()
            guard blobs.allSatisfy({ unsent[$0] != nil || host.chat(chatId)?.draftFile($0) != nil }) else {
                return send(.result(.init(id: id, ok: false, code: .goneBlob, message: "A file wasn't uploaded, or expired. Attach it again.")))
            }
        }
        // A draft's pictures (D5) take only this device's own unsent uploads; another's id
        // names nothing (the box says which picture it lacks).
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
            // A folder served from now on, by whom (a phone's Open here, or the Mac's add).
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
        // 0.3.14: a client whose hello says it reads deflated frames gets them from the welcome on.
        if host.offersDeflate, caps.contains(LinkZip.cap) { zipOut = true }
        // An upgraded grant's device must still be allowed.
        guard current() != nil else { return }
        // The newest proven connection of a device (or grant) wins: the older one (a link that
        // died while the Mac slept) is told it was replaced.
        host.replace(self)
        helloWait?.cancel()
        proven = true
        HostJournal.note("connect", ["grant": grant.name, "control": control?.rawValue, "device": grant.device.map { $0.uuidString.lowercased() }])
        welcomed()
    }

    /// The link's welcome, snapshot and attention, once it's proven.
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

    /// The state a client starts from: what changed since `from` when the box still holds that
    /// (a reconnect's catch-up, 0.3.14 §7b: a drop with nothing changed costs a few bytes), else a
    /// snapshot. Either way it holds the box's newest revision after.
    private func sendState(_ control: GrantControl, from: Int?) {
        let full = control == .full
        // The CLIs' models go to an ask grant too (a phone picks a model), and their logins' usage;
        // they carry no account.
        let carried = host.linkClis
        let clis = control >= .act && !carried.isEmpty ? carried : nil
        // The CLIs the client already holds (its hello said their hash) aren't sent again on a
        // reconnect (a flaky network has many). An older client, or a phone, gets them all.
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

    /// The revision a new link's client holds of this box run: its hello's (an attach's, or a
    /// KoreNet one's) when it names this run, else a phone's resume cursor when its ticket was
    /// honoured (the same run). Nil: a snapshot. A device whose grant changed since gets one too:
    /// what it holds was made for the other.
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

    /// A resume's attention cursor (`{"attn":{"aid":N}}`): the turn ends after it are told again,
    /// unless it's from before this daemon started (an id past the ledger's), then all of them.
    private func attentionAfter() -> Int {
        guard let wire = socket as? NetLinkWire, let aid = LinkResume.aid(wire.cursors), aid <= host.attention.ledger.aid else { return 0 }
        return aid
    }

    // MARK: Raises (phase 18)

    private func gate() -> LinkRaiseGate? {
        if let raises { return raises }
        guard let binding = (socket as? NetLinkWire)?.bindingDigest else { return nil }
        let made = LinkRaiseGate(binding: binding, clock: { [host] in MainActor.assumeIsolated { host.now() } })
        raises = made
        return made
    }

    /// `raise.chal`, `raise` and `raise.key` from a phone: a nonce, a signed mode or Arsenal tier
    /// (up to Auto, never Bypass or Full access), and a new key (taken on the Mac only).
    private func raise(_ incoming: LinkRaiseWire.Incoming) {
        guard current() != nil else { return }
        let who = deviceId.map { $0.uuidString.lowercased() }
        switch incoming {
        case .challenge(let ask):
            guard let gate = gate() else { return send(.result(.init(id: "raise.chal:" + ask.id, ok: false, code: .raiseMode))) }
            let (reply, nonce) = gate.challenged(ask)
            // An Arsenal raise is bound to the tier's version now: the phone names none on the
            // wire, so a change on the box before its fingerprint lands refuses it (M2).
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
            // Arsenal's Device is the Mac's to give, with Touch ID there: a phone's never takes it.
            if tier == "device" { return send(.result(.init(id: id, ok: false, code: .raiseMode, message: LinkPolicy.deviceAtMacLine))) }
            let command: LinkCommand =
                if let tier {
                    .control(.chatSetArsenal, Self.phoneTier(signed.chatId, tier, rev: bound.flatMap { host.chat(signed.chatId)?.id == $0.chatId ? $0.rev : nil }))
                } else {
                    .setMode(chatId: signed.chatId, modeId: signed.modeId)
                }
            // A mode raise with the fingerprint reaches the CLI's own top mode (D13); a tier keeps
            // Arsenal's rules (Device needs the Mac's Touch ID).
            if let result = host.apply(command, id: id, control: .full, phone: true, fingerprint: tier == nil, reply: { [weak self] result in self?.send(.result(result)) }) {
                send(.result(result))
            }
        case .key(let id, _):
            send(.result(.init(id: "raise.key:" + id, ok: false, code: .deniedControl, message: "A new fingerprint key is allowed on your Mac.")))
        case .malformed(let id, let type):
            send(.result(.init(id: type == LinkRaiseWire.raise ? id : "\(type):\(id)", ok: false, code: .invalid)))
        }
    }

    /// Challenges bound to a tier's version kept at once, past which they're all let go (each
    /// lives 60 s; one let go refuses its raise as changed).
    static let raiseRevsMost = 32

    /// A phone's signed tier, on the version its challenge was bound to (nil: none bound).
    static func phoneTier(_ chatId: String, _ tier: String, rev: Int?) -> ControlArgs {
        var args = ControlArgs(chatId: chatId, tier: tier)
        args.rev = rev
        return args
    }

    // MARK: Presence (1.12)

    /// Whether this client takes deltas now: off screen it doesn't, and what it missed is sent
    /// whole once it's back.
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
            // What changed while it was away, by the revision it was last sent (0.3.14, §7b);
            // a snapshot once that's off the ring, or its grant changed.
            sendState(control, from: sentControl == control ? sentRev : nil)
            // Only the chat it looks at is paged; the others it followed wait until it looks.
            if let chatId, owedTx[chatId] != nil, let hc = host.chat(chatId) { page(hc, last: nil) }
            return
        }
        if let chatId { catchUp(chatId) }
    }

    /// A followed chat's changes this client hasn't had (it was off screen, or looking at another
    /// chat since it came back): the entries and turns by id, what went, whether the order moved.
    /// Past `most` entries, or after a reset, it owes the whole page.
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

    /// The chat it looks at now owes changes: one `tx.delta` of just those, on its tx cursor (the
    /// next `txRev`), or its page when it owes the whole.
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

    // MARK: Windows shown (D1)

    /// `window.shown`: a Mac with full control says the tab it shows in a box window; no chat,
    /// it shows none of the box's there. Every client's windows say it.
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

    /// Who the box names as showing a window: the device's name, else its grant's.
    var shownName: String { device?.name ?? grant?.name ?? "the Mac" }

    /// `window.select` to this Mac: the tab of `chatId` comes forward in its window.
    func select(windowId: String, chatId: String) { sendRaw(StreamWire.encode(WindowShown.Select(windowId: windowId, chatId: chatId))) }

    // MARK: Files (1.7)

    /// `fs.list`, `fs.read`, `fs.mkdir`: full grants only, each checked by the box's rules, then
    /// done off the main thread; the answer is a `FilesResult`.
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
        // A folder's Info: its totals go as they're counted; `fs.cancel` stops it.
        let counting = UsageRun(progress: { [weak self] usage in
            let frame = StreamWire.encode(FilesUsage(id: id, usage: usage))
            Task { @MainActor in self?.sendRaw(frame) }
        })
        if kind == .fsUsage { usages[id] = counting }
        // A copy's progress goes as it's made; `fs.cancel` stops it.
        let copying = CopyRun { [weak self] bytes, total in
            let frame = StreamWire.encode(FilesProgress(id: id, bytes: bytes, total: total))
            Task { @MainActor in self?.sendRaw(frame) }
        }
        if kind == .fsCopy { copies[id] = copying }
        // An upload's bytes, written in place (`fs.write` with `blob`).
        let upload: URL? = kind == .fsWrite ? args.blob.flatMap { host.blobs[$0] } : nil
        if kind == .fsWrite, args.blob != nil, upload == nil {
            return sendRaw(StreamWire.encode(FilesResult.refused(id, .goneBlob, "That upload isn't on the box any more.")))
        }
        let trash = host.filesTrash ?? HostFiles.Trash.standard(home: home)
        // A new search stops the one before it; its pages go as they're found.
        let run = SearchRun { [weak self] hits in
            let page = StreamWire.encode(FilesHits(id: id, hits: hits))
            Task { @MainActor in self?.sendRaw(page) }
        }
        if kind == .fsSearch {
            searching?.cancel()
            searching = run
        }
        // A folder's last work: one lookup in the box's book, its chat's title as it is now.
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
            self?.sendRaw(StreamWire.encode(result))
            if kind == .syncApply {
                HostJournal.note("sync.apply", [
                    "folder": args.root, "ok": result.ok ? "1" : "0", "deleted": result.deleted.map(String.init), "made": result.made.map(String.init),
                    "skipped": result.skipped.map(String.init), "code": result.code?.rawValue,
                ])
            } else if kind == .fsDelete, args.landing == true {
                HostJournal.note("landing trashed", ["ok": result.ok ? "1" : "0", "code": result.code?.rawValue])
            }
            // A file changed over the link: git's states there may have too (1.8).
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

    // MARK: Pipes (1.16)

    /// `pipe.open`: a device's own pipe session will bring the ticket (`HostPipes`). `pipe.expect`
    /// and `pipe.send`, box to box, from an owner Mac only.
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

    /// A phone's folder browser (an act grant): `fs.list` (subfolders only) and `fs.mkdir`, inside
    /// the home only, no hidden names (`LinkPolicy.checkHomeFolders`); a folder made is audited.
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

    /// `fs.watch`: these folders (inside served folders, links checked) watched for this client
    /// from now on, the ones before dropped; an empty list ends them.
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
            // An open folder's entries changed (any process's doing): git may say so too.
            for folder in changed.folders { self?.host.git.touched(folder) }
        }
        self.watches = watches
        return FilesResult(id: id, ok: true, watching: watches.set(wanted))
    }

    // MARK: Logins (1.14)

    /// `account.import`, `account.export`, `account.fingerprints`: the owner's Mac over KoreNet
    /// with the run ability only, each checked by the box's rules; the answer is a `LoginMoveResult`.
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

    // MARK: Moves (1.10)

    /// `chat.release`, `chat.adopt`, `chat.mirror`, `sync.flush` (and 1.11's `chat.copy`,
    /// `chat.adoptCopy`): full grants only, each checked by the box's rules; the answer is a `MoveResult`.
    private func moves(_ kind: ControlKind, _ op: MoveControl, _ args: ControlArgs, id: String) {
        guard let control = current() else { return }
        if case .deny(let code, let message) = LinkPolicy.checkBox(kind, args, nil, control: control == .full ? .full : .standard) {
            if code == .deniedControl { denied(kind.rawValue) }
            return sendRaw(StreamWire.encode(MoveResult.refused(id, code, message)))
        }
        switch op {
        case .chatRelease: sendRaw(StreamWire.encode(host.release(args, id: id, from: self)))
        case .chatAdopt: sendRaw(StreamWire.encode(host.adopt(args, id: id, from: self)))
        case .chatMirror: sendRaw(StreamWire.encode(host.mirror(args, id: id, from: self)))
        case .chatCopy: sendRaw(StreamWire.encode(host.copyOut(args, id: id, from: self)))
        case .chatAdoptCopy: sendRaw(StreamWire.encode(host.adoptCopy(args, id: id, from: self)))
        case .syncFlush: flushSync(args.folder.map(HostDaemon.standard) ?? "", id: id)
        }
    }

    /// `sync.flush`: this link's watch of the folder says what it has gathered now, and the answer
    /// goes once it has nothing left (its changes went before it), or after `flushWait` with how
    /// much is left. A folder this link doesn't watch is settled, `watching: false`.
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

    // MARK: Sync

    /// `sync.watch` / `sync.unwatch` for a folder the box serves (or one inside it). A watch
    /// starts after its result goes, so the list follows the result.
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
        syncs[folder] = SyncWatch(folder: folder) { [weak self] data in self?.sendSync(data) }
        return .init(id: id, ok: true)
    }

    /// `sync.watch`es one connection may hold at once.
    static let maxWatches = 4

    /// 0.3.14 `layout.import` (S4 a dry run, S6 the switch) and `layout.rollback`: full grants; a
    /// box chat's reminder (`chat.reminder`) and what a viewer saw (`attn.ack`) as any command.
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

    /// A box window's layout changes a device makes once the box lays them out: refused, saying
    /// to update, from one whose Kore is older than the switch (D17).
    static let layoutOps: Set<WindowControl> = [.tabMove, .groupSet, .groupEdit, .groupUngroup, .groupClose, .boardNew, .boardAttach, .boardDetach, .boardSection, .boardClose]

    /// 0.3.14 `sync.tree {folder, watch, folders}`: the tree watch's folders (`SyncWatch.treeListing`),
    /// as a result with `tree`. Not ready, or a folder too big: `busy`, and the client lists as before.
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

    /// 0.3.14: who this link's client is, for its watches kept through a drop: its device, else
    /// its grant.
    private var syncClient: String? { deviceId.map { $0.uuidString.lowercased() } ?? grant.map { "grant:" + $0.name } }

    /// The client's watch `id` of `folder`, if this link holds it, given up to the client's next
    /// link: a dropped link can still be here when its client is back.
    func handOver(folder: String, id: String, client: String) -> SyncWatch? {
        guard syncClient == client, let watch = syncs[folder], watch.id == id else { return nil }
        syncs[folder] = nil
        return watch
    }

    /// `sync.watch {folder, watch: id, seen}`: the client's watch from its last link, kept through
    /// the drop (or still held by that link, not yet seen to end), taken up here: said `resumed`,
    /// then what it sent after the client's `seen`th message, then live as before. One that can't
    /// be (ended, more came than it kept, the box restarted) is `gone.watch`: no list starts.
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

    /// `sync.changed` pieces waiting: a big folder's list goes a piece at a time, each once the
    /// socket has drained, so it never passes the socket's cap.
    private var syncPieces: [Data] = []

    private func sendSync(_ data: Data) {
        syncPieces.append(data)
        sendSyncPieces()
    }

    private func sendSyncPieces() {
        while !syncPieces.isEmpty, socket.backlog < HostSocket.lowWater { put(syncPieces.removeFirst()) }
    }

    // MARK: Out

    /// A delta of revision `rev` goes to this client: it holds that from now.
    func sent(_ rev: Int) -> Int {
        sentRev = rev
        return rev
    }

    func delta(windows: [LinkWindow]?, chats: [ChatMeta]) {
        guard takesPushes() else { return }
        let rev = sent(host.revs.rev)
        // A delta held for the welcome is dropped (`hold`): no list is counted as sent with it.
        let chats = held == nil ? named(chats) : chats
        send(.delta(rev: rev, windows: windows, chats: chats.isEmpty ? nil : chats, removed: nil))
    }

    /// 0.3.13: each meta's "/" list by its hash, the list itself only the first time this link
    /// carries it (or never, when the client's hello said it holds it). A box has a handful of
    /// distinct lists (a CLI's, by folder) under many chats: they were most of a snapshot (mybox,
    /// 2026-12-09: 118 KB of 137). A client that named no lists gets every one, as before.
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

    /// The followed window of a chat: its last entries, and their turns.
    func page(_ hc: HostChat, last: Int?) {
        guard var follow = following[hc.id] else { return }
        owedTx[hc.id] = nil
        follow.txRev += 1
        following[hc.id] = follow
        // A page stays under the client's frame limit: fewer of the newest entries when they don't fit.
        var count = min(last ?? follow.last, hc.entries.count)
        while true {
            let shown = Array(hc.entries.suffix(count))
            let turnIds = Set(shown.compactMap(\.turn))
            let turns = turnIds.compactMap { hc.turns[$0] }.sorted { $0.startedAt < $1.startedAt }
            let page = LinkMessage.txPage(chatId: hc.id, txRev: follow.txRev, entries: shown, turns: turns, hasEarlier: hc.entries.count > shown.count)
            if count <= 1 || ((try? page.encoded())?.count ?? 0) <= Self.pageBudget {
                return send(page)
            }
            count /= 2
        }
    }

    /// The most a page's frame carries, under `LinkFrame.outboundMax`.
    static let pageBudget = 900 * 1024

    func txDelta(_ hc: HostChat, upserts: [LinkEntry], removed: [String], order: [String]?, turns: [LinkTurn]) {
        guard var follow = following[hc.id] else { return }
        // Not taking it now (off screen), or it owes this chat already: kept for its cursor.
        guard takesPushes(), owedTx[hc.id] == nil else {
            return owedTx[hc.id, default: OwedTx()].add(upserts: upserts, removed: removed, order: order != nil, turns: turns)
        }
        follow.txRev += 1
        following[hc.id] = follow
        send(.txDelta(.init(chatId: hc.id, txRev: follow.txRev, upserts: upserts, removed: removed, order: order, turns: turns.isEmpty ? nil : turns)))
    }

    /// The chat's transcript started over: its page now, or owed whole until it's looked at.
    func txReset(_ hc: HostChat) {
        guard following[hc.id] != nil else { return }
        guard takesPushes(), owedTx[hc.id] == nil else { return owedTx[hc.id] = OwedTx(whole: true) }
        send(.txReset(chatId: hc.id))
        page(hc, last: nil)
    }

    // MARK: A phone's reads (as a Mac answers them)

    /// `blob.get`: an attachment of a message in the chat, by its ref only, a piece at a time.
    private func blobGet(id: String, chatId: String, ref: String, variant: LinkMessage.Variant, offset: Int) {
        guard current() != nil else { return }
        guard let hc = host.chat(chatId) else { return send(.result(.init(id: id, ok: false, code: .goneChat, message: "That chat isn't on the box any more."))) }
        // A draft's picture (D5) by its `draft:<sha256>`, while the chat's draft holds it.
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

    /// `tx.earlier`: the CLI's history from before what the box's log holds, read in (its CLI
    /// started for it) and put in at the start; the followed window grows to show it.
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
            guard added > 0, let follow = following[chatId] else { return }
            following[chatId]?.last = min(follow.last + added, 2000)
            page(hc, last: nil)
        }
    }

    /// The rest of a long field, from the live chat's log (a chat asleep has only what was sent).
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
