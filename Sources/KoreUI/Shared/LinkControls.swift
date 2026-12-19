import AppKit
import KoreCore
import KoreModel
import Foundation
import LinkProtocol
import src

extension Chat {
    package struct LinkControlState {
        package var modelId: String?
        package var effort: String?
        package var fast: Bool?
        package var fastOffered: Bool
        package var planAllow: Bool
        package var contextPct: Int?
        package var autoCompactAt: Int?
        package var compacting: Bool
        package var remote: String
    }

    package var linkControlState: LinkControlState {
        let usage = context.usage
        let pct = usage.flatMap { u in u.window.flatMap { $0 > 0 ? min(100, u.used * 100 / $0) : nil } }
        let remote: String =
            if controls.remoteChanging { "changing" } else if controls.remote != nil { "on" } else if controls.remoteUnavailable != nil {
                "unavailable"
            } else { "off" }
        return LinkControlState(
            modelId: controls.modelId, effort: controls.effort, fast: controls.fastKnown ? controls.fastMode : nil,
            fastOffered: controls.fastModeShown, planAllow: controls.planAllow, contextPct: pct, autoCompactAt: context.autoCompactAt,
            compacting: context.compacting, remote: remote)
    }

    package struct LinkRescueState {
        package var stalled: Bool
        package var offline: Bool
        package var retryTurn: String?
        package var slept: Bool
        package var limitReset: Date?
        package var continuesAt: Date?
        package var sendsAtReset: Bool
    }

    package var linkRescueState: LinkRescueState {
        LinkRescueState(
            stalled: connection == .stalled, offline: connection == .offline, retryTurn: transcript.retryableTurn,
            slept: transcript.linkLatestSlept, limitReset: limitReset?.at, continuesAt: transcript.linkContinuesAt,
            sendsAtReset: sendsAtReset != nil)
    }

    package var linkCanCompact: Bool { canCompact }
    package var linkCanSendAtReset: Bool { limitReset != nil && sendsAtReset == nil && !status.isRunning && !accountRestartPending }
    package var linkCanFork: Bool { status.sessionId != nil }
    package var linkModels: [ModelOption] { controls.models }
    package var linkEffortScale: [String] { controls.effortScale }

    package func linkRename(_ title: String) { rename(title) }

    package func linkSetModel(_ id: String) -> Bool {
        guard let option = controls.models.first(where: { $0.id == id }) else { return false }
        setModel(option)
        return true
    }

    package func linkSetEffort(_ level: String) -> Bool {
        guard controls.effortScale.contains(level) else { return false }
        setEffort(level)
        return true
    }

    package func linkSetFast(_ on: Bool) -> Bool {
        guard controls.fastModeShown, !controls.fastChanging, on == false || controls.fastOffered != false else { return false }
        setFastMode(on)
        return true
    }

    package func linkCompact(_ instructions: String) -> Bool {
        guard canCompact else { return false }
        compact(instructions: instructions)
        return true
    }

    package func linkSetAutoCompact(_ point: Int?) { setAutoCompact(point) }

    package func linkRetry(_ turnId: String?) -> Bool {
        if let turnId {
            guard transcript.retryableTurn == turnId, !isBusy else { return false }
            retryTurn(turnId)
        } else {
            guard connection == .stalled else { return false }
            retryStalled()
        }
        return true
    }

    package func linkContinue() -> Bool {
        guard transcript.linkLatestSlept, !isBusy else { return false }
        continueTurn()
        return true
    }

    package func linkSendAtReset(_ text: String, files: [URL]) -> Bool {
        guard linkCanSendAtReset else { return false }
        let kept = (command, draft, attachments)
        (command, draft, attachments) = (nil, text, files.map(Attachment.init(url:)))
        sendAtReset()
        let went = sendsAtReset != nil
        (command, draft, attachments) = kept
        return went
    }

    package func linkCancelContinue() { cancelContinue() }

    package var linkDraft: String {
        guard let command else { return draft }
        return "/" + command.name + (draft.isEmpty ? "" : " " + draft)
    }

    package func linkSetDraft(_ text: String) {
        guard text != linkDraft else { return }
        restoreDraft(text, commands: controls.commands)
    }

