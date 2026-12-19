import Foundation
import HostClient
import LinkProtocol
import src

struct FlipChat: Codable, Sendable, Equatable {
    var from: String
    var provider: String
    var title: String
    var interrupted = false
    var gen = 0
    var boxChat: String?
    var staged = false
    var ready: ChatMoves.Staged?
    var to: String?
    var settings: ChatSettings?
    var resumed: Bool?
    var sent: ArsenalRecord.Message?
    var asked: Bool?
    var group: FlipGroup?

    init(from: String, provider: String, title: String, interrupted: Bool = false) {
        self.from = from
        self.provider = provider
        self.title = title
        self.interrupted = interrupted
    }

    var moved: Bool { to != nil }
}

struct FlipGroup: Codable, Sendable, Equatable {
    var id: UUID
    var name: String
    var color: String
    var folded: Bool
}

struct WindowFlip: Codable, Sendable, Equatable {
    enum Way: String, Codable, Sendable { case toMac, toBox }
    enum Stage: String, Codable, Sendable { case starting, prepared, committed }

    var id: String
    var way: Way
    var alias: String
    var box: String
    var mac: String
    var chats: [FlipChat]
    var front: String?
    var shells = 0
    var stage = Stage.starting
    var gen = 0
    var landed: Bool?

    init(way: Way, alias: String, box: String, mac: String, chats: [FlipChat], front: String? = nil, id: String = UUID().uuidString.lowercased()) {
        self.id = id
        self.way = way
        self.alias = alias
        self.box = box
        self.mac = mac
        self.chats = chats
        self.front = front
    }

    func moveId(_ at: Int) -> String { "\(id)-\(at)" }
}

@MainActor
final class WindowFlips {
    static let shared = WindowFlips()
    private(set) var all: [WindowFlip] = []
    private(set) var unreadable = false
    private var url: URL
    var write: (Data, URL) throws -> Void = { data, url in
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    init(root: URL = HostCache.root()) {
        url = root.appendingPathComponent("flips.json")
        load()
    }

    func use(_ root: URL) {
        url = root.appendingPathComponent("flips.json")
        load()
    }

    func flip(mac: String) -> WindowFlip? { all.first { $0.mac == mac } }

    func keep(_ flip: WindowFlip) throws {
        var next = all.filter { $0.id != flip.id && $0.mac != flip.mac }
        next.append(flip)
        try save(next)
    }

    func done(_ id: String) throws { try save(all.filter { $0.id != id }) }

    private func load() {
        unreadable = false
        guard let data = try? Data(contentsOf: url) else { return all = [] }
        if let kept = try? JSONDecoder().decode([WindowFlip].self, from: data) {
            all = kept
        } else {
            all = []
            unreadable = true
        }
    }

    private func save(_ next: [WindowFlip]) throws {
        if unreadable { throw CocoaError(.fileReadCorruptFile) }
        if next.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        } else {
            try write(try JSONEncoder().encode(next), url)
        }
        all = next
    }
}

@MainActor
final class MacSides {
    static let shared = MacSides()
    private(set) var all: [String: WindowSide] = [:]
    private var url: URL

    init(root: URL = HostCache.root()) {
        url = root.appendingPathComponent("sides-seen.json")
        all = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: WindowSide].self, from: $0) } ?? [:]
    }

    func use(_ root: URL) {
        url = root.appendingPathComponent("sides-seen.json")
        all = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: WindowSide].self, from: $0) } ?? [:]
    }

    static func key(_ alias: String, _ box: String) -> String { alias + "\u{1}" + box }

    func side(_ alias: String, _ box: String) -> WindowSide? { all[Self.key(alias, box)] }

    static func keepsSynced(_ side: WindowSide?) -> Bool { side.map { !$0.onBox || $0.gen > 0 || $0.pending != nil } ?? false }

    func heard(_ alias: String, _ box: String, _ side: WindowSide) {
        guard all[Self.key(alias, box)] != side else { return }
        all[Self.key(alias, box)] = side
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: url, options: .atomic)
        SyncPairList.shared.sideChanged()
    }

    func held(_ folder: URL) -> String? {
        let path = folder.standardizedFileURL.path
        let real = LocalCopy.localFolder(path) ?? path
        guard LocalCopies.record(mac: path) == nil, let pair = SyncPairs.all().first(where: { SyncPairs.within(real, $0.mac) || SyncPairs.within(path, $0.mac) })
        else { return nil }
        if SideFlips.shared.flipping.contains(LocalCopy.localFolder(pair.mac) ?? pair.mac) { return Self.switching }
        guard let side = side(pair.alias, pair.box), side.gen > 0 || side.pending != nil else { return nil }
        if side.pending != nil { return Self.switching }
        if side.onBox { return "On \(NodeNames.name(pair.alias)) · switch the window to This Mac to run it here" }
        if let sync = SyncPairList.shared.live[pair.mac], sync.catchingUp, !sync.held, sync.unsettled > 0 {
            return "Catching up with \(NodeNames.name(pair.alias)) · wait for it, or Pause it"
        }
        return nil
    }

    static let switching = "Switching · wait for it to finish"
    static var resuming: Set<ObjectIdentifier> = []
}
