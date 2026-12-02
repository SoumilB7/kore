import AppKit
import src
import SwiftUI

/// Resume after a close nobody chose to make mid-work (the owner via Kore-main, 2026-11-24): the
/// window closing, Kore quitting, crashing, or the Mac restarting. Each saved chat tab notes whether
/// its chat had live work then (`Chat.hasLiveWork`, the idle rest's rule too: a turn, a card
/// waiting, sub-agents, background commands, a queued send), and how many sub-agents and commands.
/// The note is kept current as turns, agents and commands start and end (`Chat.onWorkChanged`,
/// then the window's debounced save), so a crash leaves it too; a quit keeps it as it was when the
/// quit began. Reopened, the window offers those chats once, in one central Kore popup over the
/// dimmed window (`KoreAsk`): a row per chat, what it was doing, ticked; Resume sends each ticked
/// chat a short note, as if typed. Not now, Esc or a click beside it lets it go for good. A box's
/// chats run on there, so a box window notes none; a rested chat has no live work, so it's never offered.

/// A chat working as its window went: its sub-agents and background commands then (nil: none),
/// whether a turn ran, whether an approval waited on you, and its queued sends.
struct SavedWork: Codable, Equatable {
    var agents: Int?
    var commands: Int?
    var turn: Bool? = nil
    var waiting: Bool? = nil
    var queued: Int? = nil
}

/// The chats a reopened window offers to carry on, picked by default.
package struct ResumeOffer: Equatable {
    package struct Item: Equatable {
        package let tab: UUID
        package var agents: Int
        package var commands: Int
        package var turn = false
        package var waiting = false
        package var queued = 0
        package var picked = true

        /// What it was doing, as its row says it: "working · 2 sub-agents", "1 command running",
        /// "waiting on you", "1 queued message".
        package var doing: String {
            if waiting { return "waiting on you" }
            if agents > 0 { return "working · \(agents == 1 ? "1 sub-agent" : "\(agents) sub-agents")" }
            if turn { return "working" }
            if commands > 0 { return commands == 1 ? "1 command running" : "\(commands) commands running" }
            if queued > 0 { return queued == 1 ? "1 queued message" : "\(queued) queued messages" }
            return "working"
        }

        /// The same, shorter, for a narrow window.
        package var shortDoing: String {
            if waiting { return "waiting" }
            if agents > 0 || turn { return "working" }
            if commands > 0 { return commands == 1 ? "1 command" : "\(commands) commands" }
            if queued > 0 { return "\(queued) queued" }
            return "working"
        }
    }

    package var items: [Item]

    /// "Resume with sub-agents" while a picked chat had them running.
    package var withAgents: Bool { items.contains { $0.picked && $0.agents > 0 } }
    package var picked: Int { items.filter(\.picked).count }

    /// The popup's question.
    package var title: String {
        items.count == 1 ? "Resume the chat that was working?" : "Resume \(items.count) chats that were working?"
    }

    package var action: String { withAgents ? "Resume with sub-agents" : "Resume" }
}

extension Workspace {
    /// Kore is quitting: from the quit's start, what was working is kept as it was then, not as
    /// the CLIs end (`applicationShouldTerminate`).
    package static var ending = false

    /// The note a resumed chat is sent: the same for Claude and Codex, short (it's in every resumed chat).
    package static func resumeText(agents: Int, commands: Int) -> String {
        var text = "Kore closed while you were working. Continue where you left off."
        if agents > 0 { text += " Your sub-agents were stopped too; start them again where they were." }
        if commands > 0 { text += " Background commands stopped; rerun any you still need." }
        return text
    }

    /// What a chat's tab notes now: its live work (`Chat.hasLiveWork`), else nil.
    /// A box's chats go on there; a closed chat isn't working.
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

    /// The restored tabs whose chats were working when the window went, as the saved tabs say.
    static func resumeItems(_ restored: [ChatTab], _ saved: [Saved.Tab]) -> [ResumeOffer.Item] {
        zip(restored, saved).compactMap { tab, saved in
            guard let work = saved.working, saved.session != nil, tab.chat != nil else { return nil }
            return ResumeOffer.Item(tab: tab.id, agents: work.agents ?? 0, commands: work.commands ?? 0,
                                    turn: work.turn ?? false, waiting: work.waiting ?? false, queued: work.queued ?? 0)
        }
    }

    /// A chat's turn, agents or commands changed: the note is saved again (a crash keeps it). One
    /// the cue offers that's going again (the user sent it something) leaves the offer.
    func workChanged(_ tab: ChatTab) {
        guard box == nil, !isClosed, !Self.ending else { return }
        if resumeOffer != nil, tab.chat?.isBusy == true { dropResume(tab.id) }
        save()
    }

    /// The offer kept true to the tabs: a closed one leaves it.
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

    /// Asks once, in this window, as it first shows (`window`): a row per chat, ticked (one chat
    /// is just named), All · None, Not now and Resume. Its keys are the popup's while it's up.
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

    /// When the window last went, as the popup says it: the time today, else the day too.
    static func closedTime(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    /// Resume: each picked chat is sent its note, as if typed (queued if it's busy); the offer goes.
    /// Soon after a crash, each chat's CLI waits out the last Kore's as it starts (`LastKore`).
    package func resumeWork(_ ticked: Set<UUID>? = nil) {
        guard let offer = resumeOffer else { return }
        resumeOffer = nil
        save()
        let picked = offer.items.filter { ticked?.contains($0.tab) ?? $0.picked }.compactMap { item in
            tabs.first(where: { $0.id == item.tab })?.chat.map { ($0, Self.resumeText(agents: item.agents, commands: item.commands)) }
        }
        let sent = picked.filter { chat, text in chat.sendFromLink(text, done: nil) }.count
        UILog.event("resume-work", ["chats": String(sent), "offered": String(offer.items.count)])
    }

    /// Not now (Esc, a click beside it): nothing sent, and the offer never comes back (saved
    /// now, the tabs note nothing working).
    package func dismissResume() {
        guard resumeOffer != nil else { return }
        resumeOffer = nil
        save()
        UILog.event("resume-work", ["dismissed": "1"])
    }
}
