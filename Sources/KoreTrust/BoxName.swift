import Foundation

package enum BoxName {
    package static let told = "box.named"
    package static let most = 64

    package struct Told: Codable, Equatable, Sendable {
        package var t = BoxName.told
        package var name: String

        package init(name: String) { self.name = name }
    }

    package static func clean(_ name: String?) -> String? {
        guard let name else { return nil }
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(most))
        guard !trimmed.isEmpty, !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return trimmed
    }
}
