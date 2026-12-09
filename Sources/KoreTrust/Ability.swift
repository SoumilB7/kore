import Foundation

package enum NodeKind: String, Codable, Sendable, CaseIterable {
    case mac, box, phone
}

package struct Ability: OptionSet, Hashable, Sendable {
    package let rawValue: Int
    package init(rawValue: Int) { self.rawValue = rawValue }

    package static let read = Ability(rawValue: 1 << 0)
    package static let ask = Ability(rawValue: 1 << 1)
    package static let run = Ability(rawValue: 1 << 2)

    package static let named: [(String, Ability)] = [("read", .read), ("ask", .ask), ("run", .run)]

    package var names: [String] { Self.named.filter { contains($0.1) }.map(\.0) }

    package init?(names: [String]) {
        var out: Ability = []
        for name in names {
            guard let one = Self.named.first(where: { $0.0 == name })?.1, !out.contains(one) else { return nil }
            out.insert(one)
        }
        self = out
    }

    package var effective: Ability {
        if contains(.run) { return [.read, .ask, .run] }
        if contains(.ask) { return [.read, .ask] }
        return self
    }

    package func allows(_ needed: Ability) -> Bool { effective.isSuperset(of: needed) }
}

extension Ability: Codable {
    package init(from decoder: any Decoder) throws {
        let names = try decoder.singleValueContainer().decode([String].self)
        guard let set = Ability(names: names) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "abilities \(names)"))
        }
        self = set
    }

    package func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(names)
    }
}
