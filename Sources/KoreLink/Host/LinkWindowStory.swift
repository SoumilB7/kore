import Foundation
import KoreUI
import LinkProtocol

@MainActor
package enum LinkWindowStory {
    package static func id(_ workspace: Workspace) -> String { LinkSnapshot.windowID(workspace) }

    package static var shown: [String] { LinkSnapshot.ownWorkspaces().map(LinkSnapshot.windowID) }

    package static func close(_ windowId: String, force: Bool = false) async -> String {
        var args = ControlArgs()
        args.windowId = windowId
        if force { args.force = true }
        if case .deny(let code, _) = LinkAsk.check(.windowClose, args, nil, arsenal: nil) { return code.rawValue }
        let outcome = await LinkControlActions.apply(.windowClose, args, control: .full)
        return outcome.ok ? "ok" : outcome.code?.rawValue ?? "refused"
    }
}
