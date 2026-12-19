import Foundation
import src

package struct ChatOwner: Codable, Sendable, Equatable {
    package var host: String
    package var gen: Int
    package var since: Int64
    package var name: String?
    package var mirrored: Int?
    package var followed: Bool?
    package var move: String?

    package init(host: String, gen: Int, since: Int64, name: String? = nil, mirrored: Int? = nil, followed: Bool? = nil) {
        self.host = host
        self.gen = gen
        self.since = since
        self.name = name
        self.mirrored = mirrored
        self.followed = followed
    }

    package static let box = "box"
    package var onBox: Bool { host == Self.box }
}

package enum MovePhase: String, Sendable {
    case prepare, commit, abort
}

package enum SidePhase: String, Sendable {
    case get, prepare, commit, abort
}

package struct WindowSide: Codable, Sendable, Equatable {
    package static let box = "box"
    package static let cap = "side"
    package var host: String
    package var name: String?
    package var gen: Int
    package var op: String?
    package var pending: Pending?

    package struct Pending: Codable, Sendable, Equatable {
        package var op: String
        package var to: String
        package var name: String?
        package var at: Int64
        package var interrupted: [String]?
        package var by: String?
        package var stopped: Bool?
        package var asked: [String]?

        package init(op: String, to: String, name: String? = nil, at: Int64, interrupted: [String]? = nil, by: String? = nil) {
            (self.op, self.to, self.name, self.at, self.interrupted, self.by) = (op, to, name, at, interrupted, by)
        }
    }

    package init(host: String = WindowSide.box, name: String? = nil, gen: Int = 0, op: String? = nil, pending: Pending? = nil) {
        (self.host, self.name, self.gen, self.op, self.pending) = (host, name, gen, op, pending)
    }

    package var onBox: Bool { host == Self.box }
}

package struct MoveInfo: Codable, Sendable, Equatable {
    package var moveId: String
    package var chatId: String?
    package var provider: String
    package var sessionId: String
    package var folders: [String]
    package var root: String
    package var files: [String]
    package var gen: Int
    package var title: String?
    package var modelId: String?
    package var effort: String?
    package var mode: String?
    package var cli: String?
    package var fastForward: Bool?
    package var bytes: Int64?
    package var digests: [String: String]?
    package var settings: ChatSettings?
    package var rollbackAt: String?

    package init(
        moveId: String, chatId: String? = nil, provider: String, sessionId: String, folders: [String], root: String, files: [String], gen: Int,
        title: String? = nil, modelId: String? = nil, effort: String? = nil, mode: String? = nil, cli: String? = nil, fastForward: Bool? = nil
    ) {
        self.moveId = moveId
        self.chatId = chatId
        self.provider = provider
        self.sessionId = sessionId
        self.folders = folders
        self.root = root
        self.files = files
        self.gen = gen
        self.title = title
        self.modelId = modelId
        self.effort = effort
        self.mode = mode
        self.cli = cli
        self.fastForward = fastForward
    }
}

package struct MoveResult: Codable, Sendable, Equatable {
    package var t = "result"
    package var id: String
    package var ok: Bool
    package var code: ResultCode?
    package var message: String?
    package var chatId: String?
    package var owner: ChatOwner?
    package var move: MoveInfo?
    package var settled: Bool?
    package var pending: Int?
    package var watching: Bool?
    package var mirrored: Int?
    package var settings: ChatSettings?
    package var side: WindowSide?
    package var chats: [String]?
    package var free: Int64?
    package var sessionBytes: Int64?
    package var stateFree: Int64?

    package init(
        id: String, ok: Bool, code: ResultCode? = nil, message: String? = nil, chatId: String? = nil, owner: ChatOwner? = nil, move: MoveInfo? = nil,
        settled: Bool? = nil, pending: Int? = nil, watching: Bool? = nil, mirrored: Int? = nil, settings: ChatSettings? = nil
    ) {
        self.settings = settings
        self.id = id
        self.ok = ok
        self.code = code
        self.message = message
        self.chatId = chatId
        self.owner = owner
        self.move = move
        self.settled = settled
        self.pending = pending
        self.watching = watching
        self.mirrored = mirrored
    }

    package static func refused(_ id: String, _ code: ResultCode, _ message: String) -> MoveResult {
        MoveResult(id: id, ok: false, code: code, message: message)
    }
}

