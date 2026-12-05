import Foundation

/// A chat's Arsenal tier (`z-docs/design/kore-access.html`). Each adds to the one before; Full has no
/// commands behind it yet, so the popup leaves it out. The raw values are the wire and defaults ids
/// (`watch`, `own`, `drive`, `device`); `title` is what the user and the agent read (the owner,
/// 2026-12-04): Read; Window, everything in its own window; Workspace, the same in every window;
/// Device, the same across devices.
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
    /// It opens chats (Window and up).
    package var opensChats: Bool { [.own, .drive, .device].contains(self) }

    /// What it lets the chat's agent do, in a line.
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
