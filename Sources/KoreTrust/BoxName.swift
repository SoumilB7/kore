import Foundation

/// A box's name is the owner's (S5, F31): the owner names a box on a Mac (Devices ⋯ Rename), the
/// Mac sends that name with its pushes (`DevicesWire.Set.name`), and the box keeps it and says it
/// to every device on its links: in its welcome (`host.named`) and, when it changes, as
/// `box.named`. A phone keeps it in the box's record, so it shows while its Mac is away. The box
/// never names itself from its host name; an older box says none, and phones keep the Mac's.
package enum BoxName {
    /// Box → its links: `{"t":"box.named","name"}`, the owner's new name for it.
    package static let told = "box.named"
    /// The longest name kept, as a device's.
    package static let most = 64

    package struct Told: Codable, Equatable, Sendable {
        package var t = BoxName.told
        package var name: String

        package init(name: String) { self.name = name }
    }

    /// A name as the box keeps it: trimmed, at most `most` characters, no control characters;
    /// nil for one that's empty after that.
    package static func clean(_ name: String?) -> String? {
        guard let name else { return nil }
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(most))
        guard !trimmed.isEmpty, !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return trimmed
    }
}
