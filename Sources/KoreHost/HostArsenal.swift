import AgentTools
import Foundation
import KoreCore
import KoreModel
import LinkProtocol
import src

struct Refused: Error {
    let line: Data
    init(_ line: Data) { self.line = line }
    init(_ failure: ArsenalFailure) { line = failure.answer.result(id: "box") }
}

@MainActor
final class SendAnswer {
    var answered = false
    var patience: Task<Void, Never>?
}

@MainActor
final class HostArsenal {
    var commands: [String: RateLimiter] = [:]
    var sends: [String: RateLimiter] = [:]
    var news: [String: RateLimiter] = [:]
    var fetches: [String: RateLimiter] = [:]
    var serviceLimits = ServiceLimits()
    var serviceAsks: [String: HostServiceAsk] = [:]
    var serviceSerial = 0
    var serviceIgnored: Set<String> = []
    var made: [String: [String]] = [:]
    var inFlight: [String: Int] = [:]
    var waits: [Wait] = []
    var asks: [String: RateLimiter] = [:]
    var askWaits: [String: [(token: UUID, done: (Data) -> Void)]] = [:]
    var archiveAtEnd: Set<String> = []
    var opening: [String: Opening] = [:]
    var refusalsNoted: [String: Date] = [:]
    var chatIds: [UUID: String] = [:]

    struct Wait {
        let token = UUID()
        let caller: String
        let target: String
        let done: (Data) -> Void
    }
}

extension HostDaemon {
    static var boxName: String { String(ProcessInfo.processInfo.hostName.split(separator: ".").first ?? "box") }

    static func shownFolder(_ path: String) -> String { boxName + ":" + LinkProjection.homeRelative(path) }

    package func tier(_ hc: HostChat) -> AgentTier { hc.arsenal.flatMap(AgentTier.init(rawValue:)) ?? .off }

    enum CallOwner: Equatable { case here, both, mac }

    func owner(_ hc: HostChat, _ name: String, _ args: AgentTools.Object) -> CallOwner {
        let tier = tier(hc)
        let command = AgentTools.tool(name, box: true)?.command
        guard tier != .off else {
            let ownReminder = AgentCommand.atOff.contains { $0.name == command } && ArsenalRules.namesOwn(args)
            return ownReminder && remindersArmed ? .here : .mac
        }
        guard let command else { return .here }
        if ArsenalRules.refusal(tool: name, tier: tier, box: true) != nil { return .here }
        let chat = args["chat"] as? String
        func on(_ here: Bool) -> CallOwner { here ? .here : .mac }
        switch command {
        case AgentCommand.caps.name, AgentCommand.whoami.name: return .here
        case AgentCommand.chats.name: return .both
        case AgentCommand.cards.name: return chat == nil ? .both : on(resolvesHere(hc, chat))
        case AgentCommand.wait.name: return on(args["ask"] != nil ? askKeptHere(args["ask"]) : resolvesHere(hc, chat))
        case AgentCommand.send.name:
            if let folder = args["folder"] as? String { return on(historyFolder(folder, of: hc) != nil) }
            return on(resolvesHere(hc, chat) || tier < .device || closedHere(hc, chat))
        case AgentCommand.show.name, AgentCommand.read.name, AgentCommand.stop.name, AgentCommand.answer.name:
            return on(resolvesHere(hc, chat))
        case AgentCommand.close.name: return on(resolvesHere(hc, chat, byID: true))
        case AgentCommand.archive.name, AgentCommand.unarchive.name:
            return on(resolvesHere(hc, chat, byID: true) || tier < .device || closedHere(hc, chat))
        case _ where AgentTools.ownCommands.contains(command): return on(resolvesHere(hc, chat ?? "."))
        case AgentCommand.history.name: return on((args["folder"] as? String).map { historyFolder($0, of: hc) != nil } ?? true)
        case AgentCommand.new.name:
            if args["place"] as? String == "mac" { return .mac }
            if let folder = args["folder"] as? String { return on(tier < .device || historyFolder(folder, of: hc) != nil) }
            return .here
        case AgentCommand.open.name:
            return on((args["folder"] as? String).map { historyFolder($0, of: hc) != nil } ?? true || tier < .device)
        case AgentCommand.fork.name: return on(resolvesHere(hc, chat ?? ".") || tier < .device)
        case AgentCommand.closeWindow.name: return on((args["window"] as? String).map { windowHere($0, of: hc) } ?? true || tier < .device)
        case AgentCommand.fetch.name: return on(fetchesHere(args["path"] as? String))
        case AgentCommand.arrange.name: return on(layoutActive)
        case AgentCommand.remind.name, AgentCommand.unremind.name: return on(remindersArmed && resolvesHere(hc, chat ?? "."))
        case AgentCommand.reminders.name: return on(remindersArmed)
        case AgentCommand.ask.name: return on(asksHere(hc, chat))
        case AgentCommand.reply.name: return on(askKeptHere(args["ask"]))
        default: return .mac
        }
    }

