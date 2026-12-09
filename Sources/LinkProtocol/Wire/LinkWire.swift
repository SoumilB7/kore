#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import src

// The local link's protocol, version 1.0, as Swift values. `z-docs/link-protocol.md` is the
// definition; `Tests/Fixtures/link/v1` holds one JSON file per message, and `LinkFixtureTests`
// decodes and re-encodes every one.

package enum LinkProto {
    package static let major = 1
    package static let minor = 3
    /// A box (`kore-host`) speaks 1.12: the Mac's 1.3, the box's additions (1.4), box parity (1.5),
    /// Arsenal on a box (1.6), its files read (1.7) and edited (1.8), a chat's own operations (1.9),
    /// a chat's move to a Mac (1.10), a chat copied (1.11), its file operations in place of a
    /// remote shell, rate limits, attention and presence (1.12).
    package static let boxMinor = 12
    package static var version: LinkVersion { LinkVersion(major: major, minor: minor) }
}

package struct LinkVersion: Codable, Sendable, Equatable {
    package var major: Int
    package var minor: Int

    package init(major: Int, minor: Int) {
        self.major = major
        self.minor = minor
    }
}

/// An enum read from text, where a value from a newer peer reads as `unknown`.
package protocol LenientEnum: RawRepresentable, Codable, Sendable, Equatable where RawValue == String {
    static var unknown: Self { get }
}

extension LenientEnum {
    package init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// A short id that stays the same for the same text (a window's folder).
package enum StableID {
    package static func of(_ text: String, prefix: String = "") -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let hex = String(hash, radix: 16)
        return prefix + String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }
}

// MARK: - Text as a render tree

package struct Span: Codable, Sendable, Equatable {
    package var text: String
    package var code: Bool?
    package var em: Bool?
    package var strong: Bool?
    package var strike: Bool?
    package var link: String?

    package init(_ text: String, code: Bool? = nil, em: Bool? = nil, strong: Bool? = nil, strike: Bool? = nil, link: String? = nil) {
        self.text = text
        self.code = code
        self.em = em
        self.strong = strong
        self.strike = strike
        self.link = link
    }
}

package struct ListItem: Codable, Sendable, Equatable {
    package var task: Bool?
    package var blocks: [Block]

    package init(task: Bool? = nil, blocks: [Block]) {
        self.task = task
        self.blocks = blocks
    }
}

package indirect enum Block: Codable, Sendable, Equatable {
    case heading(level: Int, spans: [Span])
    case paragraph([Span])
    case code(lang: String, text: String, open: Bool)
    case list(ordered: Bool, start: Int, items: [ListItem])
    case quote([Block])
    case table(header: [[Span]], rows: [[[Span]]])
    case rule
    /// A kind from a newer Kore: shown as nothing.
    case unknown

    private enum Key: String, CodingKey { case k, level, spans, lang, text, open, ordered, start, items, blocks, header, rows }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        switch try c.decode(String.self, forKey: .k) {
        case "heading": self = .heading(level: try c.decode(Int.self, forKey: .level), spans: try c.decode([Span].self, forKey: .spans))
        case "paragraph": self = .paragraph(try c.decode([Span].self, forKey: .spans))
        case "code":
            self = .code(
                lang: try c.decode(String.self, forKey: .lang), text: try c.decode(String.self, forKey: .text),
                open: try c.decodeIfPresent(Bool.self, forKey: .open) ?? false)
        case "list":
            self = .list(
                ordered: try c.decode(Bool.self, forKey: .ordered), start: try c.decode(Int.self, forKey: .start),
                items: try c.decode([ListItem].self, forKey: .items))
        case "quote": self = .quote(try c.decode([Block].self, forKey: .blocks))
        case "table": self = .table(header: try c.decode([[Span]].self, forKey: .header), rows: try c.decode([[[Span]]].self, forKey: .rows))
        case "rule": self = .rule
        default: self = .unknown
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .heading(let level, let spans):
            try c.encode("heading", forKey: .k)
            try c.encode(level, forKey: .level)
            try c.encode(spans, forKey: .spans)
        case .paragraph(let spans):
            try c.encode("paragraph", forKey: .k)
            try c.encode(spans, forKey: .spans)
        case .code(let lang, let text, let open):
            try c.encode("code", forKey: .k)
            try c.encode(lang, forKey: .lang)
            try c.encode(text, forKey: .text)
            if open { try c.encode(true, forKey: .open) }
        case .list(let ordered, let start, let items):
            try c.encode("list", forKey: .k)
            try c.encode(ordered, forKey: .ordered)
            try c.encode(start, forKey: .start)
            try c.encode(items, forKey: .items)
        case .quote(let blocks):
            try c.encode("quote", forKey: .k)
            try c.encode(blocks, forKey: .blocks)
        case .table(let header, let rows):
            try c.encode("table", forKey: .k)
            try c.encode(header, forKey: .header)
            try c.encode(rows, forKey: .rows)
        case .rule: try c.encode("rule", forKey: .k)
        case .unknown: try c.encode("unknown", forKey: .k)
        }
    }
}

