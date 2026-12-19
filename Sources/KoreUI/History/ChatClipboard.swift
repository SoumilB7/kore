import AppKit
import Foundation
import HostClient
import KoreCore
import LinkProtocol
import Observation
import PDFKit
import WebKit
import src

enum ChatSpot: Hashable {
    case mac(String)
    case box(alias: String, folder: String)

    var folderName: String {
        switch self {
        case .mac(let folder): URL(fileURLWithPath: folder).lastPathComponent
        case .box(_, let folder): BoxFolder.lastPart(folder)
        }
    }

    var shown: String {
        switch self {
        case .mac: folderName
        case .box(let alias, _): "\(folderName) on \(NodeNames.name(alias))"
        }
    }

    var destination: String {
        switch self {
        case .mac: folderName
        case .box(let alias, _): NodeNames.name(alias)
        }
    }
}

@MainActor @Observable
final class ChatClipboard {
    static let shared = ChatClipboard()

    struct Clip: Equatable {
        var spot: ChatSpot
        var id: String
        var provider: String
        var title: String
        var cut: Bool
        var known: String?

        var key: String { "\(spot)/\(provider)/\(id)" }
    }

    private(set) var clip: Clip?
    private(set) var generation = 0
    @ObservationIgnored private var pasteboardCount = 0
    @ObservationIgnored var changeCount: () -> Int = { StoryHost.pasteboard.changeCount }

    func put(_ clip: Clip) {
        self.clip = clip
        generation += 1
        pasteboardCount = changeCount()
    }

    func taken(_ generation: Int) {
        if generation == self.generation, clip?.cut == true { clip = nil }
    }

    func holds(_ clip: Clip, _ generation: Int) -> Bool { generation == self.generation && self.clip == clip }

    func clear() { clip = nil }

    var pastesChat: Bool { clip != nil && changeCount() == pasteboardCount }
}

@MainActor
final class ChatCopyMarks {
    static let shared = ChatCopyMarks()
    var url: URL? = HostCache.root().deletingLastPathComponent().appendingPathComponent("chat-copies.json")
    private var lines: [String: String]?

    private static func key(_ cli: String, _ id: String) -> String { cli + "/" + id }

    func line(_ cli: String, _ id: String) -> String? {
        load()
        return lines?[Self.key(cli, id)]
    }

    func set(_ cli: String, _ id: String, _ line: String) {
        load()
        lines?[Self.key(cli, id)] = line
        guard let url, let data = try? JSONEncoder().encode(lines) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func load() {
        guard lines == nil else { return }
        lines = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }
}

enum ChatPastePlan: Equatable {
    case open
    case copy
    case duplicate
    case bring
    case sendBack
    case adopt
    case copyThenRemove
    case refuse(String)

    static func of(_ clip: ChatClipboard.Clip, to target: ChatSpot, held: MovedChat?, boxChatOpen: Bool) -> ChatPastePlan {
        guard clip.cut else { return clip.spot == target ? .duplicate : .copy }
        if clip.spot == target { return .open }
        switch (clip.spot, target) {
        case (.mac, _) where held != nil:
            guard let held, target == .box(alias: held.alias, folder: held.boxFolder) else {
                return .refuse("“\(clip.title)” belongs to \(held.map { NodeNames.name($0.alias) } ?? "its box") · send it back there, or copy it")
            }
            return .sendBack
        case (.mac, .mac): return .copyThenRemove
        case (.mac, .box): return .adopt
        case (.box, .mac): return boxChatOpen ? .bring : .copyThenRemove
        case (.box, .box): return .copyThenRemove
        }
    }
}

@MainActor @Observable
final class ChatPasteLine: Identifiable {
    let id = UUID()
    var text: String
    var ask: String?
    @ObservationIgnored var go: () -> Void = {}

    init(_ text: String) { self.text = text }
}

@MainActor
enum ChatPasting {
    static var copies: () -> ChatCopies = {
        let kore = HostCache.root().deletingLastPathComponent()
        return ChatCopies(staging: HostCache.root().appendingPathComponent("copies", isDirectory: true), trash: kore.appendingPathComponent("trash/chats", isDirectory: true))
    }
    static var connection: (String) -> HostConnection = { BoxBinding.connection($0) }

    private static var moving: Set<String> = []

