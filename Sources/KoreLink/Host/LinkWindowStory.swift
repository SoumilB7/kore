import Foundation
import KoreUI
import LinkProtocol

/// A phone's `window.close` as a storyline sends it: the phone's own checks (`LinkAsk`), then the
/// Mac's action, as `LinkPeer` runs a phone's command.
@MainActor
package enum LinkWindowStory {
    package static func id(_ workspace: Workspace) -> String { LinkSnapshot.windowID(workspace) }

    /// The windows the phone is shown, by id.
    package static var shown: [String] { LinkSnapshot.ownWorkspaces().map(LinkSnapshot.windowID) }

    /// What the phone hears: "ok", else the result's code.
    package static func close(_ windowId: String, force: Bool = false) async -> String {
        var args = ControlArgs()
        args.windowId = windowId
        if force { args.force = true }
        if case .deny(let code, _) = LinkAsk.check(.windowClose, args, nil, arsenal: nil) { return code.rawValue }
        let outcome = await LinkControlActions.apply(.windowClose, args, control: .full)
        return outcome.ok ? "ok" : outcome.code?.rawValue ?? "refused"
    }
}