package struct ChatSettings: Codable, Sendable, Equatable {
    package var modelId: String?
    package var effort: String?
    package var mode: String?
    package var fast: Bool?
    package var plan: Bool?
    package var planAllow: Bool?
    package var autoCompact: Int?
    package var login: String?
    package var arsenal: String?
    package var draft: String?
    package var at: Int64?
    package var changed: Bool?
    package var modeCeiling: Int?
    package var opener: ArsenalOpener?
    package var contextUsed: Int?
    package var contextWindow: Int?
    package var reminder: LinkReminder?

    package init(
        modelId: String? = nil, effort: String? = nil, mode: String? = nil, fast: Bool? = nil, plan: Bool? = nil, planAllow: Bool? = nil,
        autoCompact: Int? = nil, login: String? = nil, arsenal: String? = nil, draft: String? = nil, at: Int64? = nil,
        changed: Bool? = nil, modeCeiling: Int? = nil, opener: ArsenalOpener? = nil, contextUsed: Int? = nil, contextWindow: Int? = nil, reminder: LinkReminder? = nil
    ) {
        self.modelId = modelId
        self.effort = effort
        self.mode = mode
        self.fast = fast
        self.plan = plan
        self.planAllow = planAllow
        self.autoCompact = autoCompact
        self.login = login
        self.arsenal = arsenal
        self.draft = draft
        self.at = at
        self.changed = changed
        self.modeCeiling = modeCeiling
        self.opener = opener
        self.contextUsed = contextUsed
        self.contextWindow = contextWindow
        self.reminder = reminder
    }

    package enum Setting: CaseIterable, Sendable {
        case modelId, effort, context, modeCeiling, mode, fast, plan, planAllow, autoCompact, opener, draft, login, reminder, arsenal, at, changed
    }

    package init(each fill: (Setting, inout ChatSettings) -> Void) {
        self.init()
        for setting in Setting.allCases { fill(setting, &self) }
    }

    package func has(_ setting: Setting) -> Bool {
        switch setting {
        case .modelId: modelId != nil
        case .effort: effort != nil
        case .context: contextUsed != nil || contextWindow != nil
        case .modeCeiling: modeCeiling != nil
        case .mode: mode != nil
        case .fast: fast != nil
        case .plan: plan != nil
        case .planAllow: planAllow != nil
        case .autoCompact: autoCompact != nil
        case .opener: opener != nil
        case .draft: draft != nil
        case .login: login != nil
        case .reminder: reminder != nil
        case .arsenal: arsenal != nil
        case .at: at != nil
        case .changed: changed != nil
        }
    }

    package var withoutDraft: ChatSettings {
        var copy = self
        copy.draft = nil
        return copy
    }

    package var asCopy: ChatSettings {
        var copy = withoutDraft
        copy.reminder = nil
        return copy
    }

    package var linkable: ChatSettings {
        var kept = self
        for path in [\ChatSettings.modelId, \.effort, \.mode, \.login] where kept[keyPath: path].map(LinkPolicy.plainID) == false {
            kept[keyPath: path] = nil
        }
        if let point = kept.autoCompact, point != 0, !ContextStore.snapPoints.contains(point) { kept.autoCompact = nil }
        if let tier = kept.arsenal, !LinkPolicy.arsenalTiers.contains(tier) { kept.arsenal = nil }
        if let draft = kept.draft, draft.utf8.count > LinkPolicy.maxText { kept.draft = nil }
        if let opener = kept.opener, !LinkPolicy.plainOpener(opener) { kept.opener = nil }
        if kept.contextReading == nil { (kept.contextUsed, kept.contextWindow) = (nil, nil) }
        if let reminder = kept.reminder, !reminder.plain { kept.reminder = nil }
        return kept
    }

    package var contextReading: ContextUsage? {
        guard let used = contextUsed, let window = contextWindow, used >= 0, window > 0 else { return nil }
        return ContextUsage(used: used, window: window, autoCompacts: nil, at: Date())
    }

    package var plain: Bool { linkable == self }

    package var point: Int?? { autoCompact.map { $0 == 0 ? nil : $0 } }

    package static func cap(_ tier: String?, to allowed: Set<String>) -> String? {
        let tiers = LinkPolicy.arsenalTiers
        guard let tier, let at = tiers.firstIndex(of: tier) else { return nil }
        return tiers[...at].last { allowed.contains($0) }
    }

    package static func tierName(_ tier: String) -> String { ArsenalTier(rawValue: tier)?.title ?? tier }

    package static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}

