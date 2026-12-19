import Foundation
import KoreCore
import LinkProtocol
import src

@MainActor
package final class ChatMirrors {
    package static let shared = ChatMirrors()
    package var connection: (String) -> HostConnection? = { HostConnection.live($0) }
    package var store: MovedChats = .shared
    package var every: TimeInterval = 2
    package static let held = 64 * 1024
    private var mirrors: [String: ChatMirror] = [:]
    private var watched: Set<String> = []

    package init() {}

    package func event(session: String?, _ event: ChatEvent) {
        guard let session, let moved = store.session(session) else { return }
        mirror(moved).take(event)
    }

    package func mirror(_ moved: MovedChat) -> ChatMirror {
        if let mirror = mirrors[moved.session], mirror.moved.gen == moved.gen { return mirror }
        let mirror = ChatMirror(moved: moved, owner: self)
        mirrors[moved.session] = mirror
        return mirror
    }

    package func rolledBack(session: String?) {
        guard let session, store.session(session) != nil else { return }
        store.noteRolledBack(session)
    }

    func behind(_ alias: String) -> Bool { mirrors.values.contains { $0.moved.alias == alias && $0.acked < $0.count } }

    package func count(_ moved: MovedChat) -> Int? {
        let mirror = mirror(moved)
        mirror.write()
        if store.session(moved.session)?.rolledBack == true { return nil }
        return mirror.count
    }

    package func ended(session: String) {
        mirrors.removeValue(forKey: session)?.finish()
    }

    func watch(_ connection: HostConnection) {
        guard watched.insert(connection.alias).inserted else { return }
        let alias = connection.alias
        connection.onChatMeta("mirror") { [weak self] ids in
            guard let self else { return }
            for mirror in self.mirrors.values where mirror.moved.alias == alias && ids.contains(mirror.moved.boxChat) { mirror.push() }
        }
    }
}

@MainActor
package final class ChatMirror {
    package private(set) var moved: MovedChat
    private unowned let owner: ChatMirrors
    let file: URL
    private var offsets: [UInt64] = []
    private var end: UInt64 = 0
    private var pending: [ChatEvent] = []
    private var pendingBytes = 0
    private var armed = false
    private var sending = false
    package private(set) var acked: Int
    package private(set) var sentBytes = 0
    package private(set) var frames = 0

    init(moved: MovedChat, owner: ChatMirrors) {
        self.moved = moved
        self.owner = owner
        acked = moved.mirrored ?? 0
        let folder = HostCache(alias: moved.alias, root: owner.store.root).folder.appendingPathComponent("moves", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appendingPathComponent(HostCache.safe(moved.boxChat) + ".mirror.jsonl")
        index()
    }

    package var count: Int { offsets.count }

    private func index() {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            return
        }
        defer { try? handle.close() }
        var at: UInt64 = 0
        var lineStart: UInt64 = 0
        while let piece = try? handle.read(upToCount: 256 * 1024), !piece.isEmpty {
            for (i, byte) in piece.enumerated() where byte == 0x0A {
                offsets.append(lineStart)
                lineStart = at + UInt64(i) + 1
            }
            at += UInt64(piece.count)
        }
        end = lineStart
        if at != lineStart, let writer = try? FileHandle(forWritingTo: file) {
            try? writer.truncate(atOffset: lineStart)
            try? writer.close()
        }
    }

    func take(_ event: ChatEvent) {
        switch event {
        case .replayed, .historyReplaced, .earlierHistory: return
        default: break
        }
        if let last = pending.last, let merged = Self.merged(last, event) {
            pending[pending.count - 1] = merged
        } else {
            pending.append(event)
        }
        pendingBytes += Self.size(event)
        if pendingBytes >= ChatMirrors.held { return write() }
        guard !armed else { return }
        armed = true
        DispatchQueue.main.asyncAfter(deadline: .now() + owner.every) { [weak self] in
            MainActor.assumeIsolated {
                self?.armed = false
                self?.write()
            }
        }
    }

    static func merged(_ a: ChatEvent, _ b: ChatEvent) -> ChatEvent? {
        guard size(a) + size(b) <= ChatMirrors.held else { return nil }
        switch (a, b) {
        case (.text(let id, let kind, let t1, let agent), .text(let id2, let kind2, let t2, let agent2)) where id == id2 && kind == kind2 && agent == agent2:
            return .text(id, kind, t1 + t2, agent: agent)
        case (.toolOutput(let id, let t1, let agent), .toolOutput(let id2, let t2, let agent2)) where id == id2 && agent == agent2:
            return .toolOutput(id: id, t1 + t2, agent: agent)
        case (.commandOutput(let id, let t1), .commandOutput(let id2, let t2)) where id == id2:
            return .commandOutput(id: id, t1 + t2)
        default:
            return nil
        }
    }

    private static func size(_ event: ChatEvent) -> Int {
        switch event {
        case .text(_, _, let text, _), .toolOutput(_, let text, _), .commandOutput(_, let text): text.utf8.count
        default: 256
        }
    }

    package func write() {
        guard !pending.isEmpty else { return push() }
        var data = Data()
        for event in pending {
            let line = StreamWire.encode(event)
            guard !line.isEmpty else { continue }
            offsets.append(end + UInt64(data.count))
            data.append(line)
            data.append(0x0A)
        }
        pending = []
        pendingBytes = 0
        if let handle = try? FileHandle(forWritingTo: file) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        }
        end += UInt64(data.count)
        push()
    }

    package func push() {
        guard !sending, acked < count, let connection = owner.connection(moved.alias), connection.isOnline, connection.moves else { return }
        owner.watch(connection)
        guard connection.chats[moved.boxChat]?.owner?.followed == true else { return }
        let items = read(from: acked)
        guard !items.isEmpty else { return }
        sending = true
        let args = ControlArgs(chatId: moved.boxChat, gen: moved.gen, seq: acked, events: MirrorItems(items))
        Task {
            let result = await connection.move(.chatMirror, args)
            sending = false
            sentBytes += connection.lastMoveBytes
            frames += 1
            guard let now = result.mirrored else { return }
            let advanced = now != acked || result.ok
            acked = now
            owner.store.noteMirrored(moved.session, now)
            if advanced, acked < count { push() }
        }
    }

    private func read(from start: Int) -> [StreamItem] {
        guard start < offsets.count, let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offsets[start])
        let last = min(offsets.count, start + LinkMoves.mirrorMax)
        let stop = last < offsets.count ? offsets[last] : end
        let want = Int(min(stop - offsets[start], UInt64(LinkMoves.mirrorBytes)))
        guard let data = try? handle.read(upToCount: max(want, 1)) else { return [] }
        var items: [StreamItem] = []
        var at = data.startIndex
        var seq = start
        while seq < last, let newline = data[at...].firstIndex(of: 0x0A) {
            let event = try? JSONDecoder().decode(ChatEvent.self, from: data[at..<newline])
            items.append(StreamItem(s: seq, e: event))
            at = newline + 1
            seq += 1
        }
        if items.isEmpty { items.append(StreamItem(s: start, e: nil)) }
        return items
    }

    func finish() {
        try? FileManager.default.removeItem(at: file)
    }
}