// MARK: - Providers and modes

/// How far a mode lets the agent act without asking: the link may only lower a chat's mode, and
/// sends only to chats at or below Kore's cap.
package enum ModeLevel: Int, Codable, Sendable, Comparable, CaseIterable {
    case plan = 0, manual = 1, edits = 2, auto = 3, danger = 4

    package static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    package init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(Int.self)
        // A level past the known ones is treated as the most permissive.
        self = ModeLevel(rawValue: raw) ?? .danger
    }
}

package struct ModeInfo: Codable, Sendable, Equatable {
    package var id: String
    package var label: String
    package var level: ModeLevel
    package var listed: Bool

    package init(id: String, label: String, level: ModeLevel, listed: Bool) {
        self.id = id
        self.label = label
        self.level = level
        self.listed = listed
    }
}

package struct PlanToggleInfo: Codable, Sendable, Equatable {
    package var id: String
    package var label: String

    package init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

package struct ProviderFeatures: Codable, Sendable, Equatable {
    package var effort: Bool
    package var fastMode: Bool

    package init(effort: Bool, fastMode: Bool) {
        self.effort = effort
        self.fastMode = fastMode
    }
}

package struct ProviderInfo: Codable, Sendable, Equatable {
    package var id: String
    package var name: String
    package var modes: [ModeInfo]
    package var planToggle: PlanToggleInfo?
    package var features: ProviderFeatures
    /// 1.5 (a box, to a full grant): the `chat.call`s it takes for this CLI's chats. The client
    /// shows what isn't listed as unavailable rather than offering it to fail.
    package var calls: [String]?
    /// 1.5 (a box): whether the CLI is installed there; nil when the box can't say yet.
    package var installed: Bool?

    package init(id: String, name: String, modes: [ModeInfo], planToggle: PlanToggleInfo?, features: ProviderFeatures, calls: [String]? = nil) {
        self.id = id
        self.name = name
        self.modes = modes
        self.planToggle = planToggle
        self.features = features
        self.calls = calls
    }

    private enum Key: String, CodingKey { case id, name, modes, planToggle, features, calls, installed }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        modes = try c.decode([ModeInfo].self, forKey: .modes)
        planToggle = try c.decodeIfPresent(PlanToggleInfo.self, forKey: .planToggle)
        features = try c.decode(ProviderFeatures.self, forKey: .features)
        calls = try c.decodeIfPresent([String].self, forKey: .calls)
        installed = try c.decodeIfPresent(Bool.self, forKey: .installed)
    }

    /// `planToggle` is null, not omitted, when there's none.
    package func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(modes, forKey: .modes)
        try c.encode(planToggle, forKey: .planToggle)
        try c.encode(features, forKey: .features)
        try c.encodeIfPresent(calls, forKey: .calls)
        try c.encodeIfPresent(installed, forKey: .installed)
    }
}

// MARK: - Windows, tabs, chats

package struct LinkTab: Codable, Sendable, Equatable {
    package enum Kind: String, LenientEnum { case chat, agent, file, board, empty, unknown }

    package struct Section: Codable, Sendable, Equatable {
        package var id: String
        package var name: String
        package var chatIds: [String]

        package init(id: String, name: String, chatIds: [String]) {
            self.id = id
            self.name = name
            self.chatIds = chatIds
        }
    }

    package struct Board: Codable, Sendable, Equatable {
        package var sections: [Section]
        package init(sections: [Section]) { self.sections = sections }
    }

    package var id: String
    package var kind: Kind
    package var title: String
    package var chatId: String?
    package var board: Board?
    /// Its tab group (1.2, with full control).
    package var groupId: String?

    package init(id: String, kind: Kind, title: String, chatId: String? = nil, board: Board? = nil, groupId: String? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.chatId = chatId
        self.board = board
        self.groupId = groupId
    }
}