extension ChatSettings {
    @MainActor package init(of chat: Chat, draft: Bool, login: String? = nil) {
        let c = chat.controls
        self.init { setting, s in
            switch setting {
            case .modelId: s.modelId = c.modelId ?? chat.launchModel
            case .effort: s.effort = c.effort ?? chat.launchEffort
            case .context: (s.contextUsed, s.contextWindow) = (chat.context.usage?.used, chat.context.usage?.window)
            case .modeCeiling: s.modeCeiling = chat.modeCeiling
            case .mode: s.mode = c.mode
            case .fast: s.fast = chat.launchFastMode ?? (c.fastKnown ? c.fastMode : nil)
            case .plan: s.plan = chat.provider.planToggle != nil ? c.planMode : nil
            case .planAllow: s.planAllow = c.planAllow
            case .autoCompact: s.autoCompact = chat.ownsAutoCompact ? chat.context.autoCompactAt ?? 0 : nil
            case .opener: break
            case .draft: s.draft = draft ? Self.composer(chat) : nil
            case .login: s.login = login
            case .reminder: s.reminder = chat.reminder.map(LinkReminder.init)
            case .arsenal: s.arsenal = chat.arsenal?.rawValue
            case .at: s.at = chat.settingsChangedAt.map(Self.ms)
            case .changed: s.changed = chat.settingsChangedAt != nil
            }
        }
    }

    @MainActor package static func composer(_ chat: Chat) -> String {
        guard let command = chat.command else { return chat.draft }
        return "/" + command.name + (chat.draft.isEmpty ? "" : " " + chat.draft)
    }
}

package struct LinkReminder: Codable, Sendable, Equatable {
    package var at: Int64
    package var note: String?
    package var by: String?
    package var zone: String?
    package var firedAt: Int64?

    package static let maxLine = 300
    package static let lateAfter: Int64 = 60_000

    package var late: Bool { firedAt.map { $0 - at > Self.lateAfter } ?? false }

    package init(at: Int64, note: String? = nil, by: String? = nil, zone: String? = nil) {
        self.at = at
        self.note = note
        self.by = by
        self.zone = zone
    }

    package init(_ reminder: ChatReminder) {
        at = ChatSettings.ms(reminder.at)
        note = reminder.note
        if case .chat(let name) = reminder.setBy { by = name } else { by = nil }
    }

    package var chatReminder: ChatReminder {
        ChatReminder(at: Date(timeIntervalSince1970: Double(at) / 1000), note: note, setBy: by.map { .chat($0) } ?? .user)
    }

    package var plain: Bool {
        guard at > 0, at < 32_503_680_000_000 else { return false }
        guard zone.map({ (1...64).contains($0.count) && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "/_+-".contains($0)) } }) ?? true
        else { return false }
        return [note, by].allSatisfy { line in line.map { $0.utf8.count <= Self.maxLine && ChatReminder.line($0) == $0 } ?? true }
    }
}

package enum LinkMoves {
    package static let mirrorMax = 400
    package static let mirrorBytes = 192 * 1024
    package static func plainMoveID(_ id: String?) -> Bool {
        guard let id, (8...64).contains(id.count) else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    // Only a uuid passes, so nothing reaches the claude CLI's arguments as a flag.
    package static func rollbackPoint(_ id: String?) -> String? {
        guard let id, id.count == 36, UUID(uuidString: id) != nil else { return nil }
        return id
    }

    static func plainSession(_ id: String?) -> Bool {
        guard let id, (1...128).contains(id.count) else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}

package struct MirrorItems: Codable, Sendable, Equatable {
    package var items: [StreamItem]
    package init(_ items: [StreamItem]) { self.items = items }
    package init(from decoder: any Decoder) throws { items = try [StreamItem](from: decoder) }
    package func encode(to encoder: any Encoder) throws { try items.encode(to: encoder) }
    package static func == (a: MirrorItems, b: MirrorItems) -> Bool { StreamWire.encode(a.items) == StreamWire.encode(b.items) }
}
