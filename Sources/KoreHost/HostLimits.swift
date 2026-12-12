import Foundation
import KoreTrust
import LinkProtocol

struct HostLimits {
    var bucket = MessageBucket(rate: 20, burst: 40)
    var commands = RateLimiter(limit: 30, per: 60)
    var sends = RateLimiter(limit: 10, per: 60)
    var accounts = RateLimiter(limit: 10, per: 60)
    var reads = RateLimiter(limit: 2, per: 1)

    private var uploaded: [(at: Date, bytes: Int)] = []

    mutating func uploadFits(_ size: Int, at now: Date) -> Bool {
        uploaded.removeAll { now.timeIntervalSince($0.at) >= 3600 }
        return uploaded.reduce(size, { $0 + $1.bytes }) <= PolicyTable.blobBytesPerHour
    }

    mutating func uploadBegan(_ size: Int, at now: Date) { uploaded.append((now, size)) }

    enum Verdict: Equatable {
        case ok
        case drop
        case refuse(String)
        case end
    }

    mutating func admit(_ message: LinkMessage, at now: Date) -> Verdict {
        if case .blobPutChunk = message { return .ok }
        switch bucket.take(at: now) {
        case .ok: break
        case .over:
            if case .cmd(let id, _) = message { return .refuse(id) }
            return .drop
        case .far: return .end
        }
        switch message {
        case .cmd(let id, let command):
            guard commands.take(at: now) else { return .refuse(id) }
            if case .send = command, !sends.take(at: now) { return .refuse(id) }
            if case .control(let kind, _) = command, kind.onAccount, !accounts.take(at: now) { return .refuse(id) }
            return .ok
        case .historyList(let id, _, _, _, _):
            return reads.take(at: now) ? .ok : .refuse("history.list:" + id)
        default:
            return .ok
        }
    }
}
