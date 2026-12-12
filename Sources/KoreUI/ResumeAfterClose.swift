import AppKit
import KoreModel
import src
import SwiftUI

package struct ResumeOffer: Equatable {
    package struct Item: Equatable {
        package let tab: UUID
        package var agents: Int
        package var commands: Int
        package var turn = false
        package var waiting = false
        package var queued = 0
        package var picked = true

        package var doing: String {
            if waiting { return "waiting on you" }
            if agents > 0 { return "working · \(agents == 1 ? "1 sub-agent" : "\(agents) sub-agents")" }
            if turn { return "working" }
            if commands > 0 { return commands == 1 ? "1 command running" : "\(commands) commands running" }
            if queued > 0 { return queued == 1 ? "1 queued message" : "\(queued) queued messages" }
            return "working"
        }

        var shortDoing: String {
            if waiting { return "waiting" }
            if agents > 0 || turn { return "working" }
            if commands > 0 { return commands == 1 ? "1 command" : "\(commands) commands" }
            if queued > 0 { return "\(queued) queued" }
            return "working"
        }
    }

    package var items: [Item]

    var withAgents: Bool { items.contains { $0.picked && $0.agents > 0 } }
    package var picked: Int { items.filter(\.picked).count }

    package var title: String {
        items.count == 1 ? "Resume the chat that was working?" : "Resume \(items.count) chats that were working?"
    }

    package var action: String { withAgents ? "Resume with sub-agents" : "Resume" }
}

extension Workspace {
    package static var ending = false

    package static func resumeText(agents: Int, commands: Int) -> String {
        var text = "Kore closed while you were working. Continue where you left off."
        if agents > 0 { text += " Your sub-agents were stopped too; start them again where they were." }
        if commands > 0 { text += " Background commands stopped; rerun any you still need." }
        return text
    }

    func work(of tab: ChatTab) -> SavedWork? {
        if Self.ending {
            if workAtEnd == nil { workAtEnd = Dictionary(tabs.compactMap { tab in liveWork(of: tab).map { (tab.id, $0) } }, uniquingKeysWith: { a, _ in a }) }
            return workAtEnd?[tab.id]
        }
        return liveWork(of: tab)
    }

    private func liveWork(of tab: ChatTab) -> SavedWork? {
        guard box == nil, tab.agent == nil, let chat = tab.chat, chat.hasLiveWork else { return nil }
        let agents = chat.transcript.agentSummary.running.count
        let commands = chat.commands.summary.total
        let queued = chat.queuedCount
        return SavedWork(agents: agents > 0 ? agents : nil, commands: commands > 0 ? commands : nil,
                         turn: chat.isBusy ? true : nil, waiting: chat.approvals.pending.isEmpty ? nil : true,
                         queued: queued > 0 ? queued : nil)
    }

    static func resumeItems(_ restored: [ChatTab], _ saved: [Saved.Tab]) -> [ResumeOffer.Item] {
        zip(restored, saved).compactMap { tab, saved in
            guard let work = saved.working, saved.session != nil, tab.chat != nil else { return nil }
            return ResumeOffer.Item(tab: tab.id, agents: work.agents ?? 0, commands: work.commands ?? 0,
                                    turn: work.turn ?? false, waiting: work.waiting ?? false, queued: work.queued ?? 0)
        }
    }

    func workChanged(_ tab: ChatTab) {
        guard box == nil, !isClosed, !Self.ending else { return }
        if resumeOffer != nil, tab.chat?.isBusy == true { dropResume(tab.id) }
        save()
    }

    func keepResumeTrue() {
        guard let offer = resumeOffer else { return }
        let open = Set(tabs.map(\.id))
        let items = offer.items.filter { open.contains($0.tab) }
        if items.count != offer.items.count { resumeOffer = items.isEmpty ? nil : ResumeOffer(items: items) }
    }

    private func dropResume(_ tab: UUID) {
        guard var offer = resumeOffer, offer.items.contains(where: { $0.tab == tab }) else { return }
        offer.items.removeAll { $0.tab == tab }
        resumeOffer = offer.items.isEmpty ? nil : offer
    }

    func askResume() async {
        guard !resumeAsked, let offer = resumeOffer, let window else { return }
        resumeAsked = true
        let items = offer.items
        let rows = items.map { item in
            AskRow(title: tabs.first { $0.id == item.tab }?.title ?? "Chat", detail: item.doing, short: item.shortDoing)
        }
        let place = "In \((folder.path as NSString).abbreviatingWithTildeInPath)"
        let time = resumeClosedAt.map(Self.closedTime)
        let agents = items.map { $0.agents > 0 }
        let question = AskQuestion(
            title: offer.title,
            detail: time.map { "\(place) · Kore closed at \($0)" } ?? place,
            choices: [AskChoice("Not now", .cancel), AskChoice("Resume", .accent)],
            preferred: 1, key: "resume", rows: rows, width: Size.Ask.listWidth,
            shortDetail: time.map { "\(place) · \($0)" } ?? place,
            retitle: { choice, ticks, narrow in
                choice == 1 && !narrow && zip(ticks, agents).contains { $0 && $1 } ? "Resume with sub-agents" : nil
            },
            needsTick: [1])
        let answer = await KoreAsk.shared.ask(question, in: window)
        guard resumeOffer != nil else { return }
        if answer.choice == 1 {
            let ticks = answer.ticks.count == items.count ? answer.ticks : items.map { _ in true }
            resumeWork(Set(zip(items, ticks).filter(\.1).map(\.0.tab)))
        } else {
            dismissResume()
        }
    }

    static func closedTime(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    func resumeWork(_ ticked: Set<UUID>? = nil) {
        guard let offer = resumeOffer else { return }
        resumeOffer = nil
        save()
        let picked = offer.items.filter { ticked?.contains($0.tab) ?? $0.picked }.compactMap { item in
            tabs.first(where: { $0.id == item.tab })?.chat.map { ($0, Self.resumeText(agents: item.agents, commands: item.commands)) }
        }
        let sent = picked.filter { chat, text in chat.sendFromLink(text, done: nil) }.count
        UILog.event("resume-work", ["chats": String(sent), "offered": String(offer.items.count)])
    }

    func dismissResume() {
        guard resumeOffer != nil else { return }
        resumeOffer = nil
        save()
        UILog.event("resume-work", ["dismissed": "1"])
    }
}
