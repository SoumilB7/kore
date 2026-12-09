import Foundation
import HostClient
import KoreCore
import LinkProtocol
import src

@MainActor
package enum ChatCopyAsk {
    package enum From {
        case chat(Chat, in: Workspace?)
        case history(Workspace, session: String)
        case box(device: String, windowId: String, id: String)
    }

    package enum To {
        case mac(Workspace)
        case box(device: String, windowId: String)
    }

    static var boxKeys: @MainActor () -> [String] = { BoxList.shared.boxes.map(\.alias) }
    static var directory: @MainActor () -> NodeDirectory = { .shared }

    static func boxKey(_ device: String) -> String? {
        let id = device.lowercased()
        return boxKeys().first { key in
            key.lowercased() == id || directory().entry(forKey: key)?.device.uuidString.lowercased() == id
        }
    }

    package static func run(
        from: From, to: To, provider said: String, title asked: String, phone: UUID?, refuses: @escaping @MainActor (_ box: UUID?, _ name: String) -> String?
    ) async -> Result<Void, MoveFailure> {
        func refused(_ key: String) -> MoveFailure? {
            refuses(directory().entry(forKey: key)?.device ?? UUID(uuidString: key), NodeNames.name(key)).map { MoveFailure($0) }
        }
        var named: [String] = []
        if case .box(let device, _, _) = from { named.append(device) }
        if case .box(let device, _) = to { named.append(device) }
        for device in named {
            guard let key = boxKey(device) else { return .failure(MoveFailure("That box isn't one of this Mac's")) }
            if let failure = refused(key) { return .failure(failure) }
        }
        let held = ChatPasting.Held()
        defer { held.release() }
        func boxFolder(_ device: String, _ windowId: String) async -> Result<(String, String, HostConnection), MoveFailure> {
            guard let key = boxKey(device) else { return .failure(MoveFailure("That box isn't one of this Mac's")) }
            let link = ChatPasting.connection(key)
            held.hold(link)
            guard await ChatMoving.online(link) else { return .failure(MoveFailure("Can't reach \(NodeNames.name(key)) · nothing changed")) }
            guard let folder = link.folders.first(where: { $0.windowId == windowId && $0.missing != true }) else {
                return .failure(MoveFailure("That folder isn't on \(NodeNames.name(key)) any more"))
            }
            return .success((key, folder.path, link))
        }
        let source: ChatSpot, id: String
        var known: String?
        var (provider, title) = (said, asked.trimmingCharacters(in: .whitespaces))
        switch from {
        case .chat(let chat, let window):
            guard let session = chat.sessionId else { return .failure(MoveFailure("That chat has nothing to copy yet")) }
            let spot = window?.spot ?? .mac(chat.folder.path)
            guard case .mac = spot else { return .failure(MoveFailure("Copy it from \(spot.destination)'s list")) }
            (source, id) = (spot, session)
            (provider, title, known) = (chat.provider.id, chat.title, chat.resumedFile)
        case .history(let window, let session):
            guard let row = window.chats.first(where: { $0.id == session }) else { return .failure(MoveFailure("That chat isn't in this folder's history")) }
            (source, id) = (window.spot(of: session), session)
            (provider, title, known) = (Registry.provider(for: row.agent).id, row.title, row.file?.path)
        case .box(let device, let windowId, let chat):
            switch await boxFolder(device, windowId) {
            case .failure(let failure): return .failure(failure)
            case .success(let (key, folder, link)):
                (source, id) = (.box(alias: key, folder: folder), chat)
                if let known = link.chats[chat] { (provider, title) = (known.provider, known.title.isEmpty ? title : known.title) }
            }
        }
        let target: ChatSpot, window: Workspace?
        switch to {
        case .mac(let workspace):
            (target, window) = (workspace.spot, workspace)
        case .box(let device, let windowId):
            switch await boxFolder(device, windowId) {
            case .failure(let failure): return .failure(failure)
            case .success(let (key, folder, _)): (target, window) = (.box(alias: key, folder: folder), nil)
            }
        }
        for case .box(let alias, _) in [source, target] { if let failure = refused(alias) { return .failure(failure) } }
        if title.isEmpty { title = "Untitled chat" }
        let clip = ChatClipboard.Clip(spot: source, id: id, provider: provider, title: title, cut: false, known: known)
        let duplicate = source == target
        let shownIn = window ?? Workspace.all.allObjects.first { !$0.isClosed && $0.spot == target } ?? Workspace.all.allObjects.first { !$0.isClosed && $0.spot == source }
        let stopper = Spawn()
        let transfer = shownIn.map {
            TransferProgress.shared.begin(
                "Copying chat to \(target.destination)", done: "Copied chat to \(target.destination)", window: $0.transferKey,
                peer: ChatPasting.measuredPeer(from: source, to: target), cancel: { stopper.stop() },
                retry: { Task { _ = await run(from: from, to: to, provider: said, title: asked, phone: phone, refuses: refuses) } })
        }
        func failed(_ failure: MoveFailure) -> Result<Void, MoveFailure> {
            if let transfer { TransferProgress.shared.finish(transfer, failure: failure.line, cancelled: false) }
            return .failure(failure)
        }
        let carried = await ChatPasting.settings(of: clip)
        let fromEnd: CopyEnd, toEnd: CopyEnd
        switch (
            await ChatPasting.end(source, held: held, transfer: transfer, stopper: stopper), await ChatPasting.end(target, held: held, transfer: transfer, stopper: stopper)
        ) {
        case (.success(let a), .success(let b)): (fromEnd, toEnd) = (a, b)
        case (.failure(let failure), _), (_, .failure(let failure)): return failed(failure)
        }
        var copies = ChatPasting.copies()
        copies.arsenalAllowed = Arsenal.shared.allowed
        copies.asked = true
        copies.phone = phone
        copies.stopper = stopper
        if let transfer {
            copies.progress = { bytes, total in TransferProgress.shared.update(transfer, bytes: bytes, total: total) }
            copies.noted = { TransferProgress.shared.note(transfer, $0) }
        }
        let newTitle = duplicate ? "\(title) (copy)" : title
        let mark = "Copied from “\(title)” · \(source.shown)"
        let made: ChatCopy
        switch await copies.copy(CopySource(end: fromEnd, id: id, provider: provider, title: title, known: known, settings: carried), to: toEnd, title: newTitle, line: mark) {
        case .failure(let failure): return failed(failure)
        case .success(let copy): made = copy
        }
        if let transfer { TransferProgress.shared.finish(transfer) }
        if made.chatId == nil { ChatCopyMarks.shared.set(made.provider, made.session, mark) }
        ArsenalRecords.carry(from: id, to: made.chatId ?? made.session)
        switch target {
        case .box(let alias, _):
            if let chatId = made.chatId {
                ChatPlaces.shared.carried(
                    alias: alias, chatId: chatId, tier: nil, whole: true, notes: made.notes, context: made.settings.contextReading)
            }
        case .mac:
            guard let window, let cli = Registry.provider(made.provider) else { break }
            let session = SessionSummary(id: made.session, agent: cli.historyAgent, title: newTitle, updated: .now)
            let chat = window.linkLand(ChatLanding(session: session, alias: "", settings: made.settings, whole: true, notes: made.notes))
            Task { await window.refresh() }
            // Codex stores a thread's name apart from its rollout, so a copied thread must be renamed explicitly.
            if duplicate || made.provider == ProviderDescriptor.codex.id, let chat { Task { await chat.applyRename(newTitle) } }
        }
        return .success(())
    }
}
