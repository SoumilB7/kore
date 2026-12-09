import Foundation
import KoreCore
import LinkProtocol
import src

@MainActor
package final class LinkChatBackend: ChatBackend, HostFollower {
    package struct Making: Sendable {
        package var model: String?
        package var forkFrom: String?
        package var forkAt: String?
        package var title: String?
        package var mode: String?
        package var effort: String?
        package var settings: ChatSettings?

        package init(
            model: String? = nil, forkFrom: String? = nil, forkAt: String? = nil, title: String? = nil, mode: String? = nil, effort: String? = nil,
            settings: ChatSettings? = nil
        ) {
            self.settings = settings
            self.model = model
            self.forkFrom = forkFrom
            self.forkAt = forkAt
            self.title = title
            self.mode = mode
            self.effort = effort
        }

        var fork: (from: String, at: String)? { forkFrom.flatMap { from in forkAt.map { (from, $0) } } }
    }

    package let events: AsyncStream<ChatEvent>
    private let continuation: AsyncStream<ChatEvent>.Continuation
    package private(set) var chatId: String?
    package let connection: HostConnection
    private let provider: ProviderDescriptor
    private let folder: String
    private let making: Making

    private var log: String?
    private var seq: Int?
    private var assembler = StreamAssembler()
    private var shown = false
    private var openTurn: TurnID?
    private var catchingUp = true
    private var backlog: [ChatEvent] = []
    private var starting: Task<Void, Error>?
    private var closed = false
    package var mirror = false
    private var titleSaid: String?
    private var sentHere: Set<String> = []
    private var asked: [String: Approval] = [:]

    package var onTitle: ((String) -> Void)?
    package var localPath: ((String) -> String)?
    package var onCreated: ((String) -> Void)?
    package var arsenal: () -> String? = { nil }
    package var arsenalUntil: () -> Int64? = { nil }
    private func boxTier(_ tier: String?) -> String? { BoxTools.said(tier, caps: connection.caps) }
    private var note: String?
    package var onAutoCompact: ((Int?) -> Void)?
    package var onDraft: ((String) -> Void)?
    package var onDraftFiles: (([DraftFile]) -> Void)?
    package var onArsenal: ((String?) -> Void)?
    package var opener: () -> ArsenalOpener? = { nil }
    package var keptOpener: () -> ArsenalOpener? = { nil }
    package var keptArsenal: () -> Void = {}
    package var onBoxRuns: ((Bool) -> Void)?
    package var onReportsHeld: ((Bool) -> Void)?
    package var onReminder: ((LinkReminder?) -> Void)?
    package var onOpener: ((ArsenalOpener?) -> Void)?
    private var seen: (autoCompact: Int??, draft: String?, arsenal: String??, opener: ArsenalOpener??) = (nil, nil, nil, nil)
    private var draftRev: Int??
    private var ownDraftRevs = 0
    private var setting: (autoCompact: Int, draft: Int, arsenal: Int, opener: Int) = (0, 0, 0, 0)
    private var draftSoon: Task<Void, Never>?
    private var seenFiles: [DraftFile]?
    private var filesSoon: Task<Void, Never>?
    private var settingFiles = 0
    private var boxSaid = BoxControls()
    private var inFlight: [BoxControls.Field: Int] = [:]
    package var usage: @Sendable (ForwardedRequest) -> Void = { request in Task { await KoreUsage.shared.forwarded(request) } }
    package var login: @Sendable (String, String, String?) -> Void = { box, cli, email in
        Task { await KoreUsage.shared.boxLogin(box: box, cli: cli, email: email) }
    }
    package var shares: @Sendable (PlanReading, String) async -> KoreShares? = { reading, cli in
        await Task.detached(priority: .utility) { await KoreUsage.shared.shares(for: reading, cli: cli) }.value
    }
    package var whoIs: @MainActor (HostConnection, String) async -> String? = { connection, cli in
        let result = await connection.command { HostWire.refresh(id: $0, provider: cli) }
        return result.ok ? result.account?.email : nil
    }

    package init(connection: HostConnection, provider: ProviderDescriptor, folder: String, chatId: String?, making: Making = Making()) {
        self.connection = connection
        self.provider = provider
        self.folder = folder
        self.making = making
        self.chatId = chatId
        (events, continuation) = AsyncStream.makeStream(of: ChatEvent.self)
    }

    package convenience init(connection: HostConnection, provider: ProviderDescriptor, folder: String, chatId: String?, model: String?) {
        self.init(connection: connection, provider: provider, folder: folder, chatId: chatId, making: Making(model: model))
    }

    package var sessionId: String? { chatId }
    package var historiesWhole: Bool { true }

    package func start() async throws {
        if let starting { return try await starting.value }
        let task = Task { try await begin() }
        starting = task
        do {
            try await task.value
        } catch {
            starting = nil
            throw error
        }
    }

    private func begin() async throws {
        if chatId == nil {
            var m = making
            let opener = offers("setOpener") ? opener() : nil
            if let opener {
                m.settings = m.settings ?? ChatSettings()
                m.settings?.opener = opener
            }
            let (folder, provider) = (folder, provider.id)
            let result = await connection.command {
                HostWire.newChat(
                    id: $0, folder: folder, provider: provider, model: m.model, fork: m.fork, title: m.title, mode: m.mode, effort: m.effort,
                    settings: m.settings)
            }
            guard result.ok, let id = result.chatId else { throw HostRefusal(result, alias: connection.alias) }
            chatId = id
            if opener != nil { seen.opener = .some(opener) }
            onCreated?(id)
            if boxTier(arsenal()) != nil, m.settings?.arsenal == nil { sayArsenal(arsenal()) }
        }
        guard let chatId, !closed else { return }
        let cache = connection.cache
        let copy = await Task.detached { cache.events(chat: chatId) }.value
        if let id = copy.log {
            log = id
            seq = copy.items.last?.s
            past(assembler.take(copy.items))
        }
        if let meta = connection.chats[chatId] { self.meta(meta) }
        if mirror { return }
        connection.follow(self)
        if !connection.isOnline { linked(false) }
    }

    package var following: ChatFollow? {
        chatId.map { ChatFollow(chatId: $0, after: seq, log: log, arsenal: boxTier(arsenal()), arsenalUntil: until(boxTier(arsenal()))) }
    }

    private func until(_ tier: String?) -> Int64? { tier == "device" ? arsenalUntil() : nil }

    package func reread() async {
        guard mirror, let chatId, !closed else { return }
        let cache = connection.cache
        let copy = await Task.detached(priority: .utility) { cache.events(chat: chatId) }.value
        guard let id = copy.log, !closed else { return }
        if id == log {
            let items = seq.map { last in copy.items.filter { $0.s > last } } ?? copy.items
            if !items.isEmpty { take(ChatEvents(chatId: chatId, log: id, items: items), keep: false) }
        } else {
            take(ChatEvents(chatId: chatId, log: id, reset: true, items: copy.items), keep: false)
        }
    }

    package func streamed(_ frame: ChatEvents) { take(frame, keep: true) }

    private func take(_ frame: ChatEvents, keep: Bool) {
        guard let chatId, !closed else { return }
        defer { if frame.live == true { caughtUp() } }
        if frame.reset == true {
            let had = frame.log == log ? seq : nil
            assembler.reset()
            var taken: [(item: StreamItem, event: ChatEvent)] = []
            for item in frame.items {
                guard let event = assembler.take(item), had.map({ item.s > $0 }) ?? true else { continue }
                taken.append((item, event))
            }
            let rebuild = shown && taken.contains { ChatEngine.isReplay($0.event) }
            var list = taken.filter { rebuild || !ownRow($0.item, $0.event) }.map(\.event)
            if rebuild, let at = list.firstIndex(where: ChatEngine.isReplay), case .replayed(let history) = list[at] {
                list[at] = .historyReplaced(history)
            }
            log = frame.log
            seq = frame.seq ?? seq
            if keep { connection.cache.restart(log: frame.log, items: frame.items, chat: chatId) }
            heard(taken.map(\.item))
            arrive(list)
            return
        }
        guard frame.log == log else { return }
        let items = seq.map { last in frame.items.filter { $0.s > last } } ?? frame.items
        guard let last = items.last?.s else { return }
        seq = last
        if keep { connection.cache.append(items, chat: chatId) }
        var list: [ChatEvent] = []
        for item in items {
            guard let event = assembler.take(item), !ownRow(item, event) else { continue }
            list.append(event)
        }
        heard(items)
        arrive(list)
    }

    package var onSender: (@MainActor (_ id: String, _ text: String, _ sender: MessageSender) -> Void)?

    private func heard(_ items: [StreamItem]) {
        guard let onSender else { return }
        for item in items {
            if let sender = item.from, case .userMessage(let text, _, let id?)? = item.e { onSender(id, text, sender) }
        }
    }

    private func ownRow(_ item: StreamItem, _ event: ChatEvent) -> Bool {
        guard item.by != nil else { return false }
        switch event {
        case .userMessage(_, _, let id?), .messageQueued(let id, _, _), .approvalWithdrawn(let id): return sentHere.contains(id)
        default: return false
        }
    }

    package func refused(_ message: String) {
        guard !closed else { return }
        emit([.notice(message, isError: true)])
    }

    private func show(_ list: [ChatEvent]) {
        let shownList = list.filter { event in
            guard case .requestUsage(let request) = event else { return true }
            count(request)
            return false
        }
        guard !shownList.isEmpty else { return }
        shown = true
        track(shownList)
        emit(shownList.map(boxed))
    }

    private func track(_ list: [ChatEvent]) {
        for event in list {
            switch event {
            case .turnStarted(let id, _, _): openTurn = id
            case .turnFinished, .exited, .replayed, .historyReplaced: openTurn = nil
            default: break
            }
        }
    }

    private func arrive(_ list: [ChatEvent]) {
        if catchingUp, !mirror, connection.marksLive { backlog += list } else { show(list) }
    }

    private func caughtUp() {
        catchingUp = false
        let list = backlog
        backlog = []
        past(list)
    }

    private func past(_ list: [ChatEvent]) {
        let running = chatId.flatMap { connection.chats[$0] }?.running == true
        var history = list[...]
        var live: ArraySlice<ChatEvent> = []
        if running, unfinished(from: openTurn, in: list) != nil {
            let from = list.lastIndex { if case .turnStarted = $0 { true } else { false } } ?? 0
            (history, live) = (list[..<from], list[from...])
        }
        var segment: [ChatEvent] = []
        func flush() {
            track(segment)
            let kept = segment.filter { event in
                guard case .requestUsage(let request) = event else { return true }
                count(request)
                return false
            }
            segment = []
            guard !kept.isEmpty else { return }
            shown = true
            emit([.replayed(kept.map(boxed))])
        }
        for event in history {
            switch event {
            case .replayed(let earlier):
                flush()
                segment = earlier
                flush()
            case .historyReplaced:
                flush()
                show([event])
            default: segment.append(event)
            }
        }
        if !running, let turn = unfinished(from: openTurn, in: segment) {
            segment.append(.turnFinished(turn, .interrupted, duration: nil))
        }
        let said = list.contains { BoxControls.says($0) }
        flush()
        if said { emit(boxSaid.events(BoxControls.Field.allCases.filter { inFlight[$0, default: 0] == 0 })) }
        show(Array(live))
    }

    private func unfinished(from open: TurnID?, in list: some Sequence<ChatEvent>) -> TurnID? {
        var open = open
        for event in list {
            switch event {
            case .turnStarted(let id, _, _): open = id
            case .turnFinished, .exited: open = nil
            default: break
            }
        }
        return open
    }

    private func count(_ request: RequestUsage) {
        guard let chatId else { return }
        askLogin()
        let model = request.model ?? ""
        let units = HostConnection.units(
            provider: provider.id, model: model, input: request.input, output: request.output, cacheRead: request.cacheRead,
            cacheWrite5m: request.cacheWrite5m, cacheWrite1h: request.cacheWrite1h)
        usage(
            ForwardedRequest(
                cli: provider.id, chat: connection.alias + "/" + chatId, request: request.id, time: request.at, model: model, agent: request.agent,
                units: units, title: [connection.chats[chatId]?.title, titleSaid, making.title].compactMap { $0 }.first { !$0.isEmpty },
                account: request.account))
    }

    private func askLogin() {
        let (connection, cli, login, whoIs) = (connection, provider.id, login, whoIs)
        guard connection.loginsAsked.insert(cli).inserted else { return }
        Task {
            if let email = await whoIs(connection, cli) { login(connection.alias, cli, email) }
        }
    }

    private func boxed(_ event: ChatEvent) -> ChatEvent {
        switch event {
        case .remoteControlUnavailable where !offers("setRemoteControl"):
            return .remoteControlUnavailable(Self.remoteOnBox)
        case .approvalRequested(let approval):
            let shown = alwaysRefused.map { approval.withoutAlwaysAllow(note: $0) } ?? approval
            asked[approval.id] = shown
            return .approvalRequested(shown)
        case .turnChanges(let turn, let changes) where localPath != nil:
            return .turnChanges(turn, changes.map { $0.at(localPath!) })
        case .fileChanged(let tool, let changes, let agent) where localPath != nil:
            return .fileChanged(toolId: tool, changes.map { $0.at(localPath!) }, agent: agent)
        default:
            return event
        }
    }

    static let remoteOnBox = "Not in a chat on a box"

    package var alwaysRefused: String? {
        if connection.control != .full { return LinkPolicy.boxAlwaysAllowFull }
        return connection.caps.contains(LinkPolicy.alwaysAllowCap) ? nil : LinkPolicy.boxAlwaysAllowOld
    }

    package func offers(_ call: String) -> Bool {
        connection.providers.first { $0.id == provider.id }?.calls?.contains(call) ?? false
    }

    package func meta(_ meta: ChatMeta?) {
        guard let meta, !closed else { return }
        onBoxRuns?(connection.caps.contains(LinkMessage.Client.boxRuns))
        onReportsHeld?((meta.reportsHeld ?? 0) > 0)
        if connection.layout?.active == true { onReminder?(meta.reminder) }
        kept(meta)
        guard !meta.title.isEmpty, meta.title != titleSaid else { return }
        titleSaid = meta.title
        onTitle?(meta.title)
    }

    private func kept(_ meta: ChatMeta) {
        controlsSaid(meta)
        guard let controls = meta.controls else { return }
        let point = controls.autoCompactAt
        if setting.autoCompact == 0, seen.autoCompact != .some(point) {
            seen.autoCompact = .some(point)
            onAutoCompact?(point)
        }
        let rev = controls.draftRev
        if setting.draft == 0, draftSoon == nil, draftRev != .some(rev) {
            let first = draftRev == nil
            draftRev = .some(rev)
            if !first, ownDraftRevs > 0 {
                ownDraftRevs -= 1
            } else if rev != nil {
                readDraft()
            } else if first {
                seen.draft = ""
                onDraft?("")
            }
        }
        let files = controls.draftFiles ?? []
        if settingFiles == 0, filesSoon == nil, seenFiles != files {
            seenFiles = files
            onDraftFiles?(files)
        }
        let tier = meta.arsenal.flatMap { $0 == "off" ? nil : $0 }
        let writer = meta.arsenalRev != nil
        if let rev = meta.arsenalRev { arsenalRev = rev }
        if setting.arsenal == 0, seen.arsenal != .some(tier) {
            let first = seen.arsenal == nil
            seen.arsenal = .some(tier)
            if !writer {
                if !first {
                    onArsenal?(tier)
                } else {
                    keptArsenal()
                    let mine = boxTier(arsenal())
                    if tier != mine, seen.arsenal != .some(mine) { sayArsenal(arsenal()) }
                }
            } else if first, let owed = unsaid {
                unsaid = nil
                sayArsenal(owed.tier, on: owed.rev)
            } else if tier != boxTier(arsenal()) {
                onArsenal?(tier)
            }
        }
        openerGen = meta.openerGen
        agentRules = meta.agentRules ?? []
        if setting.opener == 0, seen.opener != .some(meta.opener) {
            let first = seen.opener == nil
            seen.opener = .some(meta.opener)
            if first, !writer, meta.opener == nil, let mine = opener() ?? keptOpener() {
                sayOpener(mine)
                if opener() != mine { onOpener?(mine) }
            } else if meta.opener != opener() {
                onOpener?(meta.opener)
            }
        }
    }

    private func controlsSaid(_ meta: ChatMeta) {
        var now = BoxControls(meta)
        if !keepsPlanAllow { now.planAllow = nil }
        let fields = BoxControls.Field.allCases.filter { inFlight[$0, default: 0] == 0 && now.value($0) != nil && now.value($0) != boxSaid.value($0) }
        for field in fields { boxSaid.take(field, from: now) }
        emit(boxSaid.events(fields))
    }

    private func changing(_ field: BoxControls.Field, _ call: () async throws -> Void) async throws {
        inFlight[field, default: 0] += 1
        defer { inFlight[field, default: 1] -= 1 }
        do {
            try await call()
        } catch {
            if inFlight[field] == 1 { emit(boxSaid.events([field])) }
            throw error
        }
    }

    private func readDraft() {
        Task {
            guard let text = (try? await call(.draft))?.text, setting.draft == 0, draftSoon == nil else { return }
            seen.draft = text
            onDraft?(text)
        }
    }

    package func linked(_ up: Bool) {
        if up {
            seen.arsenal = nil
            catchingUp = true
        } else if catchingUp, !backlog.isEmpty {
            let list = backlog
            backlog = []
            past(list)
        }
    }

    private func emit(_ list: [ChatEvent]) {
        for event in list { continuation.yield(event) }
    }

    package var creating: Bool { chatId == nil && starting != nil }

    private func ready() async throws -> String {
        try await start()
        guard let chatId else { throw HostRefusal(message: "This chat isn't on \(NodeNames.name(connection.alias)) yet") }
        return chatId
    }

    @discardableResult
    private func call(_ command: ChatCommand, arsenal: String? = nil, note: String? = nil) async throws -> CallValue {
        let chatId = try await ready()
        let result = await connection.call(chatId, command, arsenal: arsenal, arsenalUntil: until(arsenal), note: note)
        guard result.ok else { throw HostRefusal(result, command: command, alias: connection.alias, modes: provider.modes) }
        return result.value ?? CallValue()
    }

    package func send(_ text: String, files: [Attachments.File], queued: String?, id: String?) async throws -> Bool {
        _ = try await ready()
        if let id { sentHere.insert(id) }
        if !connection.isOnline { linked(false) }
        var sent: [CallFile] = []
        for file in files { sent.append(try await upload(file)) }
        var words = text
        if text.utf8.count > Self.longText {
            sent.append(try await uploadText(text))
            words = ""
        }
        let note = self.note
        self.note = nil
        return try await call(.send(text: words, files: sent, queued: queued, id: id), arsenal: boxTier(arsenal()), note: note).bool ?? true
    }

    package func noteNextTurn(_ note: String) { self.note = note }

    private func upload(_ file: Attachments.File) async throws -> CallFile {
        if let path = BoxFileRef.path(file.url) { return CallFile(blob: "", name: file.name, kind: file.kind, path: path) }
        let url = file.url
        let read = await Task.detached(operation: { FileBytes.whole(url, cap: LinkUploads.maxSize) }).value
        let data: Data
        switch read {
        case .success(let bytes): data = bytes
        case .failure(.tooLarge): throw HostRefusal(message: "\(file.name) is over 12 MB, too large to send to \(NodeNames.name(connection.alias))")
        case .failure: throw HostRefusal(message: "\(file.name) couldn't be read")
        }
        if let held = seenFiles, case let sha = HostWire.sha256(data), held.contains(where: { $0.sha256 == sha }) {
            return CallFile(blob: DraftFile.ref(sha), name: file.name, kind: file.kind)
        }
        switch await connection.upload(data, name: file.name, mime: Self.mime(data)) {
        case .success(let blob): return CallFile(blob: blob, name: file.name, kind: file.kind)
        case .failure(let refusal): throw refusal
        }
    }

    static let longText = 60 * 1024

    private func uploadText(_ text: String) async throws -> CallFile {
        switch await connection.upload(Data(text.utf8), name: "message.txt", mime: "text/plain") {
        case .success(let blob): return CallFile(blob: blob, name: "message.txt", kind: .text)
        case .failure(let refusal): throw refusal
        }
    }

    static func mime(_ data: Data) -> String {
        switch LinkUploads.sniff(data) {
        case .image:
            let b = [UInt8](data.prefix(4))
            if b.starts(with: [0x89, 0x50]) { return "image/png" }
            if b.starts(with: [0xFF, 0xD8]) { return "image/jpeg" }
            if b.starts(with: Array("GIF8".utf8)) { return "image/gif" }
            return "image/webp"
        case .pdf: return "application/pdf"
        case .text: return "text/plain"
        case .other: return "application/octet-stream"
        }
    }

    package func interrupt() async { _ = try? await call(.interrupt) }

    package var followsUpThere: Bool { true }

    package func respond(to approvalID: String, _ decision: Decision) async {
        sentHere.insert(approvalID)
        do {
            try await call(.respond(approval: approvalID, decision: decision))
            asked[approvalID] = nil
        } catch {
            sentHere.remove(approvalID)
            var out: [ChatEvent] = [.notice("Couldn't answer: \(error)", isError: true)]
            if let card = asked[approvalID] { out.append(.approvalRequested(card)) }
            emit(out)
        }
    }

    package func setMode(_ id: String) async throws { try await changing(.mode) { try await call(.setMode(id)) } }
    package func setPlanMode(_ on: Bool) async { try? await changing(.plan) { try await call(.setPlanMode(on)) } }
    package func setModel(_ id: String) async throws { try await changing(.model) { try await call(.setModel(id)) } }

    package func setEffort(_ level: String) async {
        do {
            try await changing(.effort) { try await call(.setEffort(level)) }
        } catch {
            emit([.notice("Couldn't set the effort: \(error)", isError: true)])
        }
    }

    package func setFastMode(_ on: Bool) async throws { try await changing(.fast) { try await call(.setFastMode(on)) } }

    package var keepsPlanAllow: Bool { offers("setPlanAllow") }
    package var tellsAnnouncedName: Bool { false }

    package func keepPlanAllow(_ on: Bool) {
        Task {
            do {
                try await changing(.planAllow) { try await call(.setPlanAllow(on)) }
            } catch {
                emit([.notice("Couldn't set Allow commands in Plan: \(error)", isError: true)])
            }
        }
    }
    package func rename(_ title: String) async throws { try await call(.rename(title)) }
    package func stopAgent(_ id: String) async { _ = try? await call(.stopAgent(id)) }
    package func stopCommand(_ id: String) async throws { try await call(.stopCommand(id)) }
    package func backgroundCommand(_ id: String) async throws { try await call(.backgroundCommand(id)) }
    package func commandOutput(_ id: String) async -> String? { (try? await call(.commandOutput(id)))?.text }
    package func watchCommands(_ closely: Bool) async { _ = try? await call(.watchCommands(closely)) }
    package func agentHistory(_ id: String) async -> [ChatEvent] { (try? await call(.agentHistory(id)))?.events ?? [] }

    package func fork(message id: String?, text: String) async throws -> ForkStart {
        Self.start(try await call(.fork(message: id, text: text)))
    }

    package func forkAtEnd() async throws -> ForkStart { Self.start(try await call(.forkAtEnd)) }

    private static func start(_ value: CallValue) -> ForkStart {
        guard let from = value.forkFrom, let at = value.forkAt else { return .fresh }
        return .pending(ForkPoint(from: from, at: at))
    }

    package func rollback(message id: String?, text: String) async throws -> (events: [ChatEvent], more: Bool) {
        let value = try await call(.rollback(message: id, text: text))
        return (value.events ?? [], value.more ?? false)
    }

    package func restorePlan() async -> FileRestorePlan? { (try? await call(.restoreFiles(apply: false)))?.restore }
    package func restoreFiles() async -> FileRestorePlan? { (try? await call(.restoreFiles(apply: true)))?.restore }

    package func earlier() async -> (events: [ChatEvent], more: Bool)? { page(try? await call(.earlier(turns: nil))) }
    package func earlier(turns: Int) async -> (events: [ChatEvent], more: Bool)? { page(try? await call(.earlier(turns: turns))) }

    private func page(_ value: CallValue?) -> (events: [ChatEvent], more: Bool)? {
        guard let value, let events = value.events else { return nil }
        return (events, value.more ?? false)
    }

    package func earlierMessages() async -> [EarlierMessage] { (try? await call(.earlierMessages))?.messages ?? [] }

    package func history(before cursor: String?, turns: Int) async -> HistoryPage? {
        guard offers("history"), let value = try? await call(.history(before: cursor, turns: turns)), let events = value.events else { return nil }
        return HistoryPage(events: events, earlier: value.unloadEarlier)
    }

    package func unloadPoint(message id: String?, text: String) async -> UnloadPoint? {
        guard let value = try? await call(.unloadPoint(message: id, text: text)), let earlier = value.unloadEarlier else { return nil }
        return UnloadPoint(earlier: earlier, messages: value.messages ?? [])
    }

    package func unloaded(to earlier: String) {
        Task { _ = try? await call(.unloaded(to: earlier)) }
    }

    package func compact(instructions: String) async throws { try await call(.compact(instructions: instructions)) }

    package func keepAutoCompact(_ point: Int?) {
        guard offers("setAutoCompact"), seen.autoCompact != .some(point) else { return }
        seen.autoCompact = .some(point)
        setting.autoCompact += 1
        Task {
            _ = try? await call(.setAutoCompact(point))
            setting.autoCompact -= 1
        }
    }

    package func keepDraft(_ text: String) {
        guard offers("setDraft"), chatId != nil else { return }
        draftSoon?.cancel()
        draftSoon = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            draftSoon = nil
            guard seen.draft != text else { return }
            seen.draft = text
            setting.draft += 1
            if (try? await call(.setDraft(text)))?.bool == true, draftRev != nil { ownDraftRevs += 1 }
            setting.draft -= 1
        }
    }

    package func keepDraftFiles(_ pictures: [(file: DraftFile, url: URL)]) {
        guard offers("setDraftFiles"), chatId != nil else { return }
        filesSoon?.cancel()
        filesSoon = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            filesSoon = nil
            let files = pictures.map(\.file)
            guard seenFiles != files else { return }
            settingFiles += 1
            defer { settingFiles -= 1 }
            let held = Set((seenFiles ?? []).map(\.sha256))
            var said: [DraftFile] = []
            for picture in pictures {
                var file = picture.file
                if !held.contains(file.sha256) {
                    let url = picture.url
                    guard case .success(let data) = await Task.detached(operation: { FileBytes.whole(url, cap: DraftFile.sizeMax) }).value,
                        case .success(let blob) = await connection.upload(data, name: file.name, mime: file.mime)
                    else { return }
                    file.blob = blob
                }
                said.append(file)
            }
            let before = seenFiles
            seenFiles = files
            guard let value = try? await call(.setDraftFiles(said)) else {
                seenFiles = before
                return
            }
            if value.bool == true, draftRev != nil { ownDraftRevs += 1 }
        }
    }

    package func draftPicture(_ file: DraftFile) async -> Data? {
        guard let chatId, let data = await connection.download(chatId: chatId, ref: DraftFile.ref(file.sha256), most: DraftFile.sizeMax),
            HostWire.sha256(data) == file.sha256
        else { return nil }
        return data
    }

    package func sayArsenal(_ tier: String?) { sayArsenal(tier, on: nil) }

    private func sayArsenal(_ tier: String?, on rev: Int??) {
        guard offers("setArsenal"), let chatId else { return }
        let tier = boxTier(tier)
        let saw = rev ?? arsenalRev
        let before: String? = seen.arsenal ?? nil
        let lowers = (AgentTier(rawValue: tier ?? "off") ?? .off) < (AgentTier(rawValue: before ?? "off") ?? .off)
        seen.arsenal = .some(tier)
        setting.arsenal += 1
        Task {
            let result = await connection.call(chatId, .setArsenal(tier, until: until(tier), rev: saw), arsenal: nil, arsenalUntil: nil, note: nil, urgent: lowers)
            setting.arsenal -= 1
            if result.ok {
                unsaid = nil
            } else if result.code == .conflict {
                unsaid = nil
                seen.arsenal = nil
                if let meta = connection.chats[chatId] { self.meta(meta) }
            } else if !connection.isOnline {
                unsaid = (tier, saw)
                BoxStops.shared.raised(connection.alias, chat: chatId, on: tier != nil)
            } else if result.code == .busy {
                unsaid = (tier, saw)
            }
        }
    }

    private var arsenalRev: Int?
    private var openerGen: Int?
    package private(set) var agentRules: [LinkAgentRule] = []

    package func revokeAgentRule(_ rule: String) {
        Task {
            do {
                try await call(.revokeAgentRule(rule))
                agentRules.removeAll { $0.rule == rule }
            } catch {
                emit([.notice("Couldn't take back that rule: \(error)", isError: true)])
            }
        }
    }
    private var unsaid: (tier: String?, rev: Int?)?

    package func setFileGuard(_ on: Bool) async {
        guard offers("setOpener") else { return }
        if chatId == nil { guard starting != nil, (try? await start()) != nil else { return } }
        sayOpener(on ? opener() : nil)
    }

    private func sayOpener(_ opener: ArsenalOpener?) {
        guard offers("setOpener"), chatId != nil, seen.opener != .some(opener) else { return }
        seen.opener = .some(opener)
        setting.opener += 1
        Task {
            let kept = (try? await call(.setOpener(opener, saw: openerGen))) != nil
            setting.opener -= 1
            if !kept {
                seen.opener = nil
                if let chatId, let meta = connection.chats[chatId] { self.meta(meta) }
            }
        }
    }

    package func keepRow(_ text: String, id: String) async {
        sentHere.insert(id)
        _ = try? await call(.keepRow(text: text, id: id))
    }

    package func usage() async throws -> PlanReading {
        guard let reading = try await call(.usage).reading else { throw UsageUnavailable() }
        login(connection.alias, provider.id, reading.account.email)
        return reading
    }

    package func koreShares(for reading: PlanReading) async -> KoreShares? { await shares(reading, provider.id) }

    package func useReset(credit: String?, attempt: UUID) async throws -> PlanResetOutcome {
        guard let outcome = try await call(.useReset(credit: credit, attempt: attempt)).outcome else { throw UsageUnavailable() }
        return outcome
    }

    package func setRemoteControl(_ on: Bool) async throws { try await call(.setRemoteControl(on)) }

    package func relaunchAfterAccountChange() async -> Bool { true }

    package func relaunch(reason: String) async { _ = try? await call(.relaunch(reason: reason)) }

    package func listModels() async -> [ModelOption]? {
        if let models = (try? await call(.listModels))?.models, !models.isEmpty { return models }
        let kept = connection.models(provider.id)
        return kept.isEmpty ? nil : kept
    }

    package func close() async {
        guard !closed else { return }
        closed = true
        connection.unfollow(self)
        continuation.finish()
    }
}

