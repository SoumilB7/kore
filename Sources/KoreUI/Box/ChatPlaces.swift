import AppKit
import Foundation
import HostClient
import KoreCore
import LinkProtocol
import Observation
import src

@MainActor @Observable
final class ChatPlaces {
    static let shared = ChatPlaces()
    private(set) var revision = 0
    @ObservationIgnored private(set) var store: MovedChats
    @ObservationIgnored private var owners: [String: Owner] = [:]
    @ObservationIgnored private var gens: [String: Int] = [:]
    @ObservationIgnored private var notes: [String: String] = [:]

    struct Owner: Equatable {
        var host: String
        var gen: Int
        var name: String?
        var moving: Bool
    }

    struct Replica: Equatable {
        var here: Bool
        var name: String
        var moving = false
        var mirror = false
        var away: Bool?
    }

    init(store: MovedChats = .shared) {
        self.store = store
        follow(store)
    }

    func use(_ store: MovedChats) {
        self.store = store
        follow(store)
        bump()
    }

    private func follow(_ store: MovedChats) {
        let before = store.changed
        store.changed = { [weak self] in
            before?()
            self?.bump()
        }
    }

    func bump() { revision &+= 1 }

    private static func key(_ alias: String, _ chatId: String) -> String { alias + "/" + chatId }

    func heard(_ alias: String, _ meta: ChatMeta) { heard(alias, meta.id, owner: meta.owner, moving: meta.moving == true) }

    func heard(_ alias: String, _ chatId: String, owner said: ChatOwner?, moving: Bool) {
        let key = Self.key(alias, chatId)
        let owner = said.map { Owner(host: $0.host, gen: $0.gen, name: $0.name, moving: moving) }
            ?? (moving ? Owner(host: ChatOwner.box, gen: gens[key] ?? 0, name: nil, moving: true) : nil)
        if let owner { gens[key] = max(gens[key] ?? 0, owner.gen) }
        guard owners[key] != owner else { return }
        owners[key] = owner
        bump()
    }

    func gen(_ alias: String, _ chatId: String) -> Int { gens[Self.key(alias, chatId)] ?? 0 }

    func noteGen(_ alias: String, _ chatId: String, _ gen: Int) { gens[Self.key(alias, chatId)] = gen }

    func replica(_ chat: Chat) -> Replica? {
        _ = revision
        guard let services = chat.services as? BoxChatServices, let id = services.chatId else { return nil }
        if services.mirror {
            return Replica(here: false, name: NodeNames.name(services.connection.alias), mirror: true, away: services.away ? services.connection.isOnline : nil)
        }
        return replica(alias: services.connection.alias, chatId: id, meta: services.connection.chats[id])
    }

    func replica(alias: String, chatId: String, meta: ChatMeta?) -> Replica? {
        _ = revision
        if store.boxChat(alias, chatId) != nil { return Replica(here: true, name: "this Mac") }
        let owner = owners[Self.key(alias, chatId)] ?? meta?.owner.map { Owner(host: $0.host, gen: $0.gen, name: $0.name, moving: meta?.moving == true) }
        guard let owner else { return nil }
        if owner.host == ChatOwner.box { return owner.moving ? Replica(here: false, name: "moving", moving: true) : nil }
        return Replica(here: false, name: owner.name ?? owner.host, moving: owner.moving)
    }

    func moved(_ chat: Chat) -> MovedChat? {
        _ = revision
        guard !(chat.services is BoxChatServices), let id = chat.status.sessionId else { return nil }
        return store.session(id)
    }

    func moved(alias: String, chatId: String) -> MovedChat? {
        _ = revision
        return store.boxChat(alias, chatId)
    }

    func leaveNote(_ alias: String, _ chatId: String, _ line: String) {
        let key = Self.key(alias, chatId)
        notes[key] = notes[key].map { $0 + " · " + line } ?? line
    }

    func takeNote(_ alias: String, _ chatId: String) -> String? { notes.removeValue(forKey: Self.key(alias, chatId)) }