    static func clip(_ row: SessionSummary, in workspace: Workspace, cut: Bool) {
        let spot = workspace.spot(of: row.id)
        ChatClipboard.shared.put(
            ChatClipboard.Clip(spot: spot, id: row.id, provider: Registry.provider(for: row.agent).id, title: row.title, cut: cut, known: row.file?.path))
    }

    static func clip(of tab: ChatTab, in workspace: Workspace, cut: Bool) -> ChatClipboard.Clip? {
        guard tab.agent == nil, let chat = tab.chat else { return nil }
        if let box = chat.services as? BoxChatServices {
            guard let id = box.chatId else { return nil }
            return ChatClipboard.Clip(spot: .box(alias: box.connection.alias, folder: box.folder), id: id, provider: chat.provider.id, title: chat.title, cut: cut)
        }
        guard let session = chat.status.sessionId else { return nil }
        return ChatClipboard.Clip(spot: .mac(workspace.folder.path), id: session, provider: chat.provider.id, title: chat.title, cut: cut, known: chat.resumedFile)
    }

    static func tabItems(_ tab: ChatTab, in workspace: Workspace) -> [OptionItem] {
        guard tab.agent == nil, tab.chat != nil else { return [] }
        let can = clip(of: tab, in: workspace, cut: false) != nil
        return [
            OptionItem("Copy Chat", enabled: can) { if let clip = clip(of: tab, in: workspace, cut: false) { ChatClipboard.shared.put(clip) } },
            OptionItem("Cut Chat", enabled: can) { if let clip = clip(of: tab, in: workspace, cut: true) { ChatClipboard.shared.put(clip) } },
        ]
    }

    static func menuItems(_ workspace: Workspace, after: ChatTab? = nil) -> [OptionItem] {
        guard ChatClipboard.shared.clip != nil else { return [] }
        return [OptionItem("Paste Chat", enabled: workspace.chatPaste == nil, key: "⌘V") { paste(into: workspace, after: after) }]
    }

    static func pastesOnKey(_ responder: NSResponder?, in window: NSWindow) -> Bool {
        guard ChatClipboard.shared.pastesChat else { return false }
        return outsideText(responder, in: window)
    }

    static func outsideText(_ responder: NSResponder?, in window: NSWindow) -> Bool {
        guard let responder, responder !== window else { return true }
        if responder is SelectionResponderView { return true }
        if responder is NSText || responder is NSTextInputClient { return false }
        guard let view = responder as? NSView else { return false }
        var up: NSView? = view
        while let current = up {
            if current is WKWebView || current is PDFView { return false }
            up = current.superview
        }
        return true
    }

    static func paste(
        into workspace: Workspace, after: ChatTab? = nil, stop: Bool = false, again: (clip: ChatClipboard.Clip, generation: Int, session: String)? = nil
    ) {
        let board = ChatClipboard.shared
        guard let (clip, generation) = again.map({ ($0.clip, $0.generation) }) ?? board.clip.map({ ($0, board.generation) }), workspace.chatPaste == nil
        else { return }
        let session = again?.session ?? SessionCopy.newId()
        guard !clip.cut || !moving.contains(clip.key) else { return }
        let target = workspace.spot
        let held: MovedChat? = if case .mac = clip.spot { ChatPlaces.shared.store.session(clip.id) } else { nil }
        let open: Bool = if case .box(let alias, _) = clip.spot { connection(alias).chats[clip.id] != nil } else { false }
        let plan = ChatPastePlan.of(clip, to: target, held: held, boxChatOpen: open)
        switch plan {
        case .refuse(let line):
            return fail(line, in: workspace)
        case .open:
            ChatClipboard.shared.taken(generation)
            return land(clip.id, provider: clip.provider, title: clip.title, at: target, in: workspace, after: after)
        default:
            break
        }
        if clip.cut, !stop, working(clip) {
            let line = ChatPasteLine("“\(clip.title)” is working")
            line.ask = "Stop and move"
            line.go = { [weak workspace, weak after] in
                guard let workspace else { return }
                workspace.chatPaste = nil
                guard ChatClipboard.shared.holds(clip, generation) else { return paste(into: workspace, after: after) }
                paste(into: workspace, after: after, stop: true, again: (clip, generation, session))
            }
            workspace.chatPaste = line
            return
        }
        let stopper = Spawn()
        let verb = clip.cut ? "Moving" : "Copying"
        let transfer = TransferProgress.shared.begin(
            "\(verb) chat to \(target.destination)", done: "\(clip.cut ? "Moved" : "Copied") chat to \(target.destination)", window: workspace.transferKey,
            peer: Self.measuredPeer(from: clip.spot, to: target),
            cancel: { stopper.stop() },
            retry: { [weak workspace, weak after] in
                guard let workspace else { return }
                paste(into: workspace, after: after, again: (clip, generation, session))
            })
        if clip.cut { moving.insert(clip.key) }
        Task { [weak after] in
            defer { if clip.cut { moving.remove(clip.key) } }
            await run(plan, clip, generation, to: target, in: workspace, after: after, transfer: transfer, stopper: stopper, session: session)
        }
    }