package struct LinkWindow: Codable, Sendable, Equatable {
    package var id: String
    package var name: String
    package var path: String
    package var tabs: [LinkTab]
    package var activeTabId: String?
    /// Its tab groups, and whether a closed tab can come back (1.2, with full control).
    package var groups: [LinkGroup]?
    package var canReopenTab: Bool?
    /// 0.3.14 (a box, F40): its folder's trust as the box keeps it, `trusted` or `restricted`;
    /// absent while undecided.
    package var trust: String?
    /// 0.3.14 (a box, D1): the Mac showing this window now, by its name; its `activeTabId` is the
    /// tab shown there, and `chat.select` brings a tab forward there. Absent: no Mac shows it.
    package var shownOn: String?

    package init(
        id: String, name: String, path: String, tabs: [LinkTab], activeTabId: String?, groups: [LinkGroup]? = nil, canReopenTab: Bool? = nil,
        trust: String? = nil, shownOn: String? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.tabs = tabs
        self.activeTabId = activeTabId
        self.groups = groups
        self.canReopenTab = canReopenTab
        self.trust = trust
        self.shownOn = shownOn
    }
}

package struct CardAction: Codable, Sendable, Equatable {
    package enum ID: String, LenientEnum {
        case allow, allowAlways, deny, approvePlan, approvePlanAcceptEdits, keepPlanning, implement, stay, submitAnswers, unknown
    }

    package enum Style: String, LenientEnum { case primary, neutral, destructive, unknown }

    package var id: ID
    package var label: String
    package var style: Style
    package var refused: Bool?
    /// The answer's tooltip: Always allow's rule as it reads (`Always allow `npm test``).
    package var help: String?

    package init(id: ID, label: String, style: Style, refused: Bool? = nil, help: String? = nil) {
        self.id = id
        self.label = label
        self.style = style
        self.refused = refused
        self.help = help
    }
}

package struct LinkQuestion: Codable, Sendable, Equatable {
    package struct Option: Codable, Sendable, Equatable {
        package var label: String
        package var description: String
        package var preview: String?

        package init(label: String, description: String, preview: String?) {
            self.label = label
            self.description = description
            self.preview = preview
        }
    }

    package var id: String
    package var text: String
    package var header: String
    package var options: [Option]
    package var multiple: Bool
    package var secret: Bool
    package var other: Bool

    package init(id: String, text: String, header: String, options: [Option], multiple: Bool, secret: Bool, other: Bool) {
        self.id = id
        self.text = text
        self.header = header
        self.options = options
        self.multiple = multiple
        self.secret = secret
        self.other = other
    }
}

package struct LinkCard: Codable, Sendable, Equatable {
    package enum Kind: String, LenientEnum { case permission, questions, plan, planReady, signIn, unknown }

    package var id: String
    package var kind: Kind
    package var title: String
    package var detail: String?
    package var body: String?
    package var bodyLen: Int?
    package var plan: [Block]?
    package var questions: [LinkQuestion]?
    package var agent: String?
    package var actions: [CardAction]
    /// Base64 SHA-256 of the card's canonical encoding (`LinkCardDigest`), over its full content.
    package var digest: String

    package init(
        id: String, kind: Kind, title: String, detail: String? = nil, body: String? = nil, bodyLen: Int? = nil,
        plan: [Block]? = nil, questions: [LinkQuestion]? = nil, agent: String? = nil, actions: [CardAction], digest: String
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.body = body
        self.bodyLen = bodyLen
        self.plan = plan
        self.questions = questions
        self.agent = agent
        self.actions = actions
        self.digest = digest
    }
}

/// What a card's digest covers: its full content, not what is shown of it. Encoded as UTF-8 JSON
/// with sorted keys, no whitespace and unescaped slashes; absent values are `null`.
package struct LinkCardDigest: Encodable, Sendable, Equatable {
    package var kind: LinkCard.Kind
    package var title: String
    package var detail: String?
    /// The card's whole content (the command, or the file and its change).
    package var body: String?
    /// A plan card's whole plan, as markdown text.
    package var plan: String?
    package var questions: [LinkQuestion]?
    package var actions: [CardAction]

    package init(
        kind: LinkCard.Kind, title: String, detail: String?, body: String?, plan: String?, questions: [LinkQuestion]?, actions: [CardAction]
    ) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.body = body
        self.plan = plan
        self.questions = questions
        self.actions = actions
    }

    private enum Key: String, CodingKey { case actions, body, detail, kind, plan, questions, title }

    package func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(actions, forKey: .actions)
        try c.encode(body, forKey: .body)
        try c.encode(detail, forKey: .detail)
        try c.encode(kind, forKey: .kind)
        try c.encode(plan, forKey: .plan)
        try c.encode(questions, forKey: .questions)
        try c.encode(title, forKey: .title)
    }

    /// The canonical bytes.
    package var canonical: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data()
    }

    /// Base64 SHA-256 of the canonical bytes.
    package var digest: String { Data(SHA256.hash(data: canonical)).base64EncodedString() }
}