    @ObservationIgnored private var contexts: [String: ContextUsage] = [:]
    func takeContext(_ alias: String, _ chatId: String) -> ContextUsage? { contexts.removeValue(forKey: Self.key(alias, chatId)) }

    func carried(
        alias: String, chatId: String, tier: String?, whole: Bool, notes lines: [String], context: ContextUsage? = nil, reminder: LinkReminder? = nil
    ) {
        let tier = tier.flatMap(ArsenalTier.init(rawValue:))
        let shown = Workspace.all.allObjects.lazy.filter { !$0.isClosed && $0.box?.alias == alias }
            .compactMap { $0.tabs.first { ($0.chat?.services as? BoxChatServices)?.chatId == chatId && $0.agent == nil }?.chat }.first
        if let chat = shown {
            if let context { chat.context.seedFork(context, filled: true) }
            for line in lines { chat.note(line) }
            Workspace.carryArsenal(tier, whole: whole, to: chat)
            if let reminder, chat.reminder == nil { Workspace.remind(chat, reminder) }
            return
        }
        if let reminder { BoxReminders.put(reminder.chatReminder, alias: alias, id: chatId) }
        for line in lines { leaveNote(alias, chatId, line) }
        if let context { contexts[Self.key(alias, chatId)] = context }
        guard tier != nil || whole else { return }
        let key = ArsenalMemory.key(box: alias, chat: chatId)
        if let tier, let why = Workspace.arsenalOff(tier, nil) {
            ArsenalMemory.keep(nil, under: key)
            return leaveNote(alias, chatId, "Arsenal \(tier.title) is off · \(why)")
        }
        ArsenalMemory.keep(tier, under: key)
    }
}

struct ChatLanding {
    var session: SessionSummary
    var alias: String
    var settings = ChatSettings()
    var whole = true
    var notes: [String] = []
}

extension Workspace {
    static var pendingLandings: [String: [ChatLanding]] = [:]
    static var resumeLanded: @MainActor (Chat, String) -> Bool = { chat, text in
        chat.cancelContinue()
        MacSides.resuming.insert(ObjectIdentifier(chat))
        defer { MacSides.resuming.remove(ObjectIdentifier(chat)) }
        return chat.sendContinuing(text)
    }
    static var resumeOnLand: [String: String] = [:]

    static func local(_ folder: URL) -> Workspace? {
        let paths = [folder.standardizedFileURL.path, AppModel.canonical(folder).standardizedFileURL.path]
        return all.allObjects.first { !$0.isClosed && $0.box == nil && paths.contains($0.folder.standardizedFileURL.path) }
    }

    static func localTab(session: String) -> (Workspace, ChatTab)? {
        for workspace in all.allObjects where !workspace.isClosed && workspace.box == nil {
            if let tab = workspace.tabs.first(where: { $0.agent == nil && $0.chat?.status.sessionId == session }) { return (workspace, tab) }
        }
        return nil
    }

