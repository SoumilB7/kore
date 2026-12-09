import Foundation

package struct KeptOut: Equatable, Hashable, Sendable {
    package let box: UUID
    package let boxName: String
    package let device: UUID
    package let name: String
    package let epoch: Int
    package var note: String?

    package init(box: UUID, boxName: String, device: UUID, name: String, epoch: Int, note: String? = nil) {
        (self.box, self.boxName, self.device, self.name, self.epoch, self.note) = (box, boxName, device, name, epoch, note)
    }

    package var line: String { "\(name) removed on \(boxName)" }
}