/// 1.13: what a chat has going in the background, during a turn or between turns: its live
/// sub-agents and its running background commands (armed schedules aren't counted). A client
/// shows a symbol for each kind while it's above 0, and counts the chat as working.
package struct ChatBackground: Codable, Sendable, Equatable {
    package var agents: Int
    package var commands: Int

    package init(agents: Int, commands: Int) {
        self.agents = agents
        self.commands = commands
    }

    /// Nil when nothing runs, so the field is left out.
    package static func of(agents: Int, commands: Int) -> ChatBackground? {
        agents > 0 || commands > 0 ? ChatBackground(agents: max(0, agents), commands: max(0, commands)) : nil
    }
}

/// An Always rule another chat's agent kept (`AgentRules.Rule`), as a box tells its clients.
package struct LinkAgentRule: Codable, Sendable, Equatable {
    package var rule: String
    package var by: String
    package var tier: String
    /// When, ms since 1970.
    package var at: Int64
    /// Its agent's tier dropped since: every later match is asked about.
    package var lapsed: Bool?

    package init(rule: String, by: String, tier: String, at: Int64, lapsed: Bool? = nil) {
        (self.rule, self.by, self.tier, self.at, self.lapsed) = (rule, by, tier, at, lapsed)
    }
}

package struct ChatMeta: Codable, Sendable, Equatable {
    package enum State: String, LenientEnum { case needsYou, failed, stuck, working, idle, unknown }

    package struct Mode: Codable, Sendable, Equatable {
        package var id: String
        package var level: ModeLevel
        package var planOn: Bool?

        package init(id: String, level: ModeLevel, planOn: Bool? = nil) {
            self.id = id
            self.level = level
            self.planOn = planOn
        }
    }

    package struct Can: Codable, Sendable, Equatable {
        package var send: Bool
        package var stop: Bool
        /// 1.2, with full control.
        package var compact: Bool?
        package var fork: Bool?
        package var rename: Bool?
        package var close: Bool?
        package var sendAtReset: Bool?
        package var `import`: Bool?

        package init(
            send: Bool, stop: Bool, compact: Bool? = nil, fork: Bool? = nil, rename: Bool? = nil, close: Bool? = nil,
            sendAtReset: Bool? = nil, import: Bool? = nil
        ) {
            self.send = send
            self.stop = stop
            self.compact = compact
            self.fork = fork
            self.rename = rename
            self.close = close
            self.sendAtReset = sendAtReset
            self.import = `import`
        }
    }

    package var id: String
    package var provider: String
    package var title: String
    package var state: State
    package var mode: Mode
    package var modeIds: [String]
    package var allowedModeIds: [String]
    package var model: String?
    package var queued: Int
    package var running: Bool
    package var cards: [LinkCard]
    package var can: Can
    /// The "/" commands the chat offers that the link may send (1.1). Kore's own entries are left
    /// out: they open Kore's popups and send the CLI nothing.
    package var commands: [LinkSlash]?
    /// 0.3.13 (a box, to a client that says which lists it holds): `LinkHash.of(commands)`. The
    /// list goes once per link; after that, or when the client's hello said it holds it, only this
    /// comes and `commands` is absent: the client fills it in from the list it keeps by hash.
    package var commandsHash: String?
    /// The composer's controls, and what the chat offers to get going again (1.2, with full control).
    package var controls: ChatControls?
    package var rescue: ChatRescue?
    /// Its Arsenal tier ("off" or a built tier's id), and why it can't have one now (1.3, with
    /// full control).
    package var arsenal: String?
    package var arsenalUnavailable: String?
    /// 0.3.13 (a box): the tier's version, moved by every change; a client's raise names it
    /// (`ChatCommand.setArsenal`'s `rev`). The box is the tier's one writer: a client shows this.
    package var arsenalRev: Int?
    /// The chat an Arsenal chat opened it from, as the box keeps it (`ChatCommand.setOpener`):
    /// its deletes ask the owner first. Absent: the owner's own, or taken over.
    package var opener: ArsenalOpener?
    /// 0.3.14 (a box): how many times the owner took the chat over (`ChatCommand.setOpener`'s
    /// `saw`); absent: never.
    package var openerGen: Int?
    /// 0.3.14 (a box): the Always rules agents kept that this chat follows (`AgentRules`), and
    /// none taken back; absent: none. Its Arsenal popup lists them, each with Revoke
    /// (`ChatCommand.revokeAgentRule`).
    package var agentRules: [LinkAgentRule]?
    /// 1.10 (a box): where the chat lives when it isn't the box (a replica here, read-only), and
    /// that it's being moved now (it refuses sends).
    package var owner: ChatOwner?
    package var moving: Bool?
    /// When the chat last did something (a message, a turn's start or end), ms since 1970, and
    /// its last word as one line ("You: …" when the owner spoke last): a phone's list orders and
    /// labels its rows by them. Set at turn boundaries only, never per streamed token.
    package var lastAt: Int64?
    package var last: String?
    /// 1.13: live sub-agents and running background commands; omitted when both are 0.
    package var background: ChatBackground?
    /// The chat's CLI session, once it has one (the id its History row has): a phone pins a chat
    /// by it, since a Mac's chat ids are new each launch. Omitted before the first turn.
    package var sessionId: String?
    /// The box the chat runs on (its alias); omitted for a chat on the Mac. A message's sender on
    /// another device shows that device after its name (`LinkSender.device`).
    package var device: String?
    /// 0.3.14: reports waiting for the chat while its Arsenal is off (its tab's dot); omitted
    /// when none, and by a box from before.
    package var reportsHeld: Int?
    /// 0.3.14 (F12, from the layout switch): the chat's reminder as the box keeps it, fired or to
    /// come; a dot only (D9). Omitted when none, and before the switch.
    package var reminder: LinkReminder?

    /// `last`'s longest, in characters.
    static let lastCap = 120

    /// A message as `last` shows it: its first non-empty line, trimmed and capped; "You: " first
    /// for the owner's own.
    package static func lastLine(_ text: String, mine: Bool) -> String? {
        guard let line = text.split(whereSeparator: \.isNewline).lazy.map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty })
        else { return nil }
        let said = (mine ? "You: " : "") + line
        return said.count > lastCap ? String(said.prefix(lastCap - 1)) + "…" : said
    }

    package init(
        id: String, provider: String, title: String, state: State, mode: Mode, modeIds: [String], allowedModeIds: [String],
        model: String?, queued: Int, running: Bool, cards: [LinkCard], can: Can, commands: [LinkSlash]? = nil,
        controls: ChatControls? = nil, rescue: ChatRescue? = nil, arsenal: String? = nil, arsenalUnavailable: String? = nil
    ) {
        self.id = id
        self.provider = provider
        self.title = title
        self.state = state
        self.mode = mode
        self.modeIds = modeIds
        self.allowedModeIds = allowedModeIds
        self.model = model
        self.queued = queued
        self.running = running
        self.cards = cards
        self.can = can
        self.commands = commands
        self.controls = controls
        self.rescue = rescue
        self.arsenal = arsenal
        self.arsenalUnavailable = arsenalUnavailable
    }
}

