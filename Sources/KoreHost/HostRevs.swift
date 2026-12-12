import Foundation

struct HostRevs {
    struct Changes: Equatable {
        var chats = Set<String>()
        var removed = Set<String>()
        var windows = false
        var extras = false

        var isEmpty: Bool { chats.isEmpty && removed.isEmpty && !windows && !extras }
    }

    private struct Entry {
        var rev: Int
        var changes: Changes
    }

    static let kept = 1024

    private(set) var rev = 0
    private(set) var floor = 0
    private var ring: [Entry] = []
    private var head = 0
    private let capacity: Int

    init(capacity: Int = HostRevs.kept) { self.capacity = capacity }

    @discardableResult
    mutating func note(chats: [String] = [], removed: [String] = [], windows: Bool = false, extras: Bool = false) -> Int {
        rev += 1
        let entry = Entry(rev: rev, changes: Changes(chats: Set(chats), removed: Set(removed), windows: windows, extras: extras))
        if ring.count < capacity {
            ring.append(entry)
        } else {
            floor = ring[head].rev
            ring[head] = entry
            head = (head + 1) % capacity
        }
        return rev
    }

    func since(_ from: Int) -> Changes? {
        guard from >= floor, from <= rev else { return nil }
        var out = Changes()
        for entry in ring where entry.rev > from {
            out.chats.formUnion(entry.changes.chats)
            out.removed.formUnion(entry.changes.removed)
            out.windows = out.windows || entry.changes.windows
            out.extras = out.extras || entry.changes.extras
        }
        out.removed.subtract(out.chats)
        return out
    }
}
