import Foundation
import LinkProtocol
import Observation

@MainActor @Observable
final class AccountPrivacy {
    static let shared = AccountPrivacy()
    private static let key = "accountPrivacy"

    var on = UserDefaults.standard.bool(forKey: key) {
        didSet { UserDefaults.standard.set(on, forKey: Self.key) }
    }

    func shown(_ email: String) -> String { on ? Self.mask(email) : email }

    nonisolated static func mask(_ email: String) -> String { AccountUsage.mask(email) }

    nonisolated static func pill(plan: String?, perToken: Bool) -> String? { AccountUsage.pill(plan: plan, perToken: perToken) }
}
