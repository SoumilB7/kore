import Foundation

/// A device removed on a box itself (its console, a phone's removal of a lost Mac) that this Mac
/// still holds (S5): the box keeps it out of every push until the owner allows it again, with
/// Touch ID here (a re-allow signed by this Mac's approval key, naming the removal's `epoch`) or
/// on the box's console.
package struct KeptOut: Equatable, Hashable, Sendable {
    package let box: UUID
    package let boxName: String
    package let device: UUID
    package let name: String
    package let epoch: Int
    /// The last try's one line, while it's the box's last word.
    package var note: String?

    package init(box: UUID, boxName: String, device: UUID, name: String, epoch: Int, note: String? = nil) {
        (self.box, self.boxName, self.device, self.name, self.epoch, self.note) = (box, boxName, device, name, epoch, note)
    }

    /// "Pixel 9 removed on mybox".
    package var line: String { "\(name) removed on \(boxName)" }
}
