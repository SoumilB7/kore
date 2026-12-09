import Foundation

public final class ClaudeTranscript: @unchecked Sendable {
    public let file: URL
    private let lock = NSLock()
    private var links = Links()
    private var indexed: UInt64 = 0
    private var said: (before: String, length: UInt64, prompts: [(text: String, startsTurn: Bool, summary: Bool)])?

    static let chunk = 1 << 20
    public static let tailFrom: UInt64 = 4 << 20

    public init(sessionId: String, in folder: URL) {
        file = ClaudeHistory.projectDirectory(for: folder).appendingPathComponent("\(sessionId).jsonl")
    }

    public init(file: URL) {
        self.file = file
    }

    public var length: UInt64 { lock.withLock { indexed } }

    public var malformed: Int { lock.withLock { broken } }
    private var broken = 0

    public func page(before: String? = nil, userTurns: Int? = nil) -> ClaudeHistory.Page {
        lock.withLock {
            refresh()
            return ClaudeHistory.page(links, before: before, userTurns: userTurns, load: { lines($0, in: links) })
        }
    }

    public func prompts(before: String) -> [(text: String, startsTurn: Bool, summary: Bool)] {
        lock.withLock {
            refresh()
            if let said, said.before == before, said.length == indexed { return said.prompts }
            let ids = ClaudeHistory.walk(links, before: before, userTurns: .max).ids.filter { id in
                links.id(of: id).flatMap { links[$0] }.map { $0.isPrompt || $0.isQueuedCommand } == true
            }
            let read = lines(ids, in: links)
            let prompts: [(text: String, startsTurn: Bool, summary: Bool)] = ids.compactMap { id in
                let starts = links.id(of: id).flatMap { links[$0]?.isPrompt } == true
                guard let line = read[id], let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    return starts ? ("", true, false) : nil
                }
                let text = ChatTextIndex.claudeMessage(entry)
                return text != nil || starts ? (text ?? "", starts, entry["isCompactSummary"] as? Bool == true) : nil
            }
            said = (before, indexed, prompts)
            return prompts
        }
    }

    public struct Latest: Sendable {
        public let page: ClaudeHistory.Page
        public let end: UInt64
        public let from: UInt64
        let ids: [String]
        let offsets: [UInt64]
    }

    public func latest(from minimum: UInt64 = tailFrom) -> Latest? {
        guard var lines = TailLines(file: file, chunk: Self.chunk), lines.end >= minimum else { return nil }
        let decoder = JSONDecoder()
        let needle = Array(#""uuid""#.utf8)
        var read: [(link: ClaudeHistory.Link, offset: UInt64, length: Int)] = []
        while true {
            var boundary = false
            while let (offset, line) = lines.next() {
                let has = line.withUnsafeBytes { bytes in
                    bytes.baseAddress.map { memmem($0, bytes.count, needle, needle.count) != nil } ?? false
                }
                guard has, let link = try? decoder.decode(ClaudeHistory.Link.self, from: line) else { continue }
                read.append((link, offset, line.count))
                if link.isBoundary {
                    boundary = true
                    break
                }
            }
            var tail = Links()
            for entry in read.reversed() { tail.add(entry.link, span: (entry.offset, entry.length)) }
            let walk = ClaudeHistory.walk(tail, before: nil, userTurns: nil)
            guard walk.reachedRoot || !boundary else { continue }
            let page = ClaudeHistory.messages(walk.ids, earlier: walk.earlier, load: { self.lines($0, in: tail) })
            return Latest(
                page: page, end: lines.end, from: lines.start, ids: walk.ids, offsets: walk.ids.map { tail.span(of: $0)?.offset ?? 0 })
        }
    }

    public func confirm(_ latest: Latest) -> (earlier: String?, page: ClaudeHistory.Page?) {
        lock.withLock {
            refresh(upTo: latest.end)
            let walk = ClaudeHistory.walk(links, before: nil, userTurns: nil)
            if walk.ids == latest.ids, walk.ids.map({ links.span(of: $0)?.offset ?? 0 }) == latest.offsets {
                return (walk.earlier, nil)
            }
            return (walk.earlier, ClaudeHistory.messages(walk.ids, earlier: walk.earlier, load: { lines($0, in: links) }))
        }
    }

    private func refresh(upTo limit: UInt64? = nil) {
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard lseek(fd, off_t(indexed), SEEK_SET) >= 0 else { return }
        let decoder = JSONDecoder()
        let needle = Array(#""uuid""#.utf8)
        var capacity = Self.chunk
        var buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 1)
        defer { buffer.deallocate() }
        var filled = 0
        var offset = indexed
        while true {
            if filled == capacity {
                let grown = UnsafeMutableRawPointer.allocate(byteCount: capacity * 2, alignment: 1)
                grown.copyMemory(from: buffer, byteCount: filled)
                buffer.deallocate()
                buffer = grown
                capacity *= 2
            }
            var want = capacity - filled
            if let limit {
                let left = limit > offset + UInt64(filled) ? limit - offset - UInt64(filled) : 0
                want = Int(min(UInt64(want), left))
            }
            guard want > 0 else { break }
            let count = read(fd, buffer + filled, want)
            guard count > 0 else { break }
            filled += count
            var position = 0
            while position < filled, let newline = memchr(buffer + position, 0x0A, filled - position) {
                let end = buffer.distance(to: newline)
                let length = end - position
                if length > 0, memmem(buffer + position, length, needle, needle.count) != nil {
                    let line = Data(bytesNoCopy: buffer + position, count: length, deallocator: .none)
                    do {
                        links.add(try decoder.decode(ClaudeHistory.Link.self, from: line), span: (offset + UInt64(position), length))
                    } catch DecodingError.dataCorrupted {
                        broken += 1
                    } catch {}
                }
                position = end + 1
            }
            offset += UInt64(position)
            filled -= position
            if filled > 0 && position > 0 { memmove(buffer, buffer + position, filled) }
        }
        indexed = offset
    }

    private func lines(_ ids: [String], in links: Links) -> [String: Data] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [:] }
        defer { try? handle.close() }
        var lines: [String: Data] = [:]
        let spans = ids.compactMap { id in links.span(of: id).map { (id, $0) } }.sorted { $0.1.offset < $1.1.offset }
        for (id, span) in spans {
            guard (try? handle.seek(toOffset: span.offset)) != nil, let data = try? handle.read(upToCount: span.length) else { continue }
            lines[id] = data
        }
        return lines
    }
}

