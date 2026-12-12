import Foundation

extension Data {
    package mutating func dropFront(_ count: Int) {
        removeFirst(count)
        if startIndex >= Swift.max(self.count, 64 * 1024) { self = isEmpty ? Data() : Data(self) }
    }
}
