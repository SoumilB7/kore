import Foundation

package let KoreCapDomain = "github.com/SoumilB7/kore/cap/device"

package enum AppCap {
    package static let taggedCap: Ability = [.read, .ask]

    package static func abilities(capMap: [String: [JSONValue]]?, tagged: Bool) -> Ability? {
        guard let grants = capMap?[KoreCapDomain], !grants.isEmpty else { return nil }
        var out: Ability = []
        for grant in grants {
            guard let one = parse(grant) else { return nil }
            out.formUnion(one)
        }
        if tagged { out = out.effective.intersection(taggedCap) }
        return out.isEmpty ? nil : out
    }

    package static func parse(_ grant: JSONValue) -> Ability? {
        guard case .object(let fields) = grant, Set(fields.keys) == ["v", "abilities"],
              case .int(1) = fields["v"], case .array(let list) = fields["abilities"], !list.isEmpty else { return nil }
        var names: [String] = []
        for item in list {
            guard case .string(let name) = item else { return nil }
            names.append(name)
        }
        return Ability(names: names)
    }
}