struct Links {
    enum Kind: UInt8 { case user, assistant, system, other }

    struct Node {
        fileprivate var parentId: Int32 = -1
        fileprivate var logicalId: Int32 = -1
        fileprivate var positionIndex: Int32 = -1
        fileprivate var length: Int32 = 0
        fileprivate var offset: UInt64 = 0
        fileprivate var messageHash: UInt64 = 0
        fileprivate var uses: Range<Int32> = 0..<0
        fileprivate var results: Range<Int32> = 0..<0
        var kind: Kind = .other
        var isBoundary = false
        var isPrompt = false
        var isQueuedCommand = false

        var parent: Int32? { parentId < 0 ? nil : parentId }
        var logical: Int32? { logicalId < 0 ? nil : logicalId }
        var position: Int32? { positionIndex < 0 ? nil : positionIndex }
        var message: UInt64? { messageHash == 0 ? nil : messageHash }
    }

    private var ids: [String: Int32] = [:]
    private var keys: [String] = []
    private var nodes: [Node?] = []
    private var tools: [UInt64] = []
    private(set) var order: [Int32] = []
    private(set) var leaf: Int32?

    subscript(id: Int32) -> Node? { nodes[Int(id)] }
    func id(of key: String) -> Int32? { ids[key] }
    func key(_ id: Int32) -> String { keys[Int(id)] }
    func span(of key: String) -> (offset: UInt64, length: Int)? {
        ids[key].flatMap { self[$0] }.map { ($0.offset, Int($0.length)) }
    }
    func toolUses(_ node: Node) -> ArraySlice<UInt64> { tools[Int(node.uses.lowerBound)..<Int(node.uses.upperBound)] }
    func toolResults(_ node: Node) -> ArraySlice<UInt64> { tools[Int(node.results.lowerBound)..<Int(node.results.upperBound)] }

    mutating func add(_ link: ClaudeHistory.Link, span: (UInt64, Int)) {
        let id = intern(link.uuid)
        // The CLI rewrites history (same uuids, other metadata) on resume or fork; keep the first copy.
        guard nodes[Int(id)] == nil else { return }
        var node = Node()
        node.parentId = link.parentUuid.map { intern($0) } ?? -1
        node.logicalId = link.logicalParentUuid.map { intern($0) } ?? -1
        node.offset = span.0
        node.length = Int32(clamping: span.1)
        node.messageHash = link.messageId.map(Self.hash) ?? 0
        node.uses = pool(link.toolUses)
        node.results = pool(link.toolResults)
        node.kind =
            switch link.type {
            case "user": .user
            case "assistant": .assistant
            case "system": .system
            default: .other
            }
        node.isBoundary = link.isBoundary
        node.isPrompt = link.isPrompt
        node.isQueuedCommand = link.isQueuedCommand
        defer { nodes[Int(id)] = node }
        if link.isBoundary || link.isQueuedCommand {
            node.positionIndex = Int32(order.count)
            order.append(id)
            return
        }
        guard (node.kind == .user || node.kind == .assistant) && link.isSidechain != true else { return }
        node.positionIndex = Int32(order.count)
        order.append(id)
        leaf = id
    }

    private mutating func intern(_ key: String) -> Int32 {
        if let id = ids[key] { return id }
        let id = Int32(keys.count)
        ids[key] = id
        keys.append(key)
        nodes.append(nil)
        return id
    }

    private mutating func pool(_ list: [String]) -> Range<Int32> {
        let start = Int32(tools.count)
        tools.append(contentsOf: list.map(Self.hash))
        return start..<Int32(tools.count)
    }

    static func hash(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return hash == 0 ? 1 : hash
    }
}
