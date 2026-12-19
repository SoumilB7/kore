import LinkProtocol
import SwiftUI
import src

enum NeedsYou {
    static func line(_ ask: CardAsk) -> String {
        switch ask {
        case .permission: "Asks to go ahead"
        case .question: "Has a question"
        case .plan: "Has a plan to approve"
        case .planReady: "Plan ready to build"
        case .signIn: "Needs a sign-in on the Mac"
        }
    }

    static func ask(_ kind: AttnItem.Kind) -> CardAsk {
        switch kind {
        case .permission, .unknown: .permission
        case .question: .question
        case .plan: .plan
        case .planReady: .planReady
        case .signIn: .signIn
        }
    }

    @MainActor static func ask(_ tab: ChatTab) -> CardAsk? {
        if let board = tab.board { return board.orderedChats.lazy.compactMap(\.needsYou).first }
        guard let chat = tab.chat else { return nil }
        if let agent = tab.agent { return chat.approvals.ask(agent: agent) }
        return chat.needsYou
    }

    @MainActor static func waiting(_ tabs: [ChatTab]) -> [Chat] {
        var seen = Set<ObjectIdentifier>()
        return tabs.flatMap { tab -> [Chat] in
            if let board = tab.board { return board.orderedChats.filter { $0.needsYou != nil } }
            return NeedsYou.ask(tab) != nil ? tab.chat.map { [$0] } ?? [] : []
        }
        .filter { seen.insert(ObjectIdentifier($0)).inserted }
    }
}

extension Chat {
    @MainActor var needsYou: CardAsk? { approvals.ask ?? boxCards.first.map { NeedsYou.ask($0.kind) } }
}

struct NeedsYouPoint: View {
    var body: some View {
        Circle().fill(Theme.warning)
            .frame(width: Size.needsYouPoint, height: Size.needsYouPoint)
            .background(Circle().fill(Theme.background).padding(-Size.needsYouRing))
    }
}

extension View {
    func needsYou(_ ask: CardAsk?, story: StoryID) -> some View {
        overlay(alignment: .topTrailing) {
            if ask != nil {
                NeedsYouPoint()
                    .storyMark(story.part(.needsYou))
                    .offset(x: Size.needsYouPoint / 2, y: -Size.needsYouPoint / 3)
            }
        }
        .tip(ask.map(NeedsYou.line) ?? "")
    }
}
