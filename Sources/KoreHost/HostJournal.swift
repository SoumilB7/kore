import Foundation
import KoreCore
import KoreTrust
import LinkProtocol

// Never log secrets, tokens or chat text: stderr goes to the systemd journal.
package enum HostJournal {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var toStderr = !KoreLog.isTestProcess
    nonisolated(unsafe) private static var sink: (@Sendable (String) -> Void)?

    nonisolated(unsafe) private static var watchers: [UUID: @Sendable (String) -> Void] = [:]

    package static func listen(_ to: (@Sendable (String) -> Void)?) {
        lock.withLock {
            sink = to
            toStderr = false
        }
    }

    package static func watch(_ to: @escaping @Sendable (String) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { watchers[id] = to }
        return id
    }

    package static func unwatch(_ id: UUID) { _ = lock.withLock { watchers.removeValue(forKey: id) } }

    package static func note(_ event: String, _ fields: KeyValuePairs<String, String?> = [:], level: KoreLog.Level = .info) {
        note(event, pairs: fields.map { ($0.key, $0.value) }, level: level)
    }

    private static func note(_ event: String, pairs fields: [(String, String?)], level: KoreLog.Level = .info) {
        let body = KoreLog.body(event, fields.compactMap { key, value in value.map { (key, KoreLog.redacted($0)) } })
        let (sink, toStderr, watching) = lock.withLock { (sink, toStderr, Array(watchers.values)) }
        if toStderr { FileHandle.standardError.write(Data((KoreLog.line(at: Date(), level, body) + "\n").utf8)) }
        sink?(body)
        for watcher in watching { watcher(body) }
    }

    package static func audit(_ event: String, _ fields: KeyValuePairs<String, String?> = [:]) { note("audit " + event, fields) }

    package static func rekey(device: UUID, how: String, old: Data, new: Data, _ extra: [String: String] = [:]) {
        var fields: [(String, String?)] = [("device", device.uuidString.lowercased()), ("how", how), ("old", KeyPrint.short(old)), ("new", KeyPrint.short(new))]
        for key in extra.keys.sorted() { fields.append((key, extra[key])) }
        note("audit rekey", pairs: fields)
    }

    package static func code(_ error: Error) -> Int32 {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError { return ENOSPC }
        return error.domain == NSPOSIXErrorDomain ? Int32(error.code) : (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { Int32($0.code) } ?? EIO
    }

    static func writeFailed(_ url: URL, _ code: Int32) {
        note(code == ENOSPC ? "disk full" : "write failed", ["path": url.path, "reason": String(cString: strerror(code))], level: .error)
    }
}

package enum HostVersion {
    package static let string: String = {
        let text = String(decoding: PackageResources.VERSION, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "unknown" : text
    }()

    package static var link: String { "\(LinkProto.major).\(LinkProto.boxMinor)" }
}