    static func measuredPeer(from spot: ChatSpot, to target: ChatSpot) -> String? {
        if case .box(let alias, _) = spot, case .mac = target { return alias }
        return nil
    }

    static func working(_ clip: ChatClipboard.Clip) -> Bool {
        switch clip.spot {
        case .mac: return Workspace.localTab(session: clip.id)?.1.chat?.isWorking == true
        case .box(let alias, _): return connection(alias).chats[clip.id]?.state == .working
        }
    }

    static func settings(of clip: ChatClipboard.Clip) async -> ChatSettings? {
        guard case .mac(let folder) = clip.spot else { return nil }
        if let chat = Workspace.localTab(session: clip.id)?.1.chat { return ChatSettings(of: chat, draft: true) }
        return await kept(provider: clip.provider, session: clip.id, folder: folder, known: clip.known)
    }

    static func kept(
        provider: String, session: String, folder: String, known: String? = nil, env: [String: String] = ProcessInfo.processInfo.environment
    ) async -> ChatSettings {
        var kept = ChatSettings()
        if let point = AutoCompactMemory.shared.point(chat: session) { kept.autoCompact = point ?? 0 }
        kept.planAllow = ModeMemory.shared.planAllow(chat: session)
        kept.modeCeiling = ModeCeilings.at(session)
        kept.arsenal = ArsenalMemory.tier(key: ArsenalMemory.key(cli: provider, session: session))?.rawValue
        kept.draft = Workspace.local(URL(fileURLWithPath: folder))?.keptDraft(cli: provider, session: session) ?? ""
        let last = await FileBytes.off {
            let found = SessionCopy.files(provider: provider, session: session, folder: folder, known: known, env: env)
            return found.files.first.map { SessionSettings.last(provider: provider, file: found.root.appendingPathComponent($0)) } ?? SessionSettings()
        }
        let descriptor = Registry.provider(provider)
        kept.modelId = last.model.map { model in ArsenalModels.seen[provider]?.first { $0.resolved == model }?.id ?? model }
        kept.effort = last.effort
        kept.mode = last.mode.map { mode in descriptor?.held(mode, under: kept.modeCeiling) ?? mode }
        if descriptor?.planToggle != nil { kept.plan = last.plan }
        return kept
    }