/// One "/" command a chat offers: a CLI command (sent as `/name`) or a skill (Codex, `$name`).
package struct LinkSlash: Codable, Sendable, Equatable {
    package enum Kind: String, LenientEnum { case command, skill, unknown }
    package var name: String
    package var description: String
    package var kind: Kind
    package init(name: String, description: String, kind: Kind) {
        self.name = name
        self.description = description
        self.kind = kind
    }
}

/// A file attached to a user message (1.1). `ref` is opaque and only means something with its chat:
/// `blob.get` serves it, and only refs in that chat's transcript.
package struct LinkAttachment: Codable, Sendable, Equatable {
    package enum Kind: String, LenientEnum { case image, text, pdf, other, unknown }
    package var ref: String
    package var name: String
    package var kind: Kind
    package init(ref: String, name: String, kind: Kind) {
        self.ref = ref
        self.name = name
        self.kind = kind
    }
}

// MARK: - Transcript

package struct LinkEntry: Codable, Sendable, Equatable {
    package enum Kind: String, LenientEnum {
        case user, answer, thinking, plan, tool, agent, notice, peer, divider, mode, summary, unknown
    }

    package struct Tool: Codable, Sendable, Equatable {
        package var name: String
        package var summary: String?
        package var input: String?
        var inputLen: Int
        package var path: String?
        package var readOnly: Bool
        package var result: String?
        var resultLen: Int

        package init(
            name: String, summary: String?, input: String?, inputLen: Int, path: String?, readOnly: Bool, result: String?,
            resultLen: Int
        ) {
            self.name = name
            self.summary = summary
            self.input = input
            self.inputLen = inputLen
            self.path = path
            self.readOnly = readOnly
            self.result = result
            self.resultLen = resultLen
        }
    }

    package struct Change: Codable, Sendable, Equatable {
        package var path: String
        package var added: Int
        package var removed: Int

        package init(path: String, added: Int, removed: Int) {
            self.path = path
            self.added = added
            self.removed = removed
        }
    }

    package struct Agent: Codable, Sendable, Equatable {
        package var id: String
        package var name: String
        package var status: String

        package init(id: String, name: String, status: String) {
            self.id = id
            self.name = name
            self.status = status
        }
    }

    package var id: String
    package var kind: Kind
    package var turn: String?
    package var text: String?
    package var doc: [Block]?
    package var textLen: Int
    package var done: Bool
    package var isError: Bool
    package var stopped: Bool
    package var inTurn: Bool
    package var tool: Tool?
    package var changes: [Change]?
    package var agent: Agent?
    /// A user message's files (1.1).
    package var attachments: [LinkAttachment]?
    /// A user message from another chat, or Kore's report of a chat's work (`MessageSender`):
    /// absent for the user's own, and to a peer that doesn't know it.
    package var sender: LinkSender?

    package init(
        id: String, kind: Kind, turn: String? = nil, text: String? = nil, doc: [Block]? = nil, textLen: Int, done: Bool,
        isError: Bool = false, stopped: Bool = false, inTurn: Bool = false, tool: Tool? = nil, changes: [Change]? = nil,
        agent: Agent? = nil, attachments: [LinkAttachment]? = nil, sender: LinkSender? = nil
    ) {
        self.id = id
        self.kind = kind
        self.turn = turn
        self.text = text
        self.doc = doc
        self.textLen = textLen
        self.done = done
        self.isError = isError
        self.stopped = stopped
        self.inTurn = inTurn
        self.tool = tool
        self.changes = changes
        self.agent = agent
        self.attachments = attachments
        self.sender = sender
    }
}