    @discardableResult
    func land(_ landing: ChatLanding, after anchor: ChatTab? = nil) -> Chat? {
        var ceiling = landing.settings.modeCeiling
        if !landing.alias.isEmpty {
            let cli = Registry.provider(for: landing.session.agent)
            let known = landing.settings.mode.flatMap { mode in cli.modes.first { $0.id == mode } }
            let comes = known.map { LinkPolicy.cappedMode($0.id, provider: cli.id) } ?? cli.modes[0].id
            let level = max(cli.modes.first { $0.id == comes }?.level ?? 1, 1)
            ceiling = min(ceiling ?? .max, level)
        }
        if let ceiling { ModeCeilings.put(ceiling, for: landing.session.id) }
        open(landing.session, after: anchor)
        guard let chat = tabs.first(where: { $0.agent == nil && $0.chat?.status.sessionId == landing.session.id })?.chat else { return nil }
        let settings = landing.settings
        for setting in ChatSettings.Setting.allCases {
            switch setting {
            case .modelId:
                let models = ArsenalModels.seen[chat.provider.id] ?? []
                let fitted = CarriedControls.fitted(model: settings.modelId, effort: settings.effort, among: models, place: "on this Mac")
                chat.startOn(model: fitted.model, effort: fitted.effort, models: models)
                for line in fitted.notes { chat.note(line) }
            case .effort, .modeCeiling, .opener, .at, .changed:
                break
            case .context:
                if let reading = settings.contextReading { chat.context.seedFork(reading, filled: true) }
            case .mode:
                let known = settings.mode.flatMap { mode in chat.provider.modes.contains { $0.id == mode } ? mode : nil }
                let mode = known.map { landing.alias.isEmpty ? $0 : LinkPolicy.cappedMode($0, provider: chat.provider.id) } ?? chat.provider.modes[0].id
                if mode != chat.controls.mode { chat.setMode(mode, remember: false, raises: false) }
            case .fast:
                if let fast = settings.fast { chat.launchFastMode = fast }
            case .plan:
                if chat.provider.planToggle != nil, let plan = settings.plan, plan != chat.controls.planMode { chat.setPlanMode(plan) }
            case .planAllow:
                if let allow = settings.planAllow, allow != chat.controls.planAllow { chat.setPlanAllow(allow) }
            case .autoCompact:
                if let point = settings.point { chat.setAutoCompact(point) }
            case .draft:
                if let text = settings.draft, !text.isEmpty, chat.draft.isEmpty, chat.command == nil { chat.restoreDraft(text, commands: chat.controls.commands) }
            case .login:
                if let login = settings.login, login != LinkAccount.main { chat.note("\(login) isn't signed in on this Mac · on this Mac's login") }
            case .reminder:
                if let reminder = settings.reminder, chat.reminder == nil { Self.remind(chat, reminder) }
            case .arsenal:
                Self.carryArsenal(settings.arsenal.flatMap(ArsenalTier.init(rawValue:)), whole: landing.whole, to: chat)
            }
        }
        for line in landing.notes { chat.note(line) }
        chat.settingsChangedAt = nil
        if let text = Self.resumeOnLand.removeValue(forKey: landing.session.id), Self.resumeLanded(chat, text) { WindowFlipping.resumed(session: landing.session.id) }
        return chat
    }

    static func remind(_ chat: Chat, _ reminder: LinkReminder) {
        let kept = reminder.chatReminder
        chat.remind(at: kept.at, note: kept.note, by: kept.setBy)
    }

    static func carryArsenal(_ tier: ArsenalTier?, whole: Bool = true, to chat: Chat) {
        guard let brought = tier else {
            guard whole else { return }
            Arsenal.shared.turnOff(chat)
            ArsenalMemory.keep(nil, under: ArsenalMemory.key(chat))
            return
        }
        let tier = Arsenal.shared.carried(brought, to: chat)
        guard chat.arsenal != tier else { return }
        if let why = arsenalOff(tier, chat) {
            Arsenal.shared.turnOff(chat)
            ArsenalMemory.keep(nil, under: ArsenalMemory.key(chat))
            return chat.note("Arsenal \(tier.title) is off · \(why)")
        }
        Arsenal.shared.choose(tier, chat)
        if tier != brought { Arsenal.shared.deviceNotCarried(chat) }
    }

    static func arsenalOff(_ tier: ArsenalTier, _ chat: Chat?) -> String? {
        if !Arsenal.shared.allowed { return "chats can't use Arsenal here" }
        if !tier.built { return "not built" }
        if let chat, Arsenal.unavailable(chat) != nil { return "Codex needs Full access" }
        return nil
    }

    static func usable(_ model: String, among models: [ModelOption]) -> Bool {
        models.isEmpty || ArsenalModels.match(model, in: models) != nil
    }

    func landPending() {
        let key = folder.standardizedFileURL.path
        defer { landFlip() }
        guard let landings = Self.pendingLandings.removeValue(forKey: key) else { return }
        for landing in landings { land(landing) }
    }
}