    private func closedHere(_ hc: HostChat, _ ref: String?) -> Bool {
        guard let ref = ref?.trimmingCharacters(in: .whitespaces).lowercased(), !ref.isEmpty, ref != "." else { return false }
        return closedChats.contains { closed in
            inReach(closed, of: hc) && (ShortID.names(ref, closed.id) || closed.record.session.map { ShortID.names(ref, $0) } == true)
        }
    }

    func windowHere(_ ref: String, of hc: HostChat) -> Bool { !boxWindows(named: ref, of: hc).isEmpty }

    func resolvesHere(_ hc: HostChat, _ ref: String?, byID: Bool = false, in folder: String? = nil) -> Bool {
        guard let ref, !ref.isEmpty else { return true }
        let titled = readable(hc, in: folder).map { (id: $0.id, title: $0.title) }
        if byID {
            if case .none = AgentRefs.resolveID(ref, chats: titled) { return false }
            return true
        }
        if case .none = AgentRefs.resolve(ref, chats: titled, own: hc.id) { return false }
        return true
    }

    func arsenalCall(_ hc: HostChat, _ name: String, _ given: AgentTools.Object, req: String? = nil) async -> Data {
        let tier = tier(hc).rawValue
        let line = await arsenalLine(hc, name, given)
        journalTool(hc.id, name, by: "box", result: Self.code(line) ?? "ok", req: req, tier: tier)
        return line
    }

    func journalTool(_ chatId: String, _ tool: String, by: String, result: String, req: String? = nil, tier: String? = nil, device: String? = nil) {
        let command = AgentTools.tool(tool, box: true)?.command ?? "unknown"
        let known: Set<String> = ["ok", "no_tab", "no_answer", "not_connected", "caller_gone", "refused"]
        let result = known.contains(result) || AgentCode(rawValue: result) != nil ? result : "refused"
        if result != "ok" {
            let key = [chatId, command, by, result].joined(separator: " ")
            let now = Date()
            if let last = boxArsenal.refusalsNoted[key], now.timeIntervalSince(last) < 60 { return }
            boxArsenal.refusalsNoted = boxArsenal.refusalsNoted.filter { now.timeIntervalSince($0.value) < 60 }
            boxArsenal.refusalsNoted[key] = now
        }
        HostJournal.note("tool", ["req": req, "chat": chatId, "cmd": command, "by": by, "device": device.map { String($0.prefix(64)) }, "tier": tier, "result": result])
    }

    private func arsenalLine(_ hc: HostChat, _ name: String, _ given: AgentTools.Object) async -> Data {
        let tier = tier(hc)
        let own = remindersArmed && ArsenalRules.namesOwn(given)
        if let (code, text) = ArsenalRules.refusal(tool: name, tier: tier, box: true, folder: given["folder"] != nil, own: own) { return Self.failed(code, text) }
        guard let tool = AgentTools.tool(name, box: true) else { return Self.failed(.unknownCommand, ArsenalRules.message(.unknownCommand)) }
        guard boxArsenal.commands[hc.id, default: RateLimiter(limit: ArsenalRules.perMinute, per: 60)].take() else {
            return Self.failed(.rateLimited, ArsenalRules.message(.rateLimited))
        }
        let args = decoded(AgentTools.arguments(tool, given))
        return await run(hc, tool.command, args)
    }

    func decoded(_ args: AgentTools.Object) -> AgentArgs {
        (try? JSONSerialization.data(withJSONObject: args)).flatMap { try? JSONDecoder().decode(AgentArgs.self, from: $0) } ?? AgentArgs()
    }

    static func failed(_ code: AgentCode, _ message: String) -> Data {
        ArsenalRules.encode(AgentResult<AgentEmpty>(id: "box", ok: false, code: code, message: message))
    }

    static func ok(_ data: some Encodable & Sendable) -> Data { ArsenalRules.encode(AgentResult(id: "box", ok: true, data: data)) }

    private static func code(_ line: Data) -> String? {
        ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["code"] as? String
    }

    private func run(_ hc: HostChat, _ name: String, _ args: AgentArgs) async -> Data {
        switch ArsenalCommands.run(self, hc, name, args) {
        case .answer(let answer, _): answer.result(id: "box")
        case .own(let own): await runOwn(hc, own, name, args)
        }
    }

    private func runOwn(_ hc: HostChat, _ own: ArsenalOwnCommand, _ name: String, _ args: AgentArgs) async -> Data {
        switch own {
        case .fetch: return fetch(hc, args)
        case .history: return await historyList(hc, args)
        case .wait: return args.ask != nil ? await waitAsk(hc, args) : await wait(hc, args)
        case .new: return newChat(hc, args)
        case .send: return await send(hc, args)
        case .open: return await openPast(hc, args)
        case .fork: return await forkChat(hc, args)
        case .unarchive:
            guard let ref = args.chat?.trimmingCharacters(in: .whitespaces), !ref.isEmpty, ref.utf8.count <= 128 else {
                return Self.failed(.noChat, "Name the chat by its id, as kore history --archived lists it.")
            }
            return await archivePast(hc, ref, on: false)
        case .closeWindow: return closeWindow(hc, args)
        case .close: return close(hc, args)
        case .archive: return await archive(hc, args)
        case .arrange: return arrangeTabs(hc, args)
        case .ask: return askChat(hc, args)
        case .reply: return replyAsk(hc, args)
        case .remind, .unremind: return remind(hc, name, args)
        case .reminders: return reminderList(hc)
        case .follow, .unfollow, .showTab: return Self.failed(.unknownCommand, ArsenalRules.message(.unknownCommand))
        }
    }

