import Foundation
import KoreUI
import LinkProtocol
import Observation
import src

@MainActor
package protocol LinkFeedSource: AnyObject {
    func chats() -> [String: Chat]
    func windows(view: LinkFeed.View) -> [LinkWindow]
    func meta(_ chat: Chat, view: LinkFeed.View) -> ChatMeta
    func extras(_ chats: [Chat]) -> LinkExtras
}

@MainActor
package final class LinkSnapshotSource: LinkFeedSource {
    package init() {}
    package func chats() -> [String: Chat] { LinkSnapshot.ownChatsByID() }
    package func windows(view: LinkFeed.View) -> [LinkWindow] { LinkSnapshot.ownWorkspaces().map { LinkSnapshot.window($0, full: view != .standard) } }
    package func meta(_ chat: Chat, view: LinkFeed.View) -> ChatMeta { LinkSnapshot.meta(chat, view: view) }
    package func extras(_ chats: [Chat]) -> LinkExtras { LinkExtras(mac: LinkSnapshot.mac(), clis: LinkSnapshot.clis(chats)) }
}

package final class LinkSink: @unchecked Sendable {
    package let queue: DispatchQueue
    private var projector: LinkProjector
    private let write: @Sendable (Data) -> Void
    package var applied: (@Sendable (_ onMain: Bool, _ messages: Int) -> Void)?

    package init(queue: DispatchQueue, projector: LinkProjector = LinkProjector(), write: @escaping @Sendable (Data) -> Void) {
        self.queue = queue
        self.projector = projector
        self.write = write
    }

    package func apply(_ batch: LinkBatch) {
        queue.async { [self] in
            let messages = projector.apply(batch)
            for message in messages { if let data = try? message.encoded() { write(data) } }
            applied?(Thread.isMainThread, messages.count)
        }
    }

    package func send(_ message: LinkMessage) {
        queue.async { [self] in if let data = try? message.encoded() { write(data) } }
    }

    package func send(_ messages: [LinkMessage]) {
        guard !messages.isEmpty else { return }
        queue.async { [self] in for message in messages { if let data = try? message.encoded() { write(data) } } }
    }

    package func sendRaw(_ data: Data) { queue.async { [self] in write(data) } }

    package func adopt(_ kept: LinkProjector) { queue.async { [self] in projector = kept } }

    package func close(_ chatId: String) { queue.async { [self] in projector.close(chatId) } }

    package func projected(_ done: @escaping @Sendable (LinkProjector) -> Void) { queue.async { [self] in done(projector) } }
}

