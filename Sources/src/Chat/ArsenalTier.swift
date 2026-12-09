import Foundation

package enum ArsenalTier: String, CaseIterable, Sendable {
    case watch, own, drive, device, full

    package var title: String {
        switch self {
        case .watch: "Read"
        case .own: "Window"
        case .drive: "Workspace"
        case .device: "Device"
        case .full: "Full"
        }
    }
    package var built: Bool { self != .full }
    package var opensChats: Bool { [.own, .drive, .device].contains(self) }

    package var reach: String {
        switch self {
        case .watch: "reads this folder's chats"
        case .own: "also acts in its window: opens, sends, answers, in chats at its mode or lower"
        case .drive: "the same in every window"
        case .device: "the same across your devices"
        case .full: "not built yet"
        }
    }
}
