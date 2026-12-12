import Foundation
import KoreCore

// Claude takes no per-message answer for held peer messages: crossSessionInbound applies to all held at once.
@MainActor
package final class ClaudePeerHolds {
    package static let cardID = "peer-hold"
    package static let cap: TimeInterval = 2

    package struct Held: Equatable, Sendable {
        package let uuid: String
        package let from: String
        package let name: String?
        package let cause: String
    }

    package struct Card: Equatable, Sendable {
        package let title: String
        package let senders: [Approval.HeldSender]
        let refuseOnly: Bool
        package let allowNote: String?
    }

    package enum Action: Equatable, Sendable {
        case policy(String?)
        case card(Card?)
        case notice(String)
    }

    package private(set) var held: [Held] = []
    private var window: (accept: Bool, uuids: Set<String>, by: String?, closes: Date)?
    package var now: () -> Date = Date.init
    package var bypass = false
    private var shown: Card?

    package init() {}

    package var open: Bool { window != nil }

    package func frame(_ hold: PeerHold) -> [Action] {
        var out: [Action] = []
        switch hold.state {
        case .held:
            if !held.contains(where: { $0.uuid == hold.uuid }) {
                held.append(Held(uuid: hold.uuid, from: hold.from, name: hold.name, cause: hold.cause ?? "mode-unknown"))
            }
        case .released:
            let message = take(hold)
            if let window {
                if window.accept, !window.uuids.contains(hold.uuid) {
                    out.append(.notice("Also let in: a message from \(Self.who(message?.name ?? hold.name))"))
                }
                self.window?.uuids.remove(hold.uuid)
            }
        case .dropped:
            let message = take(hold)
            let from = Self.who(message?.name ?? hold.name)
            if let window, !window.accept {
                if !window.uuids.contains(hold.uuid) { out.append(.notice("Also refused: a message from \(from)")) }
                self.window?.uuids.remove(hold.uuid)
            } else if message != nil || hold.outcome != "refused" {
                out.append(.notice("A message from \(from) wasn't delivered: " + Self.why(hold.outcome)))
            }
        }
        if let window, window.uuids.isEmpty { out += close() }
        out += refresh()
        return out
    }

    private func take(_ hold: PeerHold) -> Held? {
        guard let index = held.firstIndex(where: { $0.uuid == hold.uuid }) else { return nil }
        return held.remove(at: index)
    }

    package func answer(allow: Bool, by: String? = nil) -> [Action] {
        guard window == nil, !held.isEmpty, !(allow && shown?.refuseOnly == true) else {
            shown = nil
            return refresh()
        }
        window = (allow, Set(held.map(\.uuid)), by, now().addingTimeInterval(Self.cap))
        var out: [Action] = [.policy(allow ? "accept" : "refuse")]
        if allow {
            let names = Self.list(held.map(\.name))
            out.append(.notice(by.map { "Let in by \($0): \(names)" } ?? "Let in: \(names)"))
        }
        return out + refresh()
    }

    package func tick() -> [Action] {
        guard let window, now() >= window.closes else { return [] }
        return close() + refresh()
    }

    private func close() -> [Action] {
        window = nil
        return [.policy(nil)]
    }

    package func exited() -> [Action] {
        let lost = held
        held = []
        window = nil
        return lost.map { .notice("A message from \(Self.who($0.name)) wasn't delivered: " + Self.why("discarded")) } + refresh()
    }

    private func refresh() -> [Action] {
        let card = held.isEmpty || window != nil ? nil : card()
        guard card != shown else { return [] }
        shown = card
        return [.card(card)]
    }

    private func card() -> Card {
        let causes = Set(held.map(\.cause))
        let refuseOnly = !causes.isDisjoint(with: ["managed-setting", "repo-setting", "invalid-setting"])
        let what = held.count == 1 ? "A message from \(Self.who(held[0].name))" : "\(held.count) messages from \(Self.list(held.map(\.name)))"
        let title = "\(what) is held: " + Self.reason(held.first?.cause ?? "", bypass: bypass)
        let note = refuseOnly ? "A setting Kore can't change holds it: only Deny works here." : nil
        return Card(
            title: title, senders: held.map { Approval.HeldSender(from: $0.from, name: $0.name) }, refuseOnly: refuseOnly, allowNote: note)
    }

    static func who(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "another session" }
        return "“\(name)”"
    }

    static func list(_ names: [String?]) -> String {
        var seen: [String] = []
        for name in names.map(who) where !seen.contains(name) { seen.append(name) }
        return seen.joined(separator: ", ")
    }

    static func reason(_ cause: String, bypass: Bool) -> String {
        switch cause {
        case "mode-mismatch": bypass ? "this chat bypasses permissions and it doesn't" : "it bypasses permissions and this chat doesn't"
        case "no-mode-asserted": "it didn't say its permission mode"
        case "explicit-setting": "your crossSessionInbound setting holds messages"
        case "managed-setting": "your organization's settings hold messages"
        case "repo-setting": "this repo's settings hold messages"
        case "invalid-setting": "a settings file has an invalid crossSessionInbound"
        default: "Claude hasn't seen it yet"
        }
    }

    static func why(_ outcome: String?) -> String {
        switch outcome {
        case "expired": "it ran out of time while held"
        case "discarded": "this chat's CLI restarted while it was held"
        case "refused": "this chat refuses messages now"
        case "dropped": "Claude's inbox was full"
        default: "it was dropped"
        }
    }
}