@MainActor
package final class LinkFeed {
    package static let shared = LinkFeed(source: LinkSnapshotSource())

    package static var rate: TimeInterval = 0.25
    static let window = 60
    static let windowMax = 2000
    static let followMax = 8
    static var keepAfterPhones: TimeInterval = 120

    package enum View: CaseIterable, Sendable { case standard, ask, full }

    @MainActor
    package final class Client {
        package let sink: LinkSink
        package let full: Bool
        package let phone: Bool
        let sweeps: Bool
        package fileprivate(set) var onScreen = true
        package fileprivate(set) var watching: String?
        fileprivate(set) var needsAll = true
        package var holding = false
        package fileprivate(set) var subs: [String: Sub] = [:]
        fileprivate var followOrder: [String] = []
        package fileprivate(set) var batches = 0

        package struct Sub {
            var last: Int
            var fresh = true
            var known = Set<String>()
            var owed = false
            var owedFrom: Int?
        }

        package var view: View { full ? .full : phone ? .ask : .standard }

        package init(sink: LinkSink, full: Bool, phone: Bool, sweeps: Bool = false) {
            self.sweeps = sweeps
            self.sink = sink
            self.full = full
            self.phone = phone
        }

        package var follows: Set<String> { Set(subs.keys) }
    }

    private let source: any LinkFeedSource
    package private(set) var clients: [Client] = []
    private(set) var attention = LinkAttention()
    private var cache: [String: (epoch: String, entries: [String: LinkEntry])] = [:]
    private var dirtyChats = Set<String>()
    private var observed: [View: Set<String>] = [.standard: [], .ask: [], .full: []]
    private var layoutDirty = true
    private var layoutObserved: [View: Bool] = [:]
    private var extrasDirty = true
    private var extrasObserved = false
    private var attentionObserved = Set<String>()
    private var scheduled: Timer?
    private var keepTimer: Timer?
    private var sweepTimer: Timer?
    private var sweepCount = 0
    private var sweepNow = false
    package var swept: (() -> Void)?
    package private(set) var live = false
    package private(set) var tickTimes: [Duration] = []
    package private(set) var ticks = 0
    var layoutChanged: (() -> Void)?

    private let taps: Bool

    let drafts = LinkDrafts()
    let recency = LinkRecency()

    package init(source: any LinkFeedSource, taps: Bool = true) {
        self.source = source
        self.taps = taps
        drafts.changed = { [weak self] id in
            self?.dirtyChats.insert(id)
            self?.schedule(now: false)
        }
    }

    func draftTyped(_ chat: Chat) { drafts.typed(chat) }
    func keepDrafts() { drafts.keep() }

    package func attach(_ client: Client) {
        guard !clients.contains(where: { $0 === client }) else { return }
        clients.append(client)
        if client.phone { phonesShown() }
        keepTimer?.invalidate()
        keepTimer = nil
        turnOn()
        if client.sweeps, sweepTimer == nil {
            let timer = Timer(timeInterval: Self.rate, repeats: true) { _ in MainActor.assumeIsolated { [weak self] in self?.sweepTick() } }
            RunLoop.main.add(timer, forMode: .default)
            sweepTimer = timer
        }
        schedule(now: true)
    }

    func sweepTick() {
        sweepCount += 1
        sweepNow = sweepCount % Int(1 / Self.rate) == 0
        if sweepNow { swept?() }
        tick()
    }

    package func detach(_ client: Client) {
        clients.removeAll { $0 === client }
        if client.phone { phonesShown() }
        if !clients.contains(where: \.sweeps) {
            sweepTimer?.invalidate()
            sweepTimer = nil
            sweepCount = 0
        }
        guard clients.isEmpty else { return }
        scheduled?.invalidate()
        scheduled = nil
        immediate = false
        if client.phone, Self.keepAfterPhones > 0 {
            keepTimer?.invalidate()
            let timer = Timer(timeInterval: Self.keepAfterPhones, repeats: false) { _ in
                MainActor.assumeIsolated { [weak self] in
                    guard let self, self.clients.isEmpty else { return }
                    self.turnOff()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            keepTimer = timer
        } else {
            turnOff()
        }
    }

    private func turnOn() {
        guard !live else { return }
        live = true
        attention = LinkAttention()
        guard taps else { return }
        LinkTaps.event = { [weak self] chat, event in self?.noted(chat, event) }
        LinkTaps.boxAttention = { [weak self] chat, ended in self?.boxNoted(chat, ended) }
        LinkTaps.dirty = { [weak self] in self?.transcriptMarked() }
        LinkTaps.layout = { [weak self] in self?.markLayout() }
        LinkTaps.draft = { [weak self] chat in self?.draftTyped(chat) }
        LinkTaps.on = true
    }

    private func turnOff() {
        guard live else { return }
        live = false
        keepTimer?.invalidate()
        keepTimer = nil
        if taps {
            LinkTaps.on = false
            LinkTaps.event = nil
            LinkTaps.boxAttention = nil
            LinkTaps.dirty = nil
            LinkTaps.layout = nil
            LinkTaps.draft = nil
        }
        drafts.reset()
        recency.reset()
        cache = [:]
        observed = [.standard: [], .ask: [], .full: []]
        layoutObserved = [:]
        extrasObserved = false
        attentionObserved = []
        dirtyChats = []
        layoutDirty = true
        extrasDirty = true
    }

    package func presence(_ client: Client, onScreen: Bool, chat: String? = nil) {
        let back = onScreen && !client.onScreen
        let flipped = onScreen != client.onScreen
        client.onScreen = onScreen
        client.watching = onScreen ? chat : nil
        if flipped, client.phone { phonesShown() }
        guard onScreen else { return }
        if back {
            client.needsAll = true
            for id in client.subs.keys {
                if id == chat { client.subs[id]?.fresh = true } else { client.subs[id]?.owed = true }
            }
            return schedule(now: true)
        }
        guard let chat, client.subs[chat]?.owed == true else { return }
        client.subs[chat]?.owed = false
        schedule(now: true)
    }

    package func release(_ client: Client) {
        client.holding = false
        client.needsAll = true
        schedule(now: true)
    }

    var phonesOnScreen: Int { clients.count(where: { $0.phone && $0.onScreen }) }

    private func phonesShown() {
        guard self === Self.shared else { return }
        StayAwakePhones.connected(phonesOnScreen)
    }

    package func poke() { tick() }

    func attentionState(after: Int?) -> LinkMessage { attention.ledger.state(after: after) }

    func attentionResume(_ aid: Int?) -> Int? {
        guard let aid, aid <= attention.ledger.aid else { return nil }
        return aid
    }

    package enum Follow { case ok, gone }

    package func follow(_ client: Client, _ chatId: String, last: Int?) {
        let count = min(max(last ?? Self.window, 1), Self.windowMax)
        client.subs[chatId] = Client.Sub(last: count)
        client.followOrder.removeAll { $0 == chatId }
        client.followOrder.append(chatId)
        while client.followOrder.count > Self.followMax {
            let oldest = client.followOrder.removeFirst()
            client.subs[oldest] = nil
            client.sink.close(oldest)
        }
        client.sink.close(chatId)
        schedule(now: true)
    }

    package func more(_ client: Client, _ chatId: String, count: Int) {
        guard var sub = client.subs[chatId] else { return }
        sub.last = min(sub.last + max(count, 0), Self.windowMax)
        sub.fresh = true
        client.subs[chatId] = sub
        client.sink.close(chatId)
        schedule(now: true)
    }

    package func unfollow(_ client: Client, _ chatId: String) {
        client.subs[chatId] = nil
        client.followOrder.removeAll { $0 == chatId }
        client.sink.close(chatId)
    }

    func noted(_ chat: Chat, _ event: ChatEvent) {
        dirtyChats.insert(chat.id.uuidString)
        _ = recency.noted(chat, event)
        if let turn = attention.noted(chat, event) {
            for client in clients where !client.holding { client.sink.send(turn) }
        }
        schedule(now: false, attentionOnly: true)
    }

    func boxNoted(_ chat: Chat, _ ended: AttnTurn?) {
        attention.mark(chat.id.uuidString)
        if let ended, let turn = attention.relayed(chat, ended) {
            for client in clients where !client.holding { client.sink.send(turn) }
        }
        schedule(now: false, attentionOnly: true)
    }

    func transcriptMarked() { schedule(now: false) }

    func markLayout() {
        layoutDirty = true
        layoutObserved = [:]
        layoutChanged?()
        schedule(now: false)
    }

    private nonisolated func observedChange(_ id: String, view: View) {
        Self.onMain { [weak self] in
            guard let self else { return }
            self.observed[view]?.remove(id)
            self.dirtyChats.insert(id)
            self.schedule(now: false)
        }
    }

    private nonisolated func observedLayout(view: View) {
        Self.onMain { [weak self] in
            self?.layoutObserved[view] = false
            self?.markLayout()
        }
    }

    private nonisolated func observedExtras() {
        Self.onMain { [weak self] in
            self?.extrasObserved = false
            self?.extrasDirty = true
            self?.schedule(now: false)
        }
    }

    private nonisolated func observedAttention(_ id: String) {
        Self.onMain { [weak self] in
            self?.attentionObserved.remove(id)
            self?.attention.mark(id)
            self?.schedule(now: false, attentionOnly: true)
        }
    }

    nonisolated static func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }

    private func schedule(now: Bool, attentionOnly: Bool = false) {
        guard !clients.isEmpty else { return }
        guard attentionOnly || clients.contains(where: { $0.onScreen && !$0.holding }) else { return }
        if now {
            guard !immediate else { return }
            immediate = true
            onScheduled?()
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in
                guard let self, self.immediate else { return }
                self.tick()
            } }
            return
        }
        guard scheduled == nil, !immediate else { return }
        let timer = Timer(timeInterval: Self.rate, repeats: false) { _ in MainActor.assumeIsolated { [weak self] in self?.tick() } }
        RunLoop.main.add(timer, forMode: .default)
        scheduled = timer
        onScheduled?()
    }

    private var immediate = false

    package var due: Bool { scheduled != nil || immediate }
    var onScheduled: (() -> Void)?

    package func tick() {
        scheduled?.invalidate()
        scheduled = nil
        immediate = false
        let serving = clients.filter { !$0.holding }
        guard !serving.isEmpty else { return }
        let start = ContinuousClock.now
        defer {
            tickTimes.append(ContinuousClock.now - start)
            if tickTimes.count > 2000 { tickTimes.removeFirst(tickTimes.count - 2000) }
        }
        ticks += 1
        let sweeping = sweepNow
        sweepNow = false
        let chats = source.chats()
        if serving.contains(where: \.sweeps) { for id in attention.withItems { attention.mark(id) } }
        for id in attention.withItems where chats[id] == nil { attention.mark(id) }
        let opened = attention.look(chats, everything: false)
        if !opened.isEmpty { for client in serving { client.sink.send(opened) } }
        for id in attention.withItems where !attentionObserved.contains(id) {
            guard let chat = chats[id] else { continue }
            attentionObserved.insert(id)
            withObservationTracking { _ = LinkAttention.items(chat) } onChange: { [weak self] in self?.observedAttention(id) }
        }
        let watching = serving.filter(\.onScreen)
        guard !watching.isEmpty else { return }

        for id in chats.keys where !View.allCases.contains(where: { observed[$0]?.contains(id) == true }) { dirtyChats.insert(id) }
        let chatIds = Set(chats.keys)
        var windows: [View: [LinkWindow]] = [:]
        var metas: [View: [ChatMeta]] = [:]
        var extras: LinkExtras?
        func wantsAll(_ client: Client) -> Bool { client.needsAll || (sweeping && client.sweeps) }
        for view in View.allCases {
            let group = watching.filter { $0.view == view }
            guard !group.isEmpty else { continue }
            let all = group.contains(where: wantsAll)
            if layoutDirty || all { windows[view] = observedWindows(view: view) }
            let ids = all ? chatIds : dirtyChats.intersection(chatIds)
            metas[view] = ids.sorted().compactMap { id in chats[id].map { observedMeta($0, id: id, view: view) } }
            if view != .standard, extrasDirty || all { extras = extras ?? observedExtras(Array(chats.values)) }
        }
        let followed = serving.reduce(into: Set<String>()) { $0.formUnion($1.follows) }
        var changedFrom: [String: Int] = [:]
        for id in followed {
            guard let chat = chats[id] else { continue }
            if let from = chat.transcript.linkDirtyFrom { changedFrom[id] = from }
            chat.transcript.linkDirtyFrom = nil
        }
        for client in serving {
            for (id, sub) in client.subs where !client.onScreen || sub.owed {
                if let from = changedFrom[id] { client.subs[id]?.owedFrom = min(sub.owedFrom ?? from, from) }
            }
        }
        for client in watching {
            var tx: [TxSlice] = []
            for (id, sub) in client.subs where !sub.owed {
                guard let chat = chats[id], sub.fresh || changedFrom[id] != nil || sub.owedFrom != nil || dirtyChats.contains(id) else { continue }
                let from = [changedFrom[id], sub.owedFrom].compactMap { $0 }.min()
                let slice = self.slice(chat, sub, from: from)
                client.subs[id]?.fresh = false
                client.subs[id]?.owedFrom = nil
                client.subs[id]?.known = Set(slice.order)
                tx.append(slice)
            }
            var chatsFor = metas[client.view] ?? []
            if !wantsAll(client) { chatsFor = chatsFor.filter { dirtyChats.contains($0.id) } }
            let sent: LinkExtras? =
                switch client.view {
                case .standard: nil
                case .ask: extras.map(Self.asked)
                case .full: extras
                }
            let batch = LinkBatch(windows: windows[client.view], chats: chatsFor, chatIds: chatIds, tx: tx, extras: sent)
            client.needsAll = false
            client.batches += 1
            client.sink.apply(batch)
        }
        layoutDirty = false
        extrasDirty = extrasDirty && extras == nil
        dirtyChats = []
        cache = cache.filter { followed.contains($0.key) }
    }

    private func observedMeta(_ chat: Chat, id: String, view: View) -> ChatMeta {
        var made: ChatMeta
        if observed[view]?.contains(id) == true {
            made = source.meta(chat, view: view)
        } else {
            observed[view]?.insert(id)
            let source = source
            made = withObservationTracking { source.meta(chat, view: view) } onChange: { [weak self] in self?.observedChange(id, view: view) }
        }
        if view != .standard {
            let recent = recency.of(chat, id: id)
            (made.lastAt, made.last) = (recent.at, recent.line)
        }
        if made.controls != nil {
            let kept = drafts.kept(chat, id: id)
            made.controls?.draftRev = kept.rev
            made.controls?.draft = kept.text.utf8.count <= LinkPolicy.maxText ? kept.text : nil
            made.controls?.draftFiles = kept.files.isEmpty ? nil : kept.files
        }
        return made
    }

    private func observedWindows(view: View) -> [LinkWindow] {
        guard layoutObserved[view] != true else { return source.windows(view: view) }
        layoutObserved[view] = true
        let source = source
        return withObservationTracking { source.windows(view: view) } onChange: { [weak self] in self?.observedLayout(view: view) }
    }

    static func asked(_ extras: LinkExtras) -> LinkExtras {
        LinkExtras(mac: extras.mac, clis: extras.clis?.map { var cli = $0; cli.account = nil; return cli })
    }

    private func observedExtras(_ chats: [Chat]) -> LinkExtras {
        guard !extrasObserved else { return source.extras(chats) }
        extrasObserved = true
        let source = source
        return withObservationTracking { source.extras(chats) } onChange: { [weak self] in self?.observedExtras() }
    }

    private func slice(_ chat: Chat, _ sub: Client.Sub, from changed: Int?) -> TxSlice {
        let id = chat.id.uuidString
        let store = chat.transcript
        let epoch = "\(ObjectIdentifier(store).hashValue)"
        var made = cache[id].flatMap { $0.epoch == epoch ? $0.entries : nil } ?? [:]
        let entries = store.entries
        let lo = max(0, entries.count - sub.last)
        let window = entries[lo...]
        let order = window.map { $0.id.uuidString }
        let from = max(lo, changed ?? entries.count)
        var out: [LinkEntry] = []
        for (index, entry) in zip(window.indices, window) {
            let key = entry.id.uuidString
            let stale = index >= from || made[key] == nil
            if stale { made[key] = LinkSnapshot.entry(entry, folder: chat.folder, reading: ChatLinkReading(chat: chat)) }
            if sub.fresh || stale || !sub.known.contains(key), let wire = made[key] { out.append(wire) }
        }
        cache[id] = (epoch, made)
        let turnIds = Set(window.compactMap(\.turn))
        let turns = turnIds.sorted().compactMap { store.linkTurn($0).map(LinkSnapshot.turn) }
        return TxSlice(chatId: id, epoch: epoch, order: order, entries: out, full: sub.fresh, turns: turns, hasEarlier: lo > 0)
    }
}