    static func done(_ outcome: Result<String, ArsenalRefusal>, _ hc: HostChat) -> Data {
        switch outcome {
        case .success(let message): ok(AgentDone(chat: hc.id, message: message))
        case .failure(let refusal): failed(.refused, refusal.message)
        }
    }

    package func readable(_ hc: HostChat) -> [HostChat] {
        guard tier(hc) < .device else { return chats }
        return chats.filter { $0.record.folder == hc.record.folder || $0.arsenal != nil }
    }

    func readable(_ hc: HostChat, in folder: String?) -> [HostChat] {
        guard let folder else { return readable(hc) }
        return readable(hc).filter { Self.standard($0.record.folder) == Self.standard(folder) }
    }

    package func callerInfo(_ hc: HostChat) -> AgentCallerInfo {
        AgentCallerInfo(class: "chat", chat: hc.id, short: AgentRefs.short(hc.id), title: Self.title(hc.title), device: deviceId)
    }

    static func title(_ text: String) -> String { LinkProjection.capped(text, LinkProjection.inputCap).text }

    static func state(_ meta: ChatMeta) -> String {
        switch meta.state {
        case .needsYou: "needs-you"
        case .failed: "failed"
        case .stuck: "stuck"
        case .working: "working"
        case .idle, .unknown: "idle"
        }
    }

    func agentChat(_ hc: HostChat, own: String?) -> AgentChat {
        let meta = HostMeta.meta(hc)
        let mode = HostMeta.modeID(hc)
        return AgentChat(
            id: hc.id, short: AgentRefs.short(hc.id), title: Self.title(hc.title), provider: hc.provider.id, folder: Self.shownFolder(hc.record.folder),
            window: URL(fileURLWithPath: hc.record.folder).lastPathComponent, state: Self.state(meta), mode: mode,
            modeLabel: hc.provider.modes.first { $0.id == mode }?.label, planOn: meta.mode.planOn, model: meta.model, queued: meta.queued,
            cards: meta.cards.count, own: hc.id == own ? true : nil, alwaysAllowed: hc.chat?.alwaysAllowed == true ? true : nil,
            openedBy: hc.record.opener.flatMap { opener in chats.first { $0.id == opener.by }.map { AgentRefs.short($0.id) } },
            mine: own.map { hc.isHelper(of: $0) } == true ? true : nil, device: deviceId)
    }

    func agentWindows(_ hc: HostChat) -> [AgentWindow] {
        let shown = Set(readable(hc).map(\.id))
        return windows.map { window in
            let here = window.tabs.contains { $0.chatId == hc.id }
            let tabs = window.tabs.compactMap(\.chatId).filter { here || shown.contains($0) }.map(AgentRefs.short)
            let shownTab = window.shownOn == nil ? nil : window.tabs.first { $0.id == window.activeTabId }?.chatId.map(AgentRefs.short)
            return AgentWindow(
                name: Self.boxName + " · " + window.path, folder: Self.boxName + ":" + window.path, selected: shownTab.flatMap { tabs.contains($0) ? $0 : nil },
                tabs: tabs, groups: agentGroups(window) { here || shown.contains($0) }, other: nil, here: here ? true : nil, device: deviceId)
        }
    }

    func detail(_ hc: HostChat, own: String?) -> AgentChatDetail {
        let controls = HostMeta.controls(hc)
        hc.caughtUp()
        let context = controls.contextUsed.map { AgentChatDetail.Context(used: $0, window: controls.contextWindow, pct: controls.contextPct) }
        return AgentChatDetail(
            chat: agentChat(hc, own: own), session: hc.record.session, effort: controls.effort, context: context, rows: hc.entries.count,
            pending: agentCards(hc))
    }

    static let bodyCap = 4 * 1024

    func agentCards(_ hc: HostChat) -> [AgentCard] {
        HostMeta.cards(hc).map { card in
            AgentCard(
                chat: hc.id, chatShort: AgentRefs.short(hc.id), chatTitle: Self.title(hc.title), id: card.id, kind: card.kind.rawValue,
                title: Self.title(card.title), detail: card.detail.map { LinkProjection.capped($0, Self.bodyCap).text },
                body: card.body.map { LinkProjection.capped($0, Self.bodyCap).text },
                questions: card.questions?.prefix(16).map { q in
                    .init(text: LinkProjection.capped(q.text, Self.bodyCap).text, options: q.options.prefix(32).map { Self.title($0.label) })
                })
        }
    }

