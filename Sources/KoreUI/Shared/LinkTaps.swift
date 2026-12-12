import AppKit
import HostClient
import LinkProtocol
import Observation
import src

@MainActor
package enum LinkTaps {
    package static var on = false
    package static var event: ((Chat, ChatEvent) -> Void)?
    package static var boxAttention: ((Chat, AttnTurn?) -> Void)?
    package static var dirty: (() -> Void)?
    package static var layout: (() -> Void)?
    package static var draft: ((Chat) -> Void)?
    package static var doorbell: ((_ event: NSAppleEventDescriptor, _ reply: NSAppleEventDescriptor) -> Void)?
    package static var netStarted: ((KoreNetSwitch) -> Void)?
    package static var quit: (() -> Void)?
    package static var slash: (() -> [SlashCommand])?
    package static var slashChosen: ((String) -> Void)?
}

@MainActor @Observable
package final class LinkMark {
    package var name: String
    package var recent: [String] = []
    @ObservationIgnored package let disconnect: () -> Void

    package static let recentMax = 6

    package init(name: String, disconnect: @escaping () -> Void) {
        self.name = name
        self.disconnect = disconnect
    }

    package func record(_ line: String) {
        recent.insert(line, at: 0)
        if recent.count > Self.recentMax { recent.removeLast(recent.count - Self.recentMax) }
    }

    package var line: String { "\(name) linked" }
}

extension Workspace {
    package static func showLinkMark(_ mark: LinkMark?) {
        for workspace in all.allObjects where workspace.linkMark !== mark { workspace.linkMark = mark }
    }
}

extension StoryID {
    package enum Link {
        package static let mark = StoryID(.titlebar, "link")
        package static let popup = StoryID(.titlebar, "link.popup")
        package static let disconnect = popup.part(.close)
        package static let card = StoryID(.welcome, "link.card")
        package static let allow = card.part(.allow)
        package static let allowFull = StoryID(.welcome, "link.card.full")
        package static let deny = card.part(.deny)
        static let deviceCard = StoryID.Net.card
        static let deviceAllow = StoryID.Net.allow
        static let deviceDeny = StoryID.Net.deny
    }
}
