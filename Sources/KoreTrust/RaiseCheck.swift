import Foundation
import Synchronization

package final class RaiseCheck: Sendable {
    package static let label = "kore-raise/1"
    package static let nonceSize = 32
    package static let lifetime: TimeInterval = 60
    package static let maxOutstanding = 16

    package enum Outcome: Equatable, Sendable {
        case ok
        case unknownNonce
        case expired
        case badSignature
    }

    private let clock: @Sendable () -> Date
    private let random: @Sendable (Int) -> Data
    private let issued = Mutex<[(nonce: Data, expires: Date)]>([])

    package init(clock: @escaping @Sendable () -> Date = { Date() }, random: @escaping @Sendable (Int) -> Data = { secureRandom($0) }) {
        self.clock = clock
        self.random = random
    }

    package func challenge() -> Data {
        let nonce = random(Self.nonceSize)
        let now = clock()
        issued.withLock { list in
            list.removeAll { $0.expires <= now }
            if list.count >= Self.maxOutstanding { list.removeFirst(list.count - Self.maxOutstanding + 1) }
            list.append((nonce, now.addingTimeInterval(Self.lifetime)))
        }
        return nonce
    }

    package static func digest(binding: Data, nonce: Data, chatId: String, modeId: String) -> Data {
        var p = Prefixed()
        p.add(label)
        p.add(binding)
        p.add(nonce)
        p.add(chatId)
        p.add(modeId)
        return p.sha256
    }

    package func verify(signature: Data, raiseKey: Data, binding: Data, nonce: Data, chatId: String, modeId: String) -> Outcome {
        let now = clock()
        let expires: Date? = issued.withLock { list in
            guard let i = list.firstIndex(where: { $0.nonce == nonce }) else { return nil }
            return list.remove(at: i).expires
        }
        guard let expires else { return .unknownNonce }
        guard now < expires else { return .expired }
        let digest = Self.digest(binding: binding, nonce: nonce, chatId: chatId, modeId: modeId)
        return IdentityProof.verify(signature, over: digest, key: raiseKey) ? .ok : .badSignature
    }
}