    package func linkLoadEarlier() { loadEarlierConversation() }

    package func linkChanges(turn: String, path: String) -> FileChange? {
        let changes = transcript.changes(ofTurn: turn)
        let full = path.hasPrefix("/") ? path : folder.appendingPathComponent(path).standardizedFileURL.path
        return changes.first { $0.path == full }
    }

    package var linkFolder: URL { folder }
}

extension TranscriptStore {
    var linkLatestSlept: Bool { latestTurnSlept }

    var linkContinuesAt: Date? { continuation?.at }

    package func linkEntry(_ id: String) -> Entry? { entries.first { $0.id.uuidString == id } }
}

extension Workspace {
    private func keepingActive<T>(_ change: () -> T) -> T {
        let shown = activeID
        let out = change()
        if activeID != shown, let tab = tabs.first(where: { $0.id == shown }) { select(tab) }
        return out
    }

    private func newTabs(_ change: () -> Void) -> [ChatTab] {
        let before = Set(tabs.map(\.id))
        keepingActive(change)
        return tabs.filter { !before.contains($0.id) }
    }

    func linkLand(_ landing: ChatLanding) -> Chat? {
        keepingActive {
            if activeTab.isEmpty { newTab() }
            return land(landing)
        }
    }

    package func linkSelect(_ tab: ChatTab) { select(tab) }

    package enum LinkClose: Equatable { case closed, asks, held(String), gone }

    static func phoneHeld(_ tabs: [ChatTab]) -> String? {
        for chat in tabs.compactMap(\.chat) {
            var hold = chat.arsenalCloseHold
            hold.turn = false
            if let refusal = hold.refusal { return "\u{201C}\(chat.title)\u{201D}: " + refusal }
        }
        return nil
    }

    package func linkClose(_ tab: ChatTab, force: Bool) -> LinkClose {
        guard tabs.contains(where: { $0 === tab }) else { return .gone }
        if !force, tab.chat?.isBusy == true || tab.board?.orderedChats.contains(where: \.isBusy) == true { return .asks }
        if let held = Self.phoneHeld([tab]) { return .held(held) }
        keepingActive { close(tab) }
        return .closed
    }

    package var linkCanReopenTab: Bool { !closedTabs.isEmpty }
    package func linkReopenTab() { keepingActive { reopenClosedTab() } }
    package func linkMoveTab(_ tab: ChatTab, to index: Int) { moveTab(tab, to: max(0, min(index, tabs.count - 1))) }

    package func linkStartChat(provider id: String, model: String?, board: ChatTab?, section: UUID?, group: UUID?) -> Chat? {
        guard let provider = Registry.provider(id) else { return nil }
        if let board {
            let before = Set(board.board?.orderedChats.map(ObjectIdentifier.init) ?? [])
            keepingActive { startChat(provider, on: board, section: section, slot: nil) }
            let chat = board.board?.orderedChats.first { !before.contains(ObjectIdentifier($0)) }
            if let chat { Self.linkStarts(chat) }
            if let model { chat?.launchModel = model }
            return chat
        }
        guard let chat = startChatFromLink(provider: id) else { return nil }
        if let model { chat.launchModel = model }
        if let group, let tab = tabs.first(where: { $0.chat === chat }) { add(tab, to: group) }
        return chat
    }

    package func linkFork(_ chat: Chat, entryId: String, after: Bool, arsenal: Bool) async -> Chat? {
        guard let entry = chat.transcript.linkEntry(entryId) else { return nil }
        let start = after ? await chat.forkStart(after: entry) : await chat.forkStart(entry)
        guard let start else { return nil }
        let made = newTabs { fork(chat, start, text: after ? "" : entry.text, arsenal: arsenal) }
        if let fork = made.first?.chat { Self.linkCaps(fork) }
        return made.first?.chat
    }

    static func linkStarts(_ chat: Chat) {
        let first = chat.provider.modes[0].id
        if chat.controls.mode != first { chat.setMode(first, remember: false, raises: false) }
    }

    static func linkCaps(_ chat: Chat) {
        let capped = LinkPolicy.cappedMode(chat.controls.mode, provider: chat.provider.id)
        chat.setModeCeiling(min(chat.modeCeiling ?? .max, LinkPolicy.raiseCap.rawValue))
        if capped != chat.controls.mode { chat.setMode(capped, remember: false, raises: false) }
    }

