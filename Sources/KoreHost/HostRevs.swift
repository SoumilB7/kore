import Foundation

/// 0.3.14 (S4, §7b "Deltas only, by cursor"): the box's revisions, one for every client, and what
/// changed at each of the last `kept`. A client back after a drop names the revision it last
/// applied; what changed since goes as one delta (`since`), the chats' metas as they are now. A
/// revision older than the ring (`floor`), or from another run of the box (its epoch), gets a
/// snapshot. Ids only: the metas are made when sent, as the client's grant sees them.
struct HostRevs {
    /// What changed after a revision, merged.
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

    /// Revisions kept: a phone off screen for a long while, or a busy box, past it gets a snapshot.
    static let kept = 1024

    /// The newest revision; strictly rising within the run.
    private(set) var rev = 0
    /// The newest revision a catch-up can't start from (one let go off the ring, or the start).
    private(set) var floor = 0
    private var ring: [Entry] = []
    private var head = 0
    private let capacity: Int

    init(capacity: Int = HostRevs.kept) { self.capacity = capacity }

    /// A change: its revision.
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

    /// What changed after `from`; nil when the ring no longer reaches back to it, or it's ahead of
    /// this run (another run's revision).
    func since(_ from: Int) -> Changes? {
        guard from >= floor, from <= rev else { return nil }
        var out = Changes()
        for entry in ring where entry.rev > from {
            out.chats.formUnion(entry.changes.chats)
            out.removed.formUnion(entry.changes.removed)
            out.windows = out.windows || entry.changes.windows
            out.extras = out.extras || entry.changes.extras
        }
        // A chat back since (reopened) is a change, not a removal.
        out.removed.subtract(out.chats)
        return out
    }
}