package struct HostRefusal: LocalizedError, CustomStringConvertible {
    package let message: String

    package init(message: String) { self.message = message }

    init(_ result: LinkMessage.Result, alias: String) {
        message = Self.words(result.code, alias: alias) ?? result.message ?? "\(NodeNames.name(alias)) refused it"
    }

    init(_ result: ChatCallResult, command: ChatCommand, alias: String, modes: [ModeOption]) {
        switch (result.code, command) {
        case (.raiseMode?, .setMode(let id)):
            message = "\(NodeNames.name(alias)) doesn't allow \(modes.first { $0.id == id }?.label ?? id) from here"
        case (.command?, .send(let text, _, _, _)):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = String(trimmed.dropFirst().prefix { !$0.isWhitespace })
            message =
                trimmed.hasPrefix("!") ? "\(NodeNames.name(alias)) doesn't run ! lines from here"
                : trimmed.hasPrefix("/") ? "/\(name) isn't offered in this chat on \(NodeNames.name(alias))" : "\(NodeNames.name(alias)) doesn't take that here"
        case (.command?, .setRemoteControl): message = "Not in a chat on a box"
        default: message = Self.words(result.code, alias: alias) ?? result.message ?? "\(NodeNames.name(alias)) refused it"
        }
    }

    package var errorDescription: String? { message }
    package var description: String { message }

    static func words(_ code: ResultCode?, alias: String) -> String? {
        switch code {
        case .busy: "the chat on \(NodeNames.name(alias)) is busy"
        case .goneChat: "the chat is no longer on \(NodeNames.name(alias))"
        case .goneCard: "that was answered or withdrawn on \(NodeNames.name(alias))"
        case .goneFolder: "that folder isn't on \(NodeNames.name(alias))"
        case .goneBlob: "the file didn't reach \(NodeNames.name(alias))"
        case .raiseMode: "\(NodeNames.name(alias)) doesn't allow that mode from here"
        case .alwaysAllow: nil
        case .signIn: LinkPolicy.boxSignInLine
        case .deniedControl: "\(NodeNames.name(alias)) lets this Mac only watch"
        case .rateLimited: "too many at once; try again in a moment"
        case .staleCard: "the card changed on \(NodeNames.name(alias))"
        case .command: "\(NodeNames.name(alias)) doesn't take that here"
        case .tooLarge: "too large for \(NodeNames.name(alias))"
        default: nil
        }
    }
}