    static let textCap = 16 * 1024
    static let page = 20
    static let pageMax = 200

    static func row(_ e: LinkEntry, folder: URL) -> AgentRow {
        let text = LinkProjection.capped(e.text ?? "", textCap)
        let length = max(e.textLen, text.length)
        let tool = e.kind == .tool ? e.tool.map { t in
            AgentRow.Tool(
                name: t.name, summary: t.summary.map(title), path: t.path.map { LinkProjection.relative($0, to: folder) },
                input: t.input.map(title), result: t.result.map(LinkProjection.headAndTail))
        } : nil
        return AgentRow(
            id: e.id, kind: e.kind == .unknown ? "notice" : e.kind.rawValue, turn: e.turn, text: (e.text ?? "").isEmpty ? nil : text.text,
            textLen: text.cut || length > text.length ? length : nil, tool: tool, agent: e.agent?.name, done: e.done, error: e.isError ? true : nil,
            stopped: e.stopped ? true : nil)
    }

    static func rows(_ hc: HostChat, last: Int?, before: String?) -> AgentRows {
        hc.caughtUp()
        let entries = hc.entries
        let end = before.flatMap { id in entries.firstIndex { $0.id == id } } ?? entries.count
        let count = min(max(last ?? page, 1), pageMax)
        let start = max(0, end - count)
        let folder = URL(fileURLWithPath: hc.record.folder)
        return AgentRows(chat: hc.id, rows: entries[start..<end].map { row($0, folder: folder) }, more: start > 0)
    }

    func resolve(_ ref: String?, _ hc: HostChat, in folder: String? = nil) -> Result<HostChat, Refused> {
        ArsenalCommands.resolve(self, ref, hc, in: folder).mapError { Refused($0) }
    }

    func resolved(_ ref: String?, _ hc: HostChat, in folder: String? = nil, _ then: (HostChat) -> Data) -> Data {
        switch resolve(ref, hc, in: folder) {
        case .failure(let refused): refused.line
        case .success(let found): then(found)
        }
    }

    func rank(_ hc: HostChat) -> (id: String, unreviewed: Bool, always: Bool) {
        if let chat = hc.chat {
            let rank = chat.arsenalRank
            return (rank.id, rank.unreviewed, chat.alwaysAllowed)
        }
        return Self.keptRank(hc.record, provider: hc.provider)
    }

    static func keptRank(_ record: ChatRecord, provider: ProviderDescriptor) -> (id: String, unreviewed: Bool, always: Bool) {
        let mode = record.mode ?? provider.modes[0].id
        let planning = provider.planToggle != nil ? record.planMode == true : mode == "plan"
        let allow = record.planAllow ?? record.controls?.planAllow ?? false
        return (mode, planning && allow, record.alwaysAllowed == true)
    }

    func noFreer(_ chat: HostChat, than other: HostChat) -> Bool {
        let (mine, theirs) = (rank(chat), rank(other))
        guard !mine.always || theirs.always else { return false }
        return Chat.noFreer(mine.id, unreviewed: mine.unreviewed, than: theirs.id, unreviewed: theirs.unreviewed)
    }

    func drivable(_ target: HostChat, _ hc: HostChat, takesAway: Bool = false) -> Data? {
        guard case .failure(let failure) = ArsenalCommands.drivable(self, target, hc, takesAway: takesAway) else { return nil }
        return Self.failed(failure.code, failure.message)
    }

    func inReach(_ target: HostChat, of hc: HostChat) -> Bool {
        tier(hc) >= .drive || Self.standard(target.record.folder) == Self.standard(hc.record.folder)
    }

    func other(_ ref: String?, _ hc: HostChat, in folder: String? = nil, takesAway: Bool = false, _ then: (HostChat) -> Data) -> Data {
        switch ArsenalCommands.other(self, ref, hc, in: folder, takesAway: takesAway) {
        case .failure(let failure): Self.failed(failure.code, failure.message)
        case .success(let target): then(target)
        }
    }

    func changeable(_ ref: String?, _ hc: HostChat, takesAway: Bool = false, _ then: (HostChat) -> Data) -> Data {
        switch ArsenalCommands.changeable(self, ref, hc, takesAway: takesAway) {
        case .failure(let failure): Self.failed(failure.code, failure.message)
        case .success(let target): then(target)
        }
    }

    func callerName(_ hc: HostChat) -> String {
        let title = Self.title(hc.title).filter { !"“”\"\n\r".contains($0) }.prefix(60)
        return "“\(title)” · \(AgentRefs.short(hc.id))"
    }