    private static func run(
        _ plan: ChatPastePlan, _ clip: ChatClipboard.Clip, _ generation: Int, to target: ChatSpot, in workspace: Workspace, after: ChatTab?, transfer: UUID,
        stopper: Spawn, session: String
    ) async {
        let carried = await settings(of: clip)
        let held = Held()
        defer { held.release() }
        let from: CopyEnd, to: CopyEnd
        switch (await end(clip.spot, held: held, transfer: transfer, stopper: stopper), await end(target, held: held, transfer: transfer, stopper: stopper)) {
        case (.success(let a), .success(let b)): (from, to) = (a, b)
        case (.failure(let failure), _), (_, .failure(let failure)): return fail(failure.line, in: workspace, transfer: transfer)
        }
        let source = CopySource(end: from, id: clip.id, provider: clip.provider, title: clip.title, known: clip.known, settings: carried)
        var copies = copies()
        copies.arsenalAllowed = Arsenal.shared.allowed
        copies.stopper = stopper
        copies.progress = { bytes, total in TransferProgress.shared.update(transfer, bytes: bytes, total: total) }
        copies.noted = { TransferProgress.shared.note(transfer, $0) }
        switch plan {
        case .copy, .duplicate:
            let title = plan == .duplicate ? "\(clip.title) (copy)" : clip.title
            let mark = "Copied from “\(clip.title)” · \(clip.spot.shown)"
            switch await copies.copy(source, to: to, as: session, title: title, line: mark) {
            case .failure(let failure): return fail(failure.line, in: workspace, transfer: transfer)
            case .success(let made):
                done(transfer)
                if made.chatId == nil { ChatCopyMarks.shared.set(made.provider, made.session, mark) }
                ArsenalRecords.carry(from: clip.id, to: made.chatId ?? made.session)
                land(made, title: title, rename: plan == .duplicate || made.provider == ProviderDescriptor.codex.id, at: target, in: workspace, after: after)
            }
        case .copyThenRemove:
            let shown = stopLocal(clip)
            if shown != nil { try? await Task.sleep(for: .milliseconds(300)) }
            let (result, kept) = await copies.cut(source, to: to, as: session)
            switch result {
            case .failure(let failure):
                reopen(shown, clip)
                return fail(failure.line, in: workspace, transfer: transfer)
            case .success(let made):
                ChatClipboard.shared.taken(generation)
                ArsenalRecords.carry(from: clip.id, to: made.chatId ?? made.session, move: true)
                sourceChanged(clip)
                land(made, title: clip.title, rename: made.provider == ProviderDescriptor.codex.id, at: target, in: workspace, after: after)
                if let kept { return fail(kept.line, in: workspace, transfer: transfer) }
                done(transfer)
            }
        case .bring:
            guard case .box(let moves, let boxFolder) = from, case .mac(let mac) = target else { return }
            let result = await ChatMoving.release(moves, alias: moves.connection.alias, chatId: clip.id, boxFolder: boxFolder, macFolder: mac, stop: true)
            switch result {
            case .failure(let failure): return fail(failure.line, in: workspace, transfer: transfer)
            case .success(let brought):
                done(transfer)
                ChatClipboard.shared.taken(generation)
                ChatMoving.land(brought)
            }
        case .sendBack, .adopt:
            guard case .box(let moves, let boxFolder) = to, case .mac(let mac) = clip.spot,
                let provider = Registry.provider(clip.provider)
            else { return }
            let held = ChatPlaces.shared.store.session(clip.id)
            let shown = Workspace.localTab(session: clip.id)
            let chat = shown?.1.chat
            let title = chat?.title ?? clip.title
            let settings = carried ?? ChatSettings()
            if let (window, tab) = shown {
                chat?.stop()
                window.close(tab, remember: false)
                // Give the exiting CLI time to flush its last transcript writes before copying the session.
                try? await Task.sleep(for: .milliseconds(300))
            }
            let result =
                if plan == .sendBack, let held {
                    await moves.sendBack(held, title: title, settings: settings, mirrored: ChatMirrors.shared.count(held))
                } else {
                    await moves.send(session: clip.id, provider: clip.provider, from: mac, to: boxFolder, title: title, settings: settings)
                }
            switch result {
            case .failure(var failure):
                if failure.code == .staleGen { failure.line = "\(NodeNames.name(moves.connection.alias)) has that chat already · nothing changed" }
                if let window = shown?.0 {
                    window.open(SessionSummary(id: clip.id, agent: provider.historyAgent, title: title, updated: .now))
                }
                return fail(failure.line, in: workspace, transfer: transfer)
            case .success(let back):
                ChatPlaces.shared.noteGen(moves.connection.alias, back.chatId, (held?.gen ?? 0) + 1)
                let removed: Result<Void, MoveFailure> = plan == .adopt ? await copies.removeSource(source) : .success(())
                ChatClipboard.shared.taken(generation)
                sourceChanged(clip)
                ChatPlaces.shared.carried(
                    alias: moves.connection.alias, chatId: back.chatId, tier: back.settings.arsenal, whole: true, notes: back.notes,
                    context: back.settings.contextReading, reminder: back.settings.reminder ?? settings.reminder)
                ChatMoving.returned(alias: moves.connection.alias, boxFolder: boxFolder, chatId: back.chatId, after: after)
                if case .failure(let failure) = removed { return fail(failure.line, in: workspace, transfer: transfer) }
                done(transfer)
            }
        case .open, .refuse:
            break
        }
    }

    @MainActor final class Held {
        private var links: [HostConnection] = []
        func hold(_ link: HostConnection) {
            link.retain()
            links.append(link)
        }
        func release() {
            links.forEach { $0.release() }
            links = []
        }
    }