    package func linkNewBoard() -> ChatTab? { newTabs { newBoard() }.first }

    package func linkAttach(_ tab: ChatTab, to board: ChatTab, section: UUID?) { keepingActive { attach(tab, to: board, section: section) } }

    package func linkDetach(_ chat: Chat, from board: ChatTab, toTab: Bool) -> Bool {
        guard let tile = board.board?.chats.first(where: { $0.value === chat })?.key else { return false }
        detach(tile, from: board, select: toTab)
        return true
    }

    package func linkRemoveSection(_ id: UUID, from board: ChatTab) { removeSection(id, from: board) }

    package func linkEditSection(_ id: UUID, on board: ChatTab, name: String? = nil, swatch: Swatch?? = nil, into target: UUID? = nil) -> Bool {
        guard let model = board.board, model.board.section(id) != nil else { return false }
        if let target {
            guard target != id, model.board.section(target) != nil else { return false }
            model.edit { $0.mergeSection(id, into: target) }
        } else if let name {
            model.edit { $0.rename(id, to: name) }
        } else if let swatch {
            model.edit { $0.setSwatch(id, swatch) }
        }
        save()
        return true
    }

    package var linkSessions: [SessionSummary] { chats }

    package func linkOpenSession(_ id: String) -> Chat? {
        guard let session = chats.first(where: { $0.id == id }) else { return nil }
        if let open = tabs.first(where: { $0.chat?.sessionId == id })?.chat { return open }
        if let opened = newTabs({ open(session) }).first?.chat {
            Self.linkStarts(opened)
            return opened
        }
        return tabs.first(where: { $0.chat?.sessionId == id })?.chat
    }

    package func linkRenameSession(_ id: String, to title: String) async -> Bool {
        guard let session = chats.first(where: { $0.id == id }) else { return false }
        await rename(session, to: title)
        return true
    }

    package func linkArchiveSession(_ id: String, _ on: Bool) async -> Bool {
        guard let session = chats.first(where: { $0.id == id }) else { return false }
        if on {
            if openTab(for: id)?.chat?.isBusy == true { return false }
            return await archive(session, asked: true)
        } else {
            let shown = activeID
            await unarchive(session)
            if activeID != shown, let tab = tabs.first(where: { $0.id == shown }) { select(tab) }
        }
        return true
    }

    package enum LinkWindowClose: Equatable { case closed, asks, held(String), gone, unsaved, refused }

    package func linkCloseWindow(force: Bool) -> LinkWindowClose {
        guard let window, !isClosed else { return .gone }
        let working = terminals.workingCount > 0
            || tabs.contains(where: { $0.chat?.isBusy == true || $0.board?.orderedChats.contains(where: \.isBusy) == true })
        if !force, working { return .asks }
        let boards = tabs.flatMap { $0.board?.orderedChats ?? [] }.map { chat in
            let tab = ChatTab()
            tab.chat = chat
            return tab
        }
        if let held = Self.phoneHeld(tabs + boards) { return .held(held) }
        flushAutoSaves()
        guard unsavedFiles.isEmpty else { return .unsaved }
        let closed = Closed()
        let watch = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in
            closed.value = true
        }
        UnsavedGuard.confirmed(window) { window.performClose(nil) }
        NotificationCenter.default.removeObserver(watch)
        return closed.value || isClosed ? .closed : .refused
    }

    private final class Closed: @unchecked Sendable { var value = false }
}

extension AppModel {
    package var linkRecents: [URL] { recents }
    package var linkCanReopenWindow: Bool { canReopenClosedWindow }
    package func linkReopenWindow() { reopenClosedWindow() }
}

@MainActor
package enum LinkAwake {
    package static var state: (mode: String, on: Bool)? { StayAwake.current.map { ($0.mode.rawValue, $0.isOn) } }

    package static func choose(_ mode: String) -> Bool {
        guard let awake = StayAwake.current else { return false }
        if mode == "off" {
            awake.turnOff()
            return true
        }
        guard let picked = StayAwake.Mode(rawValue: mode) else { return false }
        awake.choose(picked)
        return true
    }
}