    private func send(_ hc: HostChat, _ args: AgentArgs) async -> Data {
        var folder: String?
        if let named = args.folder {
            guard let path = historyFolder(named, of: hc) else { return Self.failed(.noWindow, Self.notConnected) }
            if Self.standard(path) != Self.standard(hc.record.folder), tier(hc) < .drive {
                return Self.failed(.noWindow, "Past chats can be read only for this chat's own folder: other folders need Workspace.")
            }
            folder = path
        }
        if let ref = args.chat, !ref.trimmingCharacters(in: .whitespaces).isEmpty, ref.trimmingCharacters(in: .whitespaces) != ".",
            case .none = AgentRefs.resolve(ref, chats: readable(hc, in: folder).map { (id: $0.id, title: $0.title) }, own: hc.id)
        {
            return await wake(ref, hc, args, in: folder)
        }
        var picked: HostChat?
        let line = resolved(args.chat, hc, in: folder) { target in
            picked = target
            return Data()
        }
        guard let target = picked else { return line }
        return await sendOpen(target, hc, args.text, when: args.when, report: args.report)
    }

    func sendOpen(_ target: HostChat, _ hc: HostChat, _ text: String?, when: String?, report: Bool? = nil) async -> Data {
        guard target !== hc else { return Self.failed(.refused, "Not this chat: it's the one asking.") }
        if let refused = drivable(target, hc) { return refused }
        if let held = Self.held(target) { return Self.failed(.refused, held.message) }
        guard let text, text.utf8.count <= ArsenalRules.textMax else {
            return Self.failed(.invalid, "Say the message, \(ArsenalRules.textMax / 1024) KiB at most.")
        }
        if let free = boxArsenal.sends[hc.id, default: RateLimiter(limit: ArsenalRules.sendsPerMinute, per: 60)].nextFree() {
            return Self.failed(.limit, "\(ArsenalRules.sendsPerMinute) messages a minute at most: " + ArsenalRules.freesUp(free))
        }
        guard let chat = live(target) else { return Self.failed(.refused, "Too many CLIs are running on this box.") }
        let how = SendWhen.of(when, else: .queue)
        let queued = chat.status.isRunning
        let holds = how == .queue && !chat.queueGoesNow
        let short = AgentRefs.short(target.id)
        let said = target.isHelper(of: hc.id) ? HelperRule.applied(text) : text
        return await withCheckedContinuation { (done: CheckedContinuation<Data, Never>) in
            let once = SendAnswer()
            let answer: @MainActor (Data) -> Void = { line in
                guard !once.answered else { return }
                once.answered = true
                once.patience?.cancel()
                done.resume(returning: line)
            }
            let outcome = chat.arsenalSend(said, from: callerName(hc), sender: callerSender(hc), reportTo: report == false ? nil : hc.chat?.id, when: how) { taken in
                switch taken {
                case .success:
                    let message = holds ? Chat.heldLine : queued ? "Sent into its running turn: its CLI takes it as that turn allows." : "Sent."
                    answer(Self.ok(AgentDone(chat: target.id, message: message)))
                case .failure(let error):
                    answer(Self.failed(.refused, "Not sent: \(chat.provider.name) couldn't take it (\(Chat.reason(error)))."))
                }
            }
            switch outcome {
            case .failure(let refusal):
                answer(Self.failed(.refused, refusal.message))
            case .success:
                _ = boxArsenal.sends[hc.id, default: RateLimiter(limit: ArsenalRules.sendsPerMinute, per: 60)].take()
                armIdle(target)
                broadcast(chats: [target])
                guard !once.answered else { return }
                once.patience = Task { @MainActor in
                    try? await Task.sleep(for: Self.wakePatience)
                    guard !Task.isCancelled else { return }
                    answer(Self.ok(AgentDone(chat: target.id, message: "Its CLI is still starting: the message goes once it has (kore log \(short) shows it).")))
                }
            }
        }
    }

    package static var wakePatience: Duration = .seconds(40)

    func callerSender(_ hc: HostChat) -> MessageSender? {
        guard var sender = hc.chat?.asSender else { return nil }
        sender.name = Chat.senderName(Self.title(hc.title))
        return sender
    }

    func roomForNew(_ hc: HostChat) -> Data? {
        let open = Set(chats.map(\.id))
        let mine = (boxArsenal.made[hc.id] ?? []).filter(open.contains)
        boxArsenal.made[hc.id] = mine
        guard mine.count < ArsenalRules.madeOpen else { return Self.failed(.limit, "\(ArsenalRules.madeOpen) chats this one opened are open: close one first.") }
        if let free = boxArsenal.news[hc.id, default: RateLimiter(limit: ArsenalRules.newPerHour, per: 3600)].nextFree() {
            return Self.failed(.limit, "\(ArsenalRules.newPerHour) new chats an hour at most: " + ArsenalRules.freesUp(free))
        }
        return nil
    }

