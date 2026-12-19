import Foundation

public final class ChatTextIndex: @unchecked Sendable {
    public static let shared = ChatTextIndex()

    public enum Format: Sendable { case claude, codex }

    public struct Source: Sendable, Equatable {
        public let id: String
        public let file: URL
        public let format: Format

        public init(id: String, file: URL, format: Format) {
            self.id = id
            self.file = file
            self.format = format
        }
    }

    public struct Hit: Sendable, Equatable {
        public let id: String
        public let snippet: String
        public let match: Range<Int>
        public let count: Int
    }

    private final class Text: @unchecked Sendable {
        let lock = NSLock()
        let reader = NSLock()
        var raw: [UInt8] = []
        var folded: [UInt8] = []
        var starts: [Int32] = []
        var read: UInt64 = 0
        var size: UInt64 = 0
        var modified = Date.distantPast
        var inode: UInt64 = 0
        var mark: [UInt8] = []
        var source: Source?
        var counted = 0
        var used = 0

        var charge: Int { raw.count + folded.count + starts.count * MemoryLayout<Int32>.size }
    }

    private let lock = NSLock()
    private var texts: [String: Text] = [:]
    private var evicted: [String: Source] = [:]
    private var charged = 0
    private var clock = 0
    private let limit: Int

    public init(limit: Int = 512 << 20) {
        self.limit = limit
    }