/// Who a user message is from, on the wire: `kind` "chat" (a tag above the box) or "report"
/// (Kore's: one-line chips in place of the box, one per report: this one's `outcome` and `last`,
/// or a wake's `reports`). A notice row with a sender is a report given with a tool's result,
/// drawn as its chip. `text` stays the message's own: `shown` is what the box shows, without a
/// "From <name>:" lead the tag already says.
package struct LinkSender: Codable, Sendable, Equatable {
    package var kind: String
    package var name: String
    package var short: String
    /// When it was sent, ms since 1970.
    package var at: Double
    /// "ended its turn", "stopped", "waiting on a card" or "its CLI ended".
    package var outcome: String?
    package var last: String?
    package var shown: String?
    package var reports: [LinkSender]?
    /// The box the sending chat runs on (its alias, and its name); absent: the Mac. A phone shows
    /// it after the name when the chat it shows is on another device.
    package var device: String?
    package var deviceName: String?

    package init(
        kind: String, name: String, short: String, at: Double, outcome: String? = nil, last: String? = nil, shown: String? = nil,
        reports: [LinkSender]? = nil, device: String? = nil, deviceName: String? = nil
    ) {
        self.device = device
        self.deviceName = deviceName
        self.reports = reports
        self.kind = kind
        self.name = name
        self.short = short
        self.at = at
        self.outcome = outcome
        self.last = last
        self.shown = shown
    }
}

package struct LinkTurn: Codable, Sendable, Equatable {
    package enum Outcome: String, LenientEnum { case completed, interrupted, failed, authFailed, slept, unknown }

    package var id: String
    package var startedAt: Double
    package var duration: Double?
    package var finished: Bool
    package var outcome: Outcome

    package init(id: String, startedAt: Double, duration: Double?, finished: Bool, outcome: Outcome) {
        self.id = id
        self.startedAt = startedAt
        self.duration = duration
        self.finished = finished
        self.outcome = outcome
    }
}

// MARK: - Attention

package struct AttnItem: Codable, Sendable, Equatable {
    package enum Kind: String, LenientEnum { case permission, question, plan, planReady, signIn, unknown }

    package var key: String
    package var chatId: String
    package var provider: String
    package var window: String
    package var chatTitle: String
    package var kind: Kind
    package var cardId: String
    /// A box chat's card a Mac passes on: the box and its chat, so a phone linked to both alerts once.
    package var via: AttnVia?

    package init(chatId: String, provider: String, window: String, chatTitle: String, kind: Kind, cardId: String, via: AttnVia? = nil) {
        self.key = "\(chatId)/\(cardId)"
        self.chatId = chatId
        self.provider = provider
        self.window = window
        self.chatTitle = chatTitle
        self.kind = kind
        self.cardId = cardId
        self.via = via
    }

    /// A card's kind as an attention item's.
    package static func kind(_ card: LinkCard.Kind) -> Kind {
        switch card {
        case .permission: .permission
        case .questions: .question
        case .plan: .plan
        case .planReady: .planReady
        case .signIn, .unknown: .signIn
        }
    }
}