    static func end(_ spot: ChatSpot, held: Held, transfer: UUID?, stopper: Spawn) async -> Result<CopyEnd, MoveFailure> {
        switch spot {
        case .mac(let folder): return .success(.mac(folder))
        case .box(let alias, let folder):
            let link = connection(alias)
            held.hold(link)
            guard await ChatMoving.online(link) else { return .failure(MoveFailure("Can't reach \(NodeNames.name(alias)) · nothing changed")) }
            guard var moves = ChatMoving.engine(link) else { return .failure(MoveFailure("\(NodeNames.name(alias)) isn't an SSH alias Kore can use")) }
            moves.stopper = stopper
            if let transfer {
                moves.progress = { bytes, total in TransferProgress.shared.update(transfer, bytes: bytes, total: total) }
                moves.noted = { TransferProgress.shared.note(transfer, $0) }
            }
            return .success(.box(moves, folder: folder))
        }
    }

    private static func stopLocal(_ clip: ChatClipboard.Clip) -> Workspace? {
        guard case .mac = clip.spot, let (window, tab) = Workspace.localTab(session: clip.id) else { return nil }
        tab.chat?.stop()
        window.close(tab, remember: false)
        return window
    }

    private static func reopen(_ window: Workspace?, _ clip: ChatClipboard.Clip) {
        guard let window, let provider = Registry.provider(clip.provider) else { return }
        window.open(SessionSummary(id: clip.id, agent: provider.historyAgent, title: clip.title, updated: .now))
    }

    private static func sourceChanged(_ clip: ChatClipboard.Clip) {
        let window: Workspace? =
            switch clip.spot {
            case .mac(let folder): Workspace.local(URL(fileURLWithPath: folder))
            case .box(let alias, let folder): Workspace.all.allObjects.first { !$0.isClosed && $0.box?.alias == alias && $0.box?.folder == folder }
            }
        if let window { Task { await window.refresh() } }
    }

    private static func land(_ made: ChatCopy, title: String, rename: Bool, at target: ChatSpot, in workspace: Workspace, after: ChatTab?) {
        if case .box(let alias, let folder) = target, let chatId = made.chatId {
            ChatPlaces.shared.carried(
                alias: alias, chatId: chatId, tier: made.settings.arsenal, whole: made.whole, notes: made.notes,
                context: made.settings.contextReading, reminder: made.settings.reminder)
            return ChatMoving.returned(alias: alias, boxFolder: folder, chatId: chatId, after: after)
        }
        guard let provider = Registry.provider(made.provider) else { return }
        let session = SessionSummary(id: made.session, agent: provider.historyAgent, title: title, updated: .now)
        let chat = workspace.land(ChatLanding(session: session, alias: "", settings: made.settings, whole: made.whole, notes: made.notes), after: after)
        Task { await workspace.refresh() }
        // Codex stores a thread's name apart from its rollout, so a copied thread must be renamed explicitly.
        if rename, let chat { Task { await chat.applyRename(title) } }
    }

    private static func land(_ id: String, provider: String, title: String, at target: ChatSpot, in workspace: Workspace, after: ChatTab?) {
        guard let provider = Registry.provider(provider) else { return }
        if case .box(let alias, let folder) = target { return ChatMoving.openBox(BoxPlace(alias: alias, folder: folder), id) }
        workspace.open(SessionSummary(id: id, agent: provider.historyAgent, title: title, updated: .now), after: after)
    }

    private static func done(_ transfer: UUID) { TransferProgress.shared.finish(transfer) }

    static func fail(_ text: String, in workspace: Workspace, transfer: UUID? = nil) {
        let id = transfer ?? TransferProgress.shared.begin(text, done: text, window: workspace.transferKey)
        TransferProgress.shared.finish(id, failure: text, cancelled: text == "Cancelled" || text.hasSuffix(": Cancelled"))
    }
}

extension Workspace {
    var spot: ChatSpot {
        if let box { return .box(alias: box.alias, folder: box.folder) }
        return .mac(folder.path)
    }

    var transferKey: String { box?.key ?? folder.standardizedFileURL.path }

    func spot(of id: String) -> ChatSpot {
        if let paired, boxRowPlace(id) != nil { return .box(alias: paired.alias, folder: paired.folder) }
        return spot
    }
}
