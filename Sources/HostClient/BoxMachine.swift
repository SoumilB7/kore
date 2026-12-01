import Foundation
import LinkProtocol

/// A box's machine as last found, kept per box (`hosts/<box>/machine.json`).
extension BoxMachine {
    static func file(_ alias: String, root: URL) -> URL { HostCache(alias: alias, root: root).folder.appendingPathComponent("machine.json") }

    package static func cached(_ alias: String, root: URL = HostCache.root()) -> BoxMachine? {
        (try? Data(contentsOf: file(alias, root: root))).flatMap { try? JSONDecoder().decode(BoxMachine.self, from: $0) }
    }

    package func keep(_ alias: String, root: URL = HostCache.root()) {
        let url = Self.file(alias, root: root)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}
