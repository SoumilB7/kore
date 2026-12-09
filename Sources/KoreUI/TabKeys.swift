import AppKit
import SwiftUI

enum TabKey: Equatable {
    case close, reopen, next, previous, number(Int), account, arsenal, paste
    case escape

    static func of(_ characters: String?, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> TabKey? {
        let flags = modifiers.intersection([.command, .shift, .option, .control])
        if keyCode == 48 {
            switch flags {
            case .control: return .next
            case [.control, .shift]: return .previous
            default: return nil
            }
        }
        if keyCode == 53, flags.isEmpty { return .escape }
        if flags == [.command, .shift], characters?.lowercased() == "t" { return .reopen }
        if flags == [.command, .option], characters?.lowercased() == "k" || keyCode == 40 { return .arsenal }
        guard flags == .command, let key = characters?.lowercased() else { return nil }
        if key == "w" { return .close }
        if key == "," { return .account }
        if key == "v" { return .paste }
        if let n = Int(key), (1...9).contains(n) { return .number(n) }
        return nil
    }
}

struct TabKeys: ViewModifier {
    let workspace: Workspace
    @StateObject private var monitor = Held<Any?>(nil)

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard monitor.value == nil else { return }
                let workspace = workspace
                monitor.value = WindowEvents.monitor(.keyDown) { event in
                    guard let window = workspace.window, event.window === window,
                        let key = TabKey.of(event.charactersIgnoringModifiers, keyCode: event.keyCode, modifiers: event.modifierFlags)
                    else { return event }
                    switch key {
                    case .close: if !event.isARepeat { workspace.perform(.closeTab) }
                    case .reopen:
                        guard workspace.canReopenClosedTab else { return event }
                        if !event.isARepeat { workspace.perform(.reopenClosedTab) }
                    case .next: workspace.perform(.nextTab)
                    case .previous: workspace.perform(.previousTab)
                    case .number(let n): workspace.selectNumber(n)
                    case .account: workspace.openAccount()
                    case .arsenal: if !event.isARepeat { workspace.toggleArsenal() }
                    case .paste:
                        guard ChatPasting.pastesOnKey(window.firstResponder, in: window), OptionsMenu.shared.items.isEmpty, !workspace.hasOverlay
                        else { return event }
                        if !event.isARepeat { ChatPasting.paste(into: workspace) }
                    case .escape:
                        guard !workspace.selection.isEmpty, OptionsMenu.shared.items.isEmpty, workspace.groupEdit == nil, !workspace.hasOverlay else { return event }
                        workspace.clearSelection()
                    }
                    return nil
                }
            }
            .onDisappear {
                if let value = monitor.value { NSEvent.removeMonitor(value) }
                monitor.value = nil
            }
    }
}
