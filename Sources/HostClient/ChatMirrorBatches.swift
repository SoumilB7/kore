import Foundation
import KoreCore
import LinkProtocol
import src

@MainActor
package protocol MirrorLink: AnyObject {
    func chats(in folder: String) -> [ChatMeta]
    func isFollowed(_ chatId: String) -> Bool
    func fetch(_ chatId: String) async -> Bool
    func onChatMeta(_ key: String, _ action: (@MainActor ([String]) -> Void)?)
}

@MainActor
package final class ChatMirrorBatches {
    package static let every: Duration = .seconds(120)

    package let folder: String
    private let link: any MirrorLink
    private let synced: @MainActor (String) -> Bool
    private let key: String
    private var loops: [String: Task<Void, Never>] = [:]
    private var fetching: [String: Task<Bool, Never>] = [:]
    private var started = false
    package var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    package private(set) var batches: [String: Int] = [:]
    package private(set) var caughtUp: [String: Date] = [:]
    var onBatch: (@MainActor (String) -> Void)?

    package init(link: any MirrorLink, folder: String, synced: @escaping @MainActor (String) -> Bool) {
        self.link = link
        self.folder = folder
        self.synced = synced
        key = "mirror:" + folder
    }

    package func start() {
        guard !started else { return }
        started = true
        link.onChatMeta(key) { [weak self] ids in self?.heard(ids) }
        let chats = link.chats(in: folder)
        heard(chats.map(\.id))
        for meta in chats where mirrored(meta) && !meta.running { batch(meta.id) }
    }

    package func stop() {
        guard started else { return }
        started = false
        link.onChatMeta(key, nil)
        for loop in loops.values { loop.cancel() }
        loops = [:]
    }

    package func heard(_ ids: [String]) {
        guard started else { return }
        let chats = Dictionary(link.chats(in: folder).map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
        for id in ids {
            guard let meta = chats[id], mirrored(meta) else {
                loops.removeValue(forKey: id)?.cancel()
                continue
            }
            if meta.running {
                if loops[id] == nil { loops[id] = loop(id) }
            } else if let loop = loops.removeValue(forKey: id) {
                loop.cancel()
                batch(id)
            }
        }
        for id in loops.keys where chats[id] == nil { loops.removeValue(forKey: id)?.cancel() }
    }

    package func refresh() {
        let chats = link.chats(in: folder)
        heard(chats.map(\.id))
        for meta in chats where mirrored(meta) && caughtUp[meta.id] == nil && !meta.running { batch(meta.id) }
    }

    private func mirrored(_ meta: ChatMeta) -> Bool {
        guard synced(meta.id), meta.last != nil || meta.running else { return false }
        return meta.owner.map { $0.host == ChatOwner.box } ?? true
    }

    var looping: Set<String> { Set(loops.keys) }

    private func loop(_ id: String) -> Task<Void, Never> {
        let sleep = sleep
        return Task { [weak self] in
            while !Task.isCancelled {
                await sleep(Self.every)
                guard !Task.isCancelled, let self else { return }
                _ = await self.fetch(id)
            }
        }
    }

    private func batch(_ id: String) {
        Task { _ = await fetch(id) }
    }

    @discardableResult
    package func catchUp(_ id: String) async -> Bool { await fetch(id) }

    private func fetch(_ id: String) async -> Bool {
        if let running = fetching[id] { return await running.value }
        if link.isFollowed(id) {
            caughtUp[id] = Date()
            return true
        }
        let link = link
        let task = Task { await link.fetch(id) }
        fetching[id] = task
        let ok = await task.value
        fetching[id] = nil
        if ok {
            batches[id, default: 0] += 1
            caughtUp[id] = Date()
            onBatch?(id)
        }
        return ok
    }
}

extension HostConnection: MirrorLink {
    package func fetch(_ chatId: String) async -> Bool {
        guard isOnline, streams, !isFollowed(chatId) else { return isFollowed(chatId) }
        let cache = cache
        let copy = await Task.detached(priority: .utility) { cache.events(chat: chatId) }.value
        let batch = MirrorBatch(chatId: chatId, cache: cache, log: copy.log, seq: copy.items.last?.s)
        follow(batch)
        let done = await batch.settled(quiet: MirrorBatch.quiet, patience: MirrorBatch.patience)
        unfollow(batch)
        return done
    }
}

@MainActor
final class MirrorBatch: HostFollower {
    static let quiet: Duration = .milliseconds(500)
    static let patience: Duration = .seconds(10)

    let chatId: String?
    private let cache: HostCache
    private var log: String?
    private var seq: Int?
    private var heard = 0
    private var refusedNow = false
    private var gone = false

    init(chatId: String, cache: HostCache, log: String?, seq: Int?) {
        self.chatId = chatId
        self.cache = cache
        self.log = log
        self.seq = seq
    }

    var following: ChatFollow? { chatId.map { ChatFollow(chatId: $0, after: seq, log: log) } }

    func streamed(_ frame: ChatEvents) {
        guard let chatId else { return }
        heard += 1
        if frame.reset == true {
            log = frame.log
            seq = frame.seq ?? seq
            cache.restart(log: frame.log, items: frame.items, chat: chatId)
            return
        }
        guard frame.log == log else { return }
        let items = seq.map { last in frame.items.filter { $0.s > last } } ?? frame.items
        guard let last = items.last?.s else { return }
        seq = last
        cache.append(items, chat: chatId)
    }

    func refused(_ message: String) { refusedNow = true }
    func meta(_ meta: ChatMeta?) { if meta == nil { gone = true } }
    func linked(_ up: Bool) { if !up { refusedNow = true } }

    func settled(quiet: Duration, patience: Duration) async -> Bool {
        let step: Duration = .milliseconds(50)
        var waited: Duration = .zero, still: Duration = .zero, last = 0
        while waited < patience {
            if refusedNow || gone { return false }
            try? await Task.sleep(for: step)
            waited += step
            if heard != last {
                last = heard
                still = .zero
            } else if heard > 0 {
                still += step
                if still >= quiet { return true }
            }
        }
        return !refusedNow
    }
}