package struct AttnTurn: Codable, Sendable, Equatable {
    package enum Outcome: String, LenientEnum { case finished, failed, unknown }

    package var chatId: String
    package var provider: String
    package var window: String
    package var chatTitle: String
    package var turnId: String
    package var outcome: Outcome
    package var at: Double
    /// A box chat's turn end a Mac passes on (`AttnItem.via`).
    package var via: AttnVia?

    package init(chatId: String, provider: String, window: String, chatTitle: String, turnId: String, outcome: Outcome, at: Double, via: AttnVia? = nil) {
        self.chatId = chatId
        self.provider = provider
        self.window = window
        self.chatTitle = chatTitle
        self.turnId = turnId
        self.outcome = outcome
        self.at = at
        self.via = via
    }
}

/// Where a Mac's attention item really lives: the box's device id (lowercased) and its chat there.
package struct AttnVia: Codable, Sendable, Equatable {
    package var node: String
    package var chatId: String

    package init(node: String, chatId: String) {
        self.node = node
        self.chatId = chatId
    }
}

// MARK: - Commands

package enum LinkCommand: Codable, Sendable, Equatable {
    package enum PlanChoice: String, LenientEnum { case implement, stay, unknown }

    /// `blobs`: finished uploads to attach (1.1).
    case send(chatId: String, text: String, blobs: [String] = [])
    case stop(chatId: String)
    case answer(chatId: String, cardId: String, action: CardAction.ID, digest: String, answers: [String: [String]]?)
    case setMode(chatId: String, modeId: String)
    case setPlan(chatId: String, on: Bool)
    case planReady(chatId: String, choice: PlanChoice)
    case new(windowId: String, provider: String)
    /// A 1.2 command (§11), for a companion granted full control.
    case control(ControlKind, ControlArgs)
    /// A command type this Kore doesn't know: answered `invalid`.
    case unknown(String)

    /// The chat it acts on; nil for a new chat.
    package var chatId: String? {
        switch self {
        case .send(let id, _, _), .stop(let id), .answer(let id, _, _, _, _), .setMode(let id, _), .setPlan(let id, _), .planReady(let id, _): id
        case .control(_, let args): args.chatId
        case .new, .unknown: nil
        }
    }

    /// Its name on the wire, also what the log and Kore's mark record.
    package var type: String {
        switch self {
        case .send: "chat.send"
        case .stop: "chat.stop"
        case .answer: "chat.answer"
        case .setMode: "chat.setMode"
        case .setPlan: "chat.setPlan"
        case .planReady: "chat.planReady"
        case .new: "chat.new"
        case .control(let kind, _): kind.rawValue
        case .unknown(let type): type
        }
    }

    private enum Key: String, CodingKey {
        case type, chatId, text, blobs, cardId, action, digest, answers, modeId, on, choice, windowId, provider, modelId, place, folder
    }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let type = try c.decode(String.self, forKey: .type)
        func chat() throws -> String { try c.decode(String.self, forKey: .chatId) }
        switch type {
        case "chat.send":
            self = .send(
                chatId: try chat(), text: try c.decodeIfPresent(String.self, forKey: .text) ?? "",
                blobs: try c.decodeIfPresent([String].self, forKey: .blobs) ?? [])
        case "chat.stop": self = .stop(chatId: try chat())
        case "chat.answer":
            self = .answer(
                chatId: try chat(), cardId: try c.decode(String.self, forKey: .cardId),
                action: try c.decode(CardAction.ID.self, forKey: .action), digest: try c.decode(String.self, forKey: .digest),
                answers: try c.decodeIfPresent([String: [String]].self, forKey: .answers))
        case "chat.setMode": self = .setMode(chatId: try chat(), modeId: try c.decode(String.self, forKey: .modeId))
        case "chat.setPlan": self = .setPlan(chatId: try chat(), on: try c.decode(Bool.self, forKey: .on))
        case "chat.planReady": self = .planReady(chatId: try chat(), choice: try c.decode(PlanChoice.self, forKey: .choice))
        case "chat.new" where !c.contains(.modelId) && !c.contains(.place) && !c.contains(.folder):
            self = .new(windowId: try c.decode(String.self, forKey: .windowId), provider: try c.decode(String.self, forKey: .provider))
        default:
            if let kind = ControlKind(rawValue: type) {
                self = .control(kind, try ControlArgs(from: decoder))
            } else {
                self = .unknown(type)
            }
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(type, forKey: .type)
        switch self {
        case .send(let chatId, let text, let blobs):
            try c.encode(chatId, forKey: .chatId)
            try c.encode(text, forKey: .text)
            if !blobs.isEmpty { try c.encode(blobs, forKey: .blobs) }
        case .stop(let chatId):
            try c.encode(chatId, forKey: .chatId)
        case .answer(let chatId, let cardId, let action, let digest, let answers):
            try c.encode(chatId, forKey: .chatId)
            try c.encode(cardId, forKey: .cardId)
            try c.encode(action, forKey: .action)
            try c.encode(digest, forKey: .digest)
            try c.encodeIfPresent(answers, forKey: .answers)
        case .setMode(let chatId, let modeId):
            try c.encode(chatId, forKey: .chatId)
            try c.encode(modeId, forKey: .modeId)
        case .setPlan(let chatId, let on):
            try c.encode(chatId, forKey: .chatId)
            try c.encode(on, forKey: .on)
        case .planReady(let chatId, let choice):
            try c.encode(chatId, forKey: .chatId)
            try c.encode(choice, forKey: .choice)
        case .new(let windowId, let provider):
            try c.encode(windowId, forKey: .windowId)
            try c.encode(provider, forKey: .provider)
        case .control(_, let args):
            try args.encode(to: encoder)
        case .unknown:
            break
        }
    }
}