    public func index(_ sources: [Source], done: @escaping @Sendable (String) -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            var next = sources.makeIterator()
            func add() -> Bool {
                guard let source = next.next() else { return false }
                group.addTask { [self] in
                    guard !Task.isCancelled else { return }
                    if update(source) { done(source.id) }
                    evict()
                }
                return true
            }
            for _ in 0..<Self.workers where add() {}
            while await group.next() != nil { _ = add() }
        }
    }

    private static let workers = 3

    public func search(_ query: String, in ids: [String]) -> [Hit] {
        let needle = Self.fold(Array(query.utf8))
        guard !needle.isEmpty else { return [] }
        let found: [(String, Text?, Source?)] = lock.withLock {
            clock += 1
            return ids.compactMap { id in
                if let text = texts[id] {
                    text.used = clock
                    return (id, text, nil)
                }
                return evicted[id].map { (id, nil, $0) }
            }
        }
        return found.compactMap { id, held, source in
            guard !Task.isCancelled else { return nil }
            let text = held ?? Text()
            if held == nil, let source { Self.read(source, into: text) }
            return text.lock.withLock { Self.hit(id, needle, in: text) }
        }
    }

    var heldBytes: Int { lock.withLock { charged } }

    private static func hit(_ id: String, _ needle: [UInt8], in text: Text) -> Hit? {
        var count = 0
        var last = -1
        text.folded.withUnsafeBytes { hay in
            guard let base = hay.baseAddress else { return }
            var from = 0
            while from + needle.count <= hay.count,
                let at = memmem(base + from, hay.count - from, needle, needle.count)
            {
                last = base.distance(to: UnsafeRawPointer(at))
                count += 1
                from = last + needle.count
            }
        }
        guard last >= 0 else { return nil }
        let message = upperBound(text.starts, Int32(last)) - 1
        let start = Int(text.starts[message])
        let end = message + 1 < text.starts.count ? Int(text.starts[message + 1]) - 1 : text.raw.count
        let (snippet, match) = snippet(text.raw, message: start..<end, match: last..<(last + needle.count))
        return Hit(id: id, snippet: snippet, match: match, count: count)
    }

    private static func upperBound(_ list: [Int32], _ value: Int32) -> Int {
        var (low, high) = (0, list.count)
        while low < high {
            let mid = (low + high) / 2
            if list[mid] <= value { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private static let snippetLead = 48
    private static let snippetTail = 120

    static func snippet(_ raw: [UInt8], message: Range<Int>, match: Range<Int>) -> (String, Range<Int>) {
        func boundary(_ at: Int) -> Int {
            var at = at
            while at < message.upperBound, raw[at] & 0xC0 == 0x80 { at += 1 }
            return at
        }
        var from = boundary(max(message.lowerBound, match.lowerBound - snippetLead))
        if from > message.lowerBound, from < match.lowerBound {
            if let space = raw[from..<match.lowerBound].firstIndex(where: isSpace) { from = space + 1 }
        }
        let to = boundary(min(message.upperBound, match.upperBound + snippetTail))
        func clean(_ bytes: ArraySlice<UInt8>) -> String {
            String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        func spaced(_ bytes: ArraySlice<UInt8>, _ side: KeyPath<ArraySlice<UInt8>, UInt8?>) -> Bool {
            bytes[keyPath: side].map(isSpace) ?? false
        }
        var before = clean(raw[from..<match.lowerBound])
        if !before.isEmpty, spaced(raw[from..<match.lowerBound], \.last) { before += " " }
        if from > message.lowerBound { before = "…" + before }
        let found = String(decoding: raw[match], as: UTF8.self)
        var after = clean(raw[match.upperBound..<to])
        if !after.isEmpty, spaced(raw[match.upperBound..<to], \.first) { after = " " + after }
        if to < message.upperBound { after += "…" }
        let start = before.utf16.count
        return (before + found + after, start..<(start + found.utf16.count))
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x09 || byte == 0x0D }

    private static func fold(_ bytes: [UInt8]) -> [UInt8] {
        var folded = bytes
        bytes.withUnsafeBufferPointer { source in
            folded.withUnsafeMutableBufferPointer { fold(source, into: $0.baseAddress!) }
        }
        return folded
    }

    private static func fold(_ source: UnsafeBufferPointer<UInt8>, into folded: UnsafeMutablePointer<UInt8>) {
        let count = source.count
        var at = 0
        while at < count {
            let byte = source[at]
            if byte < 0x80 {
                folded[at] = byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte
                at += 1
                continue
            }
            let length = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            guard length > 1, at + length <= count else {
                folded[at] = byte
                at += 1
                continue
            }
            var value = UInt32(byte) & (0xFF >> (length + 1))
            for next in 1..<length { value = value << 6 | UInt32(source[at + next] & 0x3F) }
            if let scalar = Unicode.Scalar(value), scalar.properties.changesWhenLowercased,
                case let lower = Array(scalar.properties.lowercaseMapping.utf8), lower.count == length
            {
                for next in 0..<length { folded[at + next] = lower[next] }
            } else {
                for next in 0..<length { folded[at + next] = source[at + next] }
            }
            at += length
        }
    }

    private static func stamp(_ file: URL) -> (size: UInt64, modified: Date, inode: UInt64)? {
        var info = stat()
        guard stat(file.path, &info) == 0 else { return nil }
        let at = info.modified
        return (UInt64(info.st_size), Date(timeIntervalSince1970: TimeInterval(at.tv_sec) + TimeInterval(at.tv_nsec) / 1e9), UInt64(info.st_ino))
    }

    private static let markLength = 64

    private static func mark(_ fd: Int32, before end: UInt64) -> [UInt8] {
        let length = Int(min(UInt64(markLength), end))
        var bytes = [UInt8](repeating: 0, count: length)
        let got = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, length, off_t(end) - off_t(length)) }
        return got == length ? bytes : []
    }

    private static func same(_ file: URL, read: UInt64, mark held: [UInt8]) -> Bool {
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return mark(fd, before: read) == held
    }

    private func update(_ source: Source) -> Bool {
        guard let stamp = Self.stamp(source.file) else { return false }
        let text = lock.withLock {
            evicted[source.id] = nil
            if let held = texts[source.id] { return held }
            let made = Text()
            made.source = source
            texts[source.id] = made
            return made
        }
        return text.reader.withLock {
            let (current, read, mark, inode) = text.lock.withLock {
                (text.size == stamp.size && text.modified == stamp.modified && text.inode == stamp.inode, text.read, text.mark, text.inode)
            }
            if current { return false }
            let kept = read <= stamp.size && inode == stamp.inode && Self.same(source.file, read: read, mark: mark)
            let held = text.lock.withLock {
                if !kept { (text.raw, text.folded, text.starts, text.read, text.mark) = ([], [], [], 0, []) }
                return text.raw.count
            }
            Self.read(source, into: text)
            let changed = text.lock.withLock {
                if !Task.isCancelled { (text.size, text.modified, text.inode) = (stamp.size, stamp.modified, stamp.inode) }
                return text.raw.count != held
            }
            let now = text.lock.withLock { text.charge }
            lock.withLock {
                guard texts[source.id] === text else { return }
                charged += now - text.counted
                text.counted = now
            }
            return changed
        }
    }

    private static let chunk = 1 << 20
    private static let head = 1 << 12

    private static func read(_ source: Source, into text: Text) {
        let fd = open(source.file.path, O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard lseek(fd, off_t(text.read), SEEK_SET) >= 0 else { return }
        var capacity = chunk
        var buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 1)
        defer { buffer.deallocate() }
        var filled = 0
        var skipping = false
        var lineStart = text.read
        var offset = text.read
        while !Task.isCancelled {
            if filled == capacity {
                let grown = UnsafeMutableRawPointer.allocate(byteCount: capacity * 2, alignment: 1)
                grown.copyMemory(from: buffer, byteCount: filled)
                buffer.deallocate()
                buffer = grown
                capacity *= 2
            }
            let count = Posix.read(fd, buffer + filled, capacity - filled)
            guard count > 0 else { break }
            filled += count
            var position = 0
            while position < filled {
                let left = filled - position
                guard let newline = memchr(buffer + position, 0x0A, left) else {
                    if skipping {
                        position = filled
                    } else if left >= head, !wanted(UnsafeRawBufferPointer(start: buffer + position, count: head), source.format) {
                        skipping = true
                        position = filled
                    }
                    break
                }
                let end = buffer.distance(to: newline)
                if !skipping {
                    let line = UnsafeRawBufferPointer(start: buffer + position, count: end - position)
                    if wanted(UnsafeRawBufferPointer(rebasing: line.prefix(head)), source.format) { take(line, source.format, into: text) }
                }
                skipping = false
                lineStart = offset + UInt64(end + 1)
                position = end + 1
            }
            offset += UInt64(position)
            filled -= position
            if filled > 0, position > 0 { memmove(buffer, buffer + position, filled) }
        }
        let tail = mark(fd, before: lineStart)
        text.lock.withLock { (text.read, text.mark) = (lineStart, tail) }
    }

    private static func wanted(_ head: UnsafeRawBufferPointer, _ format: Format) -> Bool {
        switch format {
        case .claude:
            guard let at = find(head, claudeType) else { return false }
            let rest = UnsafeRawBufferPointer(rebasing: head[(at + claudeType.count)...])
            if rest.starts(with: claudeAttachment) { return find(head, queuedCommand) != nil }
            guard rest.starts(with: claudeUser) || rest.starts(with: claudeAssistant) || rest.starts(with: claudeMessageType) else { return false }
            return find(head, sidechain) == nil && find(head, toolResult) == nil && find(head, toolCall) == nil && find(head, thinking) == nil
        case .codex:
            return find(head, codexItem) != nil && find(head, codexMessage) != nil
                && (find(head, codexUser) != nil || find(head, codexAssistant) != nil)
        }
    }

    private static let claudeType = Array(#""type":""#.utf8)
    private static let claudeUser = Array(#"user""#.utf8)
    private static let claudeAssistant = Array(#"assistant""#.utf8)
    private static let claudeMessageType = Array(#"message""#.utf8)
    private static let claudeAttachment = Array(#"attachment""#.utf8)
    private static let queuedCommand = Array(#""queued_command""#.utf8)
    private static let queuedPrompt = Array(#""prompt":""#.utf8)
    private static let toolCall = Array(#""content":[{"type":"tool_use""#.utf8)
    private static let thinking = Array(#""content":[{"type":"thinking""#.utf8)
    private static let sidechain = Array(#""isSidechain":true"#.utf8)
    private static let toolResult = Array(#""tool_use_id""#.utf8)
    private static let textBlock = Array(#""text""#.utf8)
    private static let plainContent = Array(#""content":""#.utf8)
    private static let codexItem = Array(#""type":"response_item""#.utf8)
    private static let codexMessage = Array(#""type":"message""#.utf8)
    private static let codexUser = Array(#""role":"user""#.utf8)
    private static let codexAssistant = Array(#""role":"assistant""#.utf8)

    private static func find(_ hay: UnsafeRawBufferPointer, _ needle: [UInt8]) -> Int? {
        guard let base = hay.baseAddress, let at = memmem(base, hay.count, needle, needle.count) else { return nil }
        return base.distance(to: UnsafeRawPointer(at))
    }

    private static func take(_ line: UnsafeRawBufferPointer, _ format: Format, into text: Text) {
        guard let base = line.baseAddress,
            find(line, textBlock) != nil || find(line, plainContent) != nil || find(line, queuedPrompt) != nil
        else { return }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: line.count, deallocator: .none)
        guard let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let message = format == .claude ? claudeMessage(entry) : codexMessage(entry)
        guard let message, !message.isEmpty else { return }
        text.lock.lock()
        defer { text.lock.unlock() }
        if !text.raw.isEmpty {
            text.raw.append(0)
            text.folded.append(0)
        }
        text.starts.append(Int32(text.raw.count))
        let bytes = Array(message.utf8)
        text.raw += bytes
        text.folded += fold(bytes)
    }

    static func claudeMessage(_ entry: [String: Any]) -> String? {
        guard let type = entry["type"] as? String else { return nil }
        if type == "attachment" {
            guard let attachment = entry["attachment"] as? [String: Any], attachment["type"] as? String == "queued_command",
                let prompt = attachment["prompt"] as? String, !prompt.hasPrefix("<")
            else { return nil }
            return prompt
        }
        guard let body = entry["message"] as? [String: Any], type == "user" || type == "assistant" else { return nil }
        let words: String
        if let plain = body["content"] as? String {
            words = plain
        } else if let blocks = body["content"] as? [[String: Any]] {
            if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return nil }
            words = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.filter { !KoreReach.isNote($0) }.joined(separator: "\n")
        } else {
            return nil
        }
        guard type == "user" else { return words }
        if entry["isMeta"] as? Bool == true || ClaudeHistory.stopMarkers.contains(words) || words.hasPrefix("<") || KoreReportWords.isKore(words) { return nil }
        return words
    }

    static func codexMessage(_ entry: [String: Any]) -> String? {
        guard let item = entry["payload"] as? [String: Any], let blocks = item["content"] as? [[String: Any]] else { return nil }
        let texts = blocks.compactMap { $0["text"] as? String }
        guard item["role"] as? String == "user" else { return texts.joined(separator: "\n") }
        let prompt = texts.filter { !CodexRolloutFormat.isContext($0) && !KoreReportWords.isKore($0) }
        return prompt.isEmpty ? nil : prompt.joined(separator: "\n")
    }

    private func evict() {
        lock.withLock {
            guard charged > limit else { return }
            for (id, text) in texts.sorted(by: { $0.value.used < $1.value.used }) where charged > limit {
                charged -= text.counted
                texts[id] = nil
                evicted[id] = text.source
            }
        }
    }
}