struct BoxControls: Equatable {
    enum Field: CaseIterable { case model, effort, mode, plan, fast, planAllow }

    var model: String?
    var effort: String?
    var mode: String?
    var plan: Bool?
    var fast: Bool?
    var planAllow: Bool?

    init() {}

    init(_ meta: ChatMeta) {
        model = meta.controls?.modelId
        effort = meta.controls?.effort
        mode = meta.mode.id
        plan = meta.mode.planOn
        fast = meta.controls?.fast
        planAllow = meta.controls?.planAllow
    }

    func value(_ field: Field) -> String? {
        switch field {
        case .model: model
        case .effort: effort
        case .mode: mode
        case .plan: plan.map { "\($0)" }
        case .fast: fast.map { "\($0)" }
        case .planAllow: planAllow.map { "\($0)" }
        }
    }

    mutating func take(_ field: Field, from other: BoxControls) {
        switch field {
        case .model: model = other.model
        case .effort: effort = other.effort
        case .mode: mode = other.mode
        case .plan: plan = other.plan
        case .fast: fast = other.fast
        case .planAllow: planAllow = other.planAllow
        }
    }

    func events(_ fields: [Field]) -> [ChatEvent] {
        var set = ControlsSet()
        var out: [ChatEvent] = []
        for field in fields {
            switch field {
            case .model: set.model = model
            case .effort: set.effort = effort
            case .planAllow: set.planAllow = planAllow
            case .mode: if let mode { out.append(.modeChanged(ModeChange(mode: mode, previous: nil, source: .session, at: Date()))) }
            case .plan: if let plan { out.append(.planModeChanged(PlanModeChange(on: plan, source: .session, at: Date()))) }
            case .fast: if let fast { out.append(.fastModeChanged(FastModeReport(on: fast, offered: nil))) }
            }
        }
        if set != ControlsSet() { out.insert(.controlsSet(set), at: 0) }
        return out
    }

    static func says(_ event: ChatEvent) -> Bool {
        switch event {
        case .controlsLoaded, .modeChanged, .planModeChanged, .fastModeChanged: true
        case .replayed(let events): events.contains(where: says)
        default: false
        }
    }
}
