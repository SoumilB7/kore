import Foundation

package enum BoxCopyWords {
    package enum Why: Equatable, Sendable {
        case unreachable
        case pipeBroke
        case revoked
        case busy
        case keyRefused
        case hostKey
        case noRsync
        case stalled
        case full
        case permission
        case other(Int32)
    }

    package static func why(status: Int32, said: String, overPipe: Bool) -> Why {
        let why = why(status: status, said: said)
        return why == .unreachable && overPipe ? .pipeBroke : why
    }

    package static func why(status: Int32, said: String) -> Why {
        let text = said.lowercased()
        if let pipe = text.range(of: "kore pipe: ") {
            let words = text[pipe.upperBound...]
            if words.contains("was revoked") { return .revoked }
            if words.contains("two copies to this box") { return .busy }
            return .pipeBroke
        }
        func has(_ any: String...) -> Bool { any.contains { text.contains($0) } }
        if has("host key verification failed", "remote host identification has changed") { return .hostKey }
        if has("permission denied (publickey", "permission denied (password", "too many authentication failures") { return .keyRefused }
        if status == 127 || has("rsync: command not found", "rsync: not found", "sh: rsync", "rsync: no such file") { return .noRsync }
        if has("no space left on device", "disk quota exceeded") { return .full }
        if status == 30 || has("timed out in data", "io timeout") { return .stalled }
        if status == 255 || [5, 10, 12, 35].contains(status)
            || has(
                "operation timed out", "connection timed out", "no route to host", "connection refused", "could not resolve hostname",
                "network is unreachable", "connection closed", "connection reset", "unexpected end of file", "connection unexpectedly closed",
                "broken pipe", "kex_exchange_identification")
        {
            return .unreachable
        }
        if has("permission denied", "operation not permitted", "read-only file system") { return .permission }
        return .other(status)
    }

    package static func line(_ why: Why, box: String) -> String {
        switch why {
        case .unreachable: "\(box) can't be reached over SSH right now"
        case .pipeBroke: "\(box) can't be reached right now"
        case .revoked: "\(box) no longer lets this Mac in"
        case .busy: "two copies with \(box) are running already"
        case .keyRefused: "\(box) didn't accept this Mac's SSH key"
        case .hostKey: "\(box)'s host key isn't the one this Mac knows"
        case .noRsync: "rsync isn't installed on \(box)"
        case .stalled: "the link to \(box) stalled"
        case .full: "a disk is full, on \(box) or this Mac"
        case .permission: "a file couldn't be read or written, on \(box) or this Mac"
        case .other(let code): "the copy with \(box) stopped (rsync \(code))"
        }
    }

    package static func line(status: Int32, said: String, box: String) -> String { line(why(status: status, said: said), box: box) }

    static func waitsForRoute(_ why: Why) -> Bool { [.unreachable, .stalled, .pipeBroke, .busy].contains(why) }
}
