import Foundation

extension Data {
    /// Takes `count` bytes off the front of a byte queue (an outbox, a read buffer, a terminal's
    /// scrollback). Data's own `removeFirst` only moves its start: the storage keeps every byte
    /// ever appended, so a queue that carried 1 GB holds 1 GB until it's dropped. Here, what's left
    /// moves into fresh storage once the bytes let go outgrow it (and 64 KB), so a queue holds at
    /// most about twice what it has, and each byte is copied about once.
    package mutating func dropFront(_ count: Int) {
        removeFirst(count)
        // A fresh Data starts at 0: what lies before `startIndex` is let go but still held.
        if startIndex >= Swift.max(self.count, 64 * 1024) { self = isEmpty ? Data() : Data(self) }
    }
}
