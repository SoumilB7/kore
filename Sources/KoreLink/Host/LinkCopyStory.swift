import Foundation
import KoreUI
import LinkProtocol

@MainActor
package enum LinkCopyStory {
    private static let phone = UUID()

    package static func window(_ workspace: Workspace) -> String { LinkSnapshot.windowID(workspace) }

    package static func ask(_ ask: CopyAsk) async -> String? {
        var args = ControlArgs()
        args.copy = ask
        if case .deny(_, let line) = LinkAsk.check(.chatCopyVia, args, nil, arsenal: nil) { return line }
        let outcome = await LinkControlActions.apply(.chatCopyVia, args, control: .full, phone: phone)
        return outcome.ok ? nil : outcome.message ?? "refused"
    }
}