/// Why a command didn't go through.
package enum ResultCode: String, LenientEnum {
    case sendCap = "denied.sendCap"
    case raiseMode = "denied.raiseMode"
    case alwaysAllow = "denied.alwaysAllow"
    case command = "denied.command"
    case signIn = "denied.signIn"
    case action = "denied.action"
    /// The card changed since the client showed it.
    case staleCard = "stale.card"
    case goneChat = "gone.chat"
    /// 0.3.14 (S4, F14): a reference the box doesn't know (not one it had and let go): a client
    /// may be ahead of it, so it's asked again once the client has the box's state. `gone.*` is final.
    case unknownRef = "unknown.ref"
    /// 0.3.14 (F14): a call the box ran already whose kept answer was let go: it isn't run again.
    case goneAnswer = "gone.answer"
    case goneCard = "gone.card"
    case goneWindow = "gone.window"
    /// 0.3.14: the sync watch named isn't kept any more (its whole list comes with a new one).
    case goneWatch = "gone.watch"
    /// Uploads and downloads (1.1).
    case tooLarge = "blob.tooLarge"
    case badHash = "blob.badHash"
    case badType = "blob.badType"
    case goneBlob = "gone.blob"
    case deniedRef = "denied.ref"
    /// 1.2: full control isn't granted this run.
    case deniedControl = "denied.control"
    /// It would stop work: send again with `force`.
    case confirmClose = "confirm.close"
    case goneTab = "gone.tab"
    case goneGroup = "gone.group"
    case goneSession = "gone.session"
    case goneFolder = "gone.folder"
    /// 1.7 (a box's files): a path the grant may not read there, and one that isn't there.
    case deniedPath = "denied.path"
    case goneFile = "gone.file"
    /// 1.8: the file changed on the box since the client read it (`fs.write`'s `base`).
    case conflict
    /// Accounts (1.2 steps 3–4).
    case deniedMac = "denied.mac"
    case busyAccount = "busy.account"
    case goneLogin = "gone.login"
    case goneFlow = "gone.flow"
    case staleFlow = "stale.flow"
    case busy
    case invalid
    case rateLimited
    /// 1.10: the chat is being moved, or lives elsewhere (a replica); and a stale move.
    case moving
    case elsewhere
    case staleGen = "stale.gen"
    /// 0.3.14 (D15): the box lays out its windows already: send the export again with `keep`.
    case choose = "layout.choose"
    case unknown
}

extension LinkExtras {
    /// The CLIs' state as a short hash: the same CLIs, models and usage hash the same.
    package static func hash(_ clis: [CLIState]) -> String { LinkHash.of(clis) }
}

/// What a box sends once per link and names by hash after (0.3.13: the CLIs, a chat's "/" list).
/// Only the box makes them; a client keeps what came under the hash it came with.
package enum LinkHash {
    /// SHA-256 of `value`'s sorted-keys JSON, its first 16 bytes in hex.
    package static func of(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = (try? encoder.encode(value)) ?? Data()
        return SHA256.hash(data: bytes).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