    private func newChat(_ hc: HostChat, _ args: AgentArgs) -> Data {
        switch args.place {
        case nil, "box": break
        case "mac": return Self.failed(.noWindow, Self.notConnected)
        default: return Self.failed(.invalid, "place is box or mac.")
        }
        var folder = hc.record.folder
        if let named = args.folder {
            let has = tier(hc)
            guard has >= .device else { return Self.failed(.tier, AgentTools.folderTierLine(has: has.rawValue)) }
            guard args.place == nil else { return Self.failed(.invalid, "Give folder or place, not both.") }
            guard let served = historyFolder(named, of: hc) else { return Self.failed(.noWindow, Self.notConnected) }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: served, isDirectory: &isDir), isDir.boolValue else {
                return Self.failed(.noWindow, "\(named) isn't a folder on this box.")
            }
            folder = served
        }
        if let refused = roomForNew(hc) { return refused }
        if let text = args.text, text.utf8.count > ArsenalRules.textMax {
            return Self.failed(.invalid, "A message can be \(ArsenalRules.textMax / 1024) KiB at most.")
        }
        guard let provider = Registry.provider(args.provider ?? hc.provider.id) else { return Self.failed(.refused, "Kore runs claude or codex.") }
        let rank = rank(hc)
        let cap = { (mode: String) in
            Chat.noFreer(mode, unreviewed: false, than: rank.id, unreviewed: rank.unreviewed) && LinkPolicy.cappedMode(mode, provider: provider.id) == mode
        }
        let modes = provider.modes.filter { $0.listed || $0.id == CodexModes.readOnly }
        let named = { (option: ModeOption, name: String) in option.id.lowercased() == name.lowercased() || option.label.lowercased() == name.lowercased() }
        var wanted: ModeOption?
        var plan = false
        if let mode = args.mode {
            if let toggle = provider.planToggle, named(toggle, mode) {
                plan = true
            } else {
                guard let found = modes.first(where: { named($0, mode) }) else {
                    return Self.failed(.refused, "\(provider.name)'s modes: " + (modes + [provider.planToggle].compactMap { $0 }).map(\.id).joined(separator: ", "))
                }
                guard cap(found.id) else { return Self.failed(.refused, "Only you can start a chat above your own mode.") }
                wanted = found
            }
        }
        let capped = modes.filter { cap($0.id) }
        guard !capped.isEmpty else {
            let label = hc.chat?.controls.activeMode.label ?? hc.provider.modes.first { $0.id == rank.id }?.label ?? rank.id
            return Self.failed(.refused, "Only you can open a \(provider.name) chat from this one: its lowest mode does more on its own than \(label).")
        }
        var launch: String?
        if let model = args.model {
            let known = clis.first { $0.provider == provider.id }?.models.map {
                ModelOption(id: $0.id, name: $0.name, resolved: $0.id, efforts: $0.efforts)
            } ?? []
            guard !known.isEmpty else { return Self.failed(.refused, "\(provider.name) here hasn't listed its models yet: open it without a model.") }
            switch ArsenalModels.find(model, in: known, cli: provider.name) {
            case .success(let option): launch = option.id
            case .failure(let refusal): return Self.failed(.refused, refusal.message)
            }
        }
        let usual = provider.modes.first?.id ?? ""
        if wanted == nil, !cap(usual) { wanted = capped.max { Chat.modeLevel($0.id) < Chat.modeLevel($1.id) } }
        let opener = ArsenalOpener(by: hc.id, turn: hc.chat?.arsenalTurn)
        let origins = [hc.id] + hc.arsenalOrigins.filter { $0 != hc.id }
        let most = capped.max { Chat.modeLevel($0.id) < Chat.modeLevel($1.id) }?.id
        let shape: (inout ChatRecord) -> Void = { record in
            record.opener = opener
            record.origins = Array(origins.prefix(HostChat.originsKept))
            record.modeMost = most
            record.arsenalByBox = true
        }
        if let held = sides?.refusal(Self.standard(folder)) { return Self.failed(.refused, held.message) }
        guard let made = newChat(folder: folder, provider: provider.id, modelId: launch, mode: wanted?.id, shape: shape) else {
            return Self.failed(.refused, "Kore couldn't open a chat.")
        }
        _ = boxArsenal.news[hc.id, default: RateLimiter(limit: ArsenalRules.newPerHour, per: 3600)].take()
        boxArsenal.made[hc.id, default: []].append(made.id)
        made.arsenalOrigins = [hc.id] + hc.arsenalOrigins.filter { $0 != hc.id }
        made.setOpener(ArsenalOpener(by: hc.id, turn: hc.chat?.arsenalTurn))
        var message = "Opened a \(provider.name) chat" + (args.folder == nil ? "." : " in \(URL(fileURLWithPath: folder).lastPathComponent).")
        if plan || !(args.text ?? "").isEmpty {
            if let chat = live(made) {
                if plan { chat.setPlanMode(true) }
                if let text = args.text, !text.isEmpty {
                    switch chat.arsenalSend(
                        made.isHelper(of: hc.id) ? HelperRule.applied(text) : text, from: callerName(hc), sender: callerSender(hc),
                        reportTo: args.report == false ? nil : hc.chat?.id)
                    {
                    case .success: message += " Sent."
                    case .failure(let refusal): message += " " + refusal.message
                    }
                }
                armIdle(made)
                broadcast(chats: [made])
            } else if !(args.text ?? "").isEmpty {
                message += " Too many CLIs are running on this box."
            }
        }
        message += arsenalPlaced(made, opened: true, args, by: hc)
        return Self.ok(AgentDone(chat: made.id, message: message, short: AgentRefs.short(made.id)))
    }

    private func close(_ hc: HostChat, _ args: AgentArgs) -> Data {
        guard let ref = args.chat, !ref.isEmpty, ref.utf8.count <= 128 else {
            return Self.failed(.noChat, "Name the chat by its short id (kore ls) or its full id.")
        }
        let shown = Dictionary(readable(hc).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let named = { (ids: [String]) in ids.compactMap { shown[$0] }.map { "\(AgentRefs.short($0.id)) “\(Self.title($0.title))”" }.joined(separator: ", ") }
        let target: HostChat
        switch AgentRefs.resolveID(ref, chats: shown.values.map { (id: $0.id, title: $0.title) }) {
        case .chat(let found):
            guard let found = shown[found] else { return Self.failed(.noChat, "That chat isn't open in Kore.") }
            target = found
        case .itself: return Self.failed(.refused, "A chat never closes itself.")
        case .none: return Self.failed(.noChat, "No open chat has the id \u{201C}\(ref)\u{201D}.")
        case .byTitle(let ids): return Self.failed(.ambiguous, "Close takes an id, never a title: " + named(ids))
        case .ambiguous(let ids): return Self.failed(.ambiguous, "Several chats have that short id: give the full one. " + named(ids))
        }
        guard target !== hc else { return Self.failed(.refused, "A chat never closes itself.") }
        if let refused = drivable(target, hc, takesAway: true) { return refused }
        var hold = Self.closeHold(target)
        hold.lastTab = lastTab(target, by: hc)
        if let refusal = hold.refusal { return Self.failed(.refused, refusal) }
        let title = target.title
        close(target)
        return Self.ok(AgentDone(chat: target.id, message: "Closed “\(title)”. kore open \(AgentRefs.short(target.id)) brings it back.", short: AgentRefs.short(target.id)))
    }

    private func archive(_ hc: HostChat, _ args: AgentArgs) async -> Data {
        guard let ref = args.chat?.trimmingCharacters(in: .whitespaces), !ref.isEmpty, ref.utf8.count <= 128 else {
            return Self.failed(.noChat, "Name the chat by its id: its short id (kore ls), its full id, or a past chat's (kore history).")
        }
        let shown = Dictionary(readable(hc).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let named = { (ids: [String]) in ids.compactMap { shown[$0] }.map { "\(AgentRefs.short($0.id)) “\(Self.title($0.title))”" }.joined(separator: ", ") }
        var found: HostChat?
        switch AgentRefs.resolveID(ref, chats: shown.values.map { (id: $0.id, title: $0.title) }) {
        case .itself: found = hc
        case .chat(let id): found = shown[id]
        case .byTitle(let ids): return Self.failed(.ambiguous, "Archive takes an id, never a title: " + named(ids))
        case .ambiguous(let ids): return Self.failed(.ambiguous, "Several chats have that short id: give the full one. " + named(ids))
        case .none: break
        }
        guard let target = found else { return await archivePast(hc, ref, on: true) }
        let opened = target === hc ? hc.isHelper : target.isHelper(of: hc.id)
        if !opened, !inReach(target, of: hc) {
            return Self.failed(.tier, AgentTools.otherWindowLine(has: tier(hc).rawValue))
        }
        if target !== hc, !opened, !noFreer(target, than: hc) { return Self.failed(.notOwn, Chat.freerLine(always: rank(target).always && !rank(hc).always)) }
        if target === hc {
            boxArsenal.archiveAtEnd.insert(hc.id)
            hc.keepArchiveAtEnd(true)
            return Self.ok(AgentDone(chat: hc.id, message: Chat.archiveAtEndLine, short: AgentRefs.short(hc.id)))
        }
        if let refusal = archiveHold(target, by: hc) { return Self.failed(.refused, refusal) }
        let title = target.title
        close(target)
        target.setArchived(true)
        return Self.ok(AgentDone(chat: target.id, message: Chat.archivedLine(title, short: AgentRefs.short(target.id)), short: AgentRefs.short(target.id)))
    }

    func archiveHold(_ target: HostChat, by asker: HostChat) -> String? {
        var hold = Self.closeHold(target)
        hold.lastTab = lastTab(target, by: asker)
        return hold.refusal
    }

    func lastTab(_ target: HostChat, by asker: HostChat) -> Bool {
        guard !chats.contains(where: { $0 !== target && $0.record.folder == target.record.folder }) else { return false }
        return !(asker === target ? target.isHelper : target.isHelper(of: asker.id))
    }

    func archiveAtTurnEnd(_ hc: HostChat, _ event: ChatEvent) {
        guard case .turnFinished = event, !ChatEngine.isReplay(event), (hc.chat?.queuedCount ?? 0) == 0, boxArsenal.archiveAtEnd.remove(hc.id) != nil else { return }
        hc.keepArchiveAtEnd(false)
        Task { @MainActor [weak self, weak hc] in
            guard let self, let hc, self.chats.contains(where: { $0 === hc }) else { return }
            if let refusal = self.archiveHold(hc, by: hc) {
                hc.chat?.note("Not archived: " + refusal)
                return
            }
            self.close(hc)
            hc.setArchived(true)
        }
    }

    func historyFolder(_ folder: String, of hc: HostChat) -> String? {
        let own = hc.record.folder
        if folder == "." || folder == Self.shownFolder(own) { return own }
        var path = folder
        if let colon = folder.firstIndex(of: ":"), folder[..<colon] == Self.boxName { path = String(folder[folder.index(after: colon)...]) }
        if path.hasPrefix("~") { path = (path as NSString).expandingTildeInPath }
        if !path.hasPrefix("/") { path = URL(fileURLWithPath: own).appendingPathComponent(path).path }
        let standard = Self.standard(path)
        return config.folders.first { Self.standard($0) == standard }
    }

    static let historyPage = 50

    private func historyList(_ hc: HostChat, _ args: AgentArgs) async -> Data {
        var folder = hc.record.folder
        if let named = args.folder {
            guard let found = historyFolder(named, of: hc) else { return Self.failed(.noWindow, "No Kore window has that folder open.") }
            if Self.standard(found) != Self.standard(folder) {
                guard tier(hc) >= .drive else {
                    return Self.failed(.noWindow, "Past chats can be read only for this chat's own folder: other folders need Workspace.")
                }
                folder = found
            }
        }
        let words = (args.query ?? "").lowercased().split(separator: " ")
        let all = await history(windowId: Self.windowID(folder), query: nil, archived: args.archived ?? false)
        let rows = all.filter { session in words.allSatisfy { session.title.lowercased().contains($0) } }
        let start = min(max(args.offset ?? 0, 0), rows.count)
        let page = rows[start..<min(start + Self.historyPage, rows.count)]
        let format = ISO8601DateFormatter()
        let ids = all.map(\.id)
        return Self.ok(AgentHistory(
            folder: Self.shownFolder(folder),
            sessions: page.map {
                AgentSession(
                    id: $0.id, provider: $0.provider, title: Self.title($0.title),
                    updated: format.string(from: Date(timeIntervalSince1970: Double($0.updatedAt) / 1000)), archived: $0.archived, open: $0.open,
                    short: AgentRefs.short($0.id, among: ids))
            }, more: start + Self.historyPage < rows.count))
    }

    private func wait(_ hc: HostChat, _ args: AgentArgs) async -> Data {
        switch resolve(args.chat, hc) {
        case .failure(let refused): return refused.line
        case .success(let target):
            guard target !== hc else { return Self.failed(.refused, "Not this chat: its turn is the one asking.") }
            guard Self.state(HostMeta.meta(target)) == "working" else { return waited(target, timedOut: false) }
            guard !boxArsenal.waits.contains(where: { $0.caller == hc.id && $0.target == target.id }) else {
                return Self.failed(.refused, "Already waiting on that chat.")
            }
            let seconds = min(max(args.timeout ?? ArsenalRules.waitMax, 1), ArsenalRules.waitMax)
            return await withCheckedContinuation { (done: CheckedContinuation<Data, Never>) in
                let wait = HostArsenal.Wait(caller: hc.id, target: target.id) { done.resume(returning: $0) }
                boxArsenal.waits.append(wait)
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, let at = self.boxArsenal.waits.firstIndex(where: { $0.token == wait.token }) else { return }
                        self.boxArsenal.waits.remove(at: at)
                        wait.done(self.chat(target.id).map { self.waited($0, timedOut: true) } ?? Self.failed(.noChat, "That chat closed."))
                    }
                }
            }
        }
    }

    private func waited(_ hc: HostChat, timedOut: Bool) -> Data {
        hc.caughtUp()
        let meta = HostMeta.meta(hc)
        let answer = hc.entries.last { $0.kind == .answer }.flatMap { Self.row($0, folder: URL(fileURLWithPath: hc.record.folder)).text }
        return Self.ok(AgentWaited(chat: hc.id, state: Self.state(meta), answer: answer, cards: meta.cards.count, timedOut: timedOut))
    }

    func arsenalNoted(_ hc: HostChat) {
        if askLedger.asks.contains(where: { $0.open && !$0.delivered }) { deliverAsks() }
        guard boxArsenal.waits.contains(where: { $0.target == hc.id }) else { return }
        let open = chats.contains { $0 === hc }
        guard !open || Self.state(HostMeta.meta(hc)) != "working" else { return }
        let ended = boxArsenal.waits.filter { $0.target == hc.id }
        boxArsenal.waits.removeAll { $0.target == hc.id }
        for wait in ended { wait.done(open ? waited(hc, timedOut: false) : Self.failed(.noChat, "That chat closed.")) }
    }
}
