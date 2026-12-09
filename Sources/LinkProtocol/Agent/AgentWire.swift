import AgentTools
import Foundation

package enum AgentProto {
    package static let version = 1
    package static let lineMax = 64 * 1024
    package static let helloWithin: TimeInterval = 5
}

package enum AgentTier: String, Codable, Sendable, CaseIterable, Comparable {
    case off, watch, own, drive, device, full

    package static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

package struct AgentCommand: Sendable, Equatable {
    package let name: String
    package let tier: AgentTier

    package init(name: String, tier: AgentTier) {
        self.name = name
        self.tier = tier
    }

    package static let whoami = Self(name: "agent.whoami", tier: .watch)
    package static let caps = Self(name: "agent.caps", tier: .watch)
    package static let chats = Self(name: "chats.list", tier: .watch)
    package static let show = Self(name: "chat.show", tier: .watch)
    package static let read = Self(name: "tx.read", tier: .watch)
    package static let follow = Self(name: "tx.follow", tier: .watch)
    package static let unfollow = Self(name: "tx.unfollow", tier: .watch)
    package static let cards = Self(name: "cards.list", tier: .watch)
    package static let history = Self(name: "history.list", tier: .watch)
    package static let wait = Self(name: "chat.wait", tier: .watch)
    package static let reminders = Self(name: "reminders.list", tier: .watch)

    package static let options = Self(name: "chat.options", tier: .own)
    package static let rename = Self(name: "chat.rename", tier: .own)
    package static let model = Self(name: "chat.model", tier: .own)
    package static let effort = Self(name: "chat.effort", tier: .own)
    package static let fast = Self(name: "chat.fast", tier: .own)
    package static let planAllow = Self(name: "chat.planallow", tier: .own)
    package static let mode = Self(name: "chat.mode", tier: .own)
    package static let compact = Self(name: "chat.compact", tier: .own)
    package static let autoCompact = Self(name: "chat.autocompact", tier: .own)
    package static let remind = Self(name: "chat.remind", tier: .watch)
    package static let unremind = Self(name: "chat.unremind", tier: .watch)

    package static let new = Self(name: "chat.new", tier: .own)
    package static let fork = Self(name: "chat.fork", tier: .own)
    package static let send = Self(name: "chat.send", tier: .own)
    package static let stop = Self(name: "chat.stop", tier: .own)
    package static let showTab = Self(name: "tab.show", tier: .own)
    package static let answer = Self(name: "cards.answer", tier: .own)
    package static let open = Self(name: "chat.open", tier: .own)
    package static let close = Self(name: "chat.close", tier: .own)
    package static let archive = Self(name: "chat.archive", tier: .own)
    package static let unarchive = Self(name: "chat.unarchive", tier: .own)
    package static let closeWindow = Self(name: "window.close", tier: .own)
    package static let ask = Self(name: "chat.ask", tier: .own)
    package static let reply = Self(name: "chat.reply", tier: .own)
    package static let fetch = Self(name: "file.fetch", tier: .own)
    package static let arrange = Self(name: "tabs.arrange", tier: .own)

    package static let all: [Self] = [
        whoami, caps, chats, show, read, follow, unfollow, cards, history, wait, reminders, options, rename, model, effort, fast, planAllow, mode, compact,
        autoCompact, remind, unremind, arrange, archive, unarchive, closeWindow, new, fork, send, stop, showTab, answer, open, close, ask, reply, fetch,
    ]

    package static func refusal(_ name: String, tier: AgentTier, among commands: [Self] = all) -> AgentCode? {
        guard let command = commands.first(where: { $0.name == name }) else { return .unknownCommand }
        return command.tier <= tier ? nil : .tier
    }

    package static let atOff: [Self] = [reminders, remind, unremind]

    package static func allowed(_ tier: AgentTier) -> [Self] { tier == .off ? [] : all.filter { $0.tier <= tier } }
}

package enum AgentCode: String, Codable, Sendable {
    case invalid
    case version
    case denied
    case mismatch
    case tier
    case unknownCommand = "unknown_command"
    case rateLimited = "rate_limited"
    case noChat = "no_chat"
    case ambiguous
    case noWindow = "no_window"
    case stopped
    case notOwn = "not_own"
    case limit
    case refused
}

package struct AgentIn: Decodable, Sendable {
    package var type: String
    package var proto: Int?
    package var client: String?
    package var pass: String?
    package var service: String?
    package var allow: ServiceRequest?
    package var id: String?
    package var cmd: String?
    package var args: AgentArgs?
}

package struct AgentArgs: Codable, Sendable, Equatable {
    package var chat: String?
    package var last: Int?
    package var before: String?
    package var folder: String?
    package var query: String?
    package var archived: Bool?
    package var offset: Int?
    package var to: String?
    package var on: Bool?
    package var point: String?
    package var provider: String?
    package var model: String?
    package var mode: String?
    package var text: String?
    package var card: String?
    package var answers: [String]?
    package var deny: Bool?
    package var allow: Bool?
    package var always: Bool?
    package var at: String?
    package var timeout: Int?
    package var place: String?
    package var session: String?
    package var ask: String?
    package var path: String?
    package var silent: Bool?
    package var group: String?
    package var tabs: [String]?
    package var fold: Bool?
    package var name: String?
    package var ungroup: Bool?
    package var show: Bool?
    package var asked: Bool?
    package var window: String?
    package var report: Bool?
    package var when: String?
    package var after: String?
    package var note: String?

    package init(
        chat: String? = nil, last: Int? = nil, before: String? = nil, folder: String? = nil, query: String? = nil,
        archived: Bool? = nil, offset: Int? = nil, to: String? = nil, on: Bool? = nil
    ) {
        self.provider = nil
        self.model = nil
        self.mode = nil
        self.text = nil
        self.card = nil
        self.answers = nil
        self.deny = nil
        self.allow = nil
        self.always = nil
        self.at = nil
        self.timeout = nil
        self.place = nil
        self.session = nil
        self.ask = nil
        self.path = nil
        self.silent = nil
        self.group = nil
        self.tabs = nil
        self.fold = nil
        self.name = nil
        self.ungroup = nil
        self.show = nil
        self.asked = nil
        self.window = nil
        self.report = nil
        self.after = nil
        self.note = nil
        self.chat = chat
        self.last = last
        self.before = before
        self.folder = folder
        self.query = query
        self.archived = archived
        self.offset = offset
        self.to = to
        self.on = on
    }
}

package struct AgentWelcome: Encodable, Sendable {
    package var type = "welcome"
    package var proto = AgentProto.version
    package var caller: AgentCallerInfo
    package var tier: AgentTier
    package var commands: [String]

    package init(caller: AgentCallerInfo, tier: AgentTier, commands: [String]) {
        self.caller = caller
        self.tier = tier
        self.commands = commands
    }
}

package struct AgentCallerInfo: Codable, Sendable, Equatable {
    package var `class`: String
    package var chat: String?
    package var short: String?
    package var title: String?
    package var device: String?

    package init(`class`: String, chat: String? = nil, short: String? = nil, title: String? = nil, device: String? = nil) {
        self.`class` = `class`
        self.chat = chat
        self.short = short
        self.title = title
        self.device = device
    }
}

package struct AgentBye: Encodable, Sendable {
    package var type = "bye"
    package var code: AgentCode
    package var message: String

    package init(code: AgentCode, message: String) {
        self.code = code
        self.message = message
    }
}

package struct AgentResult<Data: Encodable & Sendable>: Encodable, Sendable {
    package var type = "result"
    package var id: String
    package var ok: Bool
    package var data: Data?
    package var code: AgentCode?
    package var message: String?

    package init(id: String, ok: Bool, data: Data? = nil, code: AgentCode? = nil, message: String? = nil) {
        self.id = id
        self.ok = ok
        self.data = data
        self.code = code
        self.message = message
    }
}

package struct AgentEvent: Encodable, Sendable {
    package var type = "event"
    package var id: String
    package var chat: String
    package var event: String
    package var row: AgentRow?
    package var state: String?

    package init(id: String, chat: String, event: String, row: AgentRow? = nil, state: String? = nil) {
        self.id = id
        self.chat = chat
        self.event = event
        self.row = row
        self.state = state
    }
}

package struct AgentEmpty: Encodable, Sendable {
    package init() {}
}

package struct AgentWhoami: Encodable, Sendable {
    package var caller: AgentCallerInfo
    package var tier: AgentTier
    package var proto = AgentProto.version

    package init(caller: AgentCallerInfo, tier: AgentTier) {
        self.caller = caller
        self.tier = tier
    }
}

package struct AgentCaps: Encodable, Sendable {
    package var tier: AgentTier
    package var commands: [String]

    package init(tier: AgentTier, commands: [String]) {
        self.tier = tier
        self.commands = commands
    }
}

package struct AgentChat: Encodable, Sendable, Equatable {
    package var id: String
    package var short: String
    package var title: String
    package var provider: String
    package var folder: String?
    package var window: String
    package var state: String
    package var mode: String
    package var modeLabel: String?
    package var planOn: Bool?
    package var model: String?
    package var queued: Int
    package var cards: Int
    package var own: Bool?
    package var alwaysAllowed: Bool?
    package var openedBy: String?
    package var mine: Bool?
    package var device: String?

    package init(
        id: String, short: String, title: String, provider: String, folder: String?, window: String, state: String, mode: String, modeLabel: String? = nil, planOn: Bool? = nil,
        model: String? = nil, queued: Int, cards: Int, own: Bool? = nil, alwaysAllowed: Bool? = nil, openedBy: String? = nil, mine: Bool? = nil, device: String? = nil
    ) {
        self.id = id
        self.short = short
        self.title = title
        self.provider = provider
        self.folder = folder
        self.window = window
        self.state = state
        self.mode = mode
        self.modeLabel = modeLabel
        self.planOn = planOn
        self.model = model
        self.queued = queued
        self.cards = cards
        self.own = own
        self.alwaysAllowed = alwaysAllowed
        self.openedBy = openedBy
        self.mine = mine
        self.device = device
    }
}

package struct AgentChatDetail: Encodable, Sendable {
    package var chat: AgentChat
    package var session: String?
    package var effort: String?
    package var context: Context?
    package var rows: Int
    package var pending: [AgentCard]

    package struct Context: Encodable, Sendable, Equatable {
        package var used: Int
        package var window: Int?
        package var pct: Int?

        package init(used: Int, window: Int? = nil, pct: Int? = nil) {
            self.used = used
            self.window = window
            self.pct = pct
        }
    }

    package init(chat: AgentChat, session: String? = nil, effort: String? = nil, context: Context? = nil, rows: Int, pending: [AgentCard]) {
        self.chat = chat
        self.session = session
        self.effort = effort
        self.context = context
        self.rows = rows
        self.pending = pending
    }
}

package struct AgentRow: Encodable, Sendable, Equatable {
    package var id: String
    package var kind: String
    package var turn: String?
    package var text: String?
    package var textLen: Int?
    package var tool: Tool?
    package var agent: String?
    package var done: Bool
    package var error: Bool?
    package var stopped: Bool?

    package struct Tool: Encodable, Sendable, Equatable {
        package var name: String
        package var summary: String?
        package var path: String?
        package var input: String?
        package var result: String?

        package init(name: String, summary: String? = nil, path: String? = nil, input: String? = nil, result: String? = nil) {
            self.name = name
            self.summary = summary
            self.path = path
            self.input = input
            self.result = result
        }
    }

    package init(id: String, kind: String, turn: String? = nil, text: String? = nil, textLen: Int? = nil, tool: Tool? = nil, agent: String? = nil, done: Bool, error: Bool? = nil, stopped: Bool? = nil) {
        self.id = id
        self.kind = kind
        self.turn = turn
        self.text = text
        self.textLen = textLen
        self.tool = tool
        self.agent = agent
        self.done = done
        self.error = error
        self.stopped = stopped
    }
}

package struct AgentRows: Encodable, Sendable {
    package var chat: String
    package var rows: [AgentRow]
    package var more: Bool

    package init(chat: String, rows: [AgentRow], more: Bool) {
        self.chat = chat
        self.rows = rows
        self.more = more
    }
}

package struct AgentCard: Encodable, Sendable, Equatable {
    package var chat: String
    package var chatShort: String
    package var chatTitle: String
    package var id: String
    package var kind: String
    package var title: String
    package var detail: String?
    package var body: String?
    package var questions: [Question]?

    package struct Question: Encodable, Sendable, Equatable {
        package var text: String
        package var options: [String]

        package init(text: String, options: [String]) {
            self.text = text
            self.options = options
        }
    }

    package init(chat: String, chatShort: String, chatTitle: String, id: String, kind: String, title: String, detail: String? = nil, body: String? = nil, questions: [Question]? = nil) {
        self.chat = chat
        self.chatShort = chatShort
        self.chatTitle = chatTitle
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.body = body
        self.questions = questions
    }
}

package struct AgentCards: Encodable, Sendable {
    package var cards: [AgentCard]

    package init(cards: [AgentCard]) {
        self.cards = cards
    }
}

package struct AgentChats: Encodable, Sendable {
    package var chats: [AgentChat]
    package var windows: [AgentWindow]?

    package init(chats: [AgentChat], windows: [AgentWindow]? = nil) {
        self.chats = chats
        self.windows = windows
    }
}

package struct AgentWindow: Encodable, Sendable, Equatable {
    package struct Group: Encodable, Sendable, Equatable {
        package var name: String
        package var by: String
        package var folded: Bool?
        package var tabs: [String]

        package init(name: String, by: String, folded: Bool?, tabs: [String]) {
            self.name = name
            self.by = by
            self.folded = folded
            self.tabs = tabs
        }
    }

    package var name: String
    package var folder: String?
    package var minimised: Bool?
    package var selected: String?
    package var tabs: [String]
    package var groups: [Group]?
    package var other: [String: String]?
    package var here: Bool?
    package var device: String?

    package init(
        name: String, folder: String? = nil, minimised: Bool? = nil, selected: String?, tabs: [String], groups: [Group]?, other: [String: String]?,
        here: Bool?, device: String? = nil
    ) {
        self.name = name
        self.folder = folder
        self.minimised = minimised
        self.selected = selected
        self.tabs = tabs
        self.groups = groups
        self.other = other
        self.here = here
        self.device = device
    }
}

package struct AgentSession: Encodable, Sendable {
    package var id: String
    package var provider: String
    package var title: String
    package var updated: String
    package var archived: Bool
    package var open: Bool
    package var short: String

    package init(id: String, provider: String, title: String, updated: String, archived: Bool, open: Bool, short: String? = nil) {
        self.id = id
        self.short = short ?? ShortID.of(id)
        self.provider = provider
        self.title = title
        self.updated = updated
        self.archived = archived
        self.open = open
    }
}

package struct AgentHistory: Encodable, Sendable {
    package var folder: String
    package var sessions: [AgentSession]
    package var more: Bool

    package init(folder: String, sessions: [AgentSession], more: Bool) {
        self.folder = folder
        self.sessions = sessions
        self.more = more
    }
}

package struct AgentOptions: Encodable, Sendable {
    package struct Model: Encodable, Sendable {
        package var id: String
        package var name: String
        package var efforts: [String]

        package init(id: String, name: String, efforts: [String]) {
            self.id = id
            self.name = name
            self.efforts = efforts
        }
    }

    package struct Mode: Encodable, Sendable {
        package var id: String
        package var label: String
        package var allowed: Bool

        package init(id: String, label: String, allowed: Bool) {
            self.id = id
            self.label = label
            self.allowed = allowed
        }
    }

    package var chat: String
    package var models: [Model]
    package var model: String?
    package var effort: String?
    package var modes: [Mode]
    package var mode: String
    package var fast: Bool?

    package init(chat: String, models: [Model], model: String? = nil, effort: String? = nil, modes: [Mode], mode: String, fast: Bool? = nil) {
        self.chat = chat
        self.models = models
        self.model = model
        self.effort = effort
        self.modes = modes
        self.mode = mode
        self.fast = fast
    }
}

package struct AgentWaited: Encodable, Sendable {
    package var chat: String
    package var state: String
    package var answer: String?
    package var cards: Int
    package var timedOut: Bool

    package init(chat: String, state: String, answer: String? = nil, cards: Int, timedOut: Bool) {
        self.chat = chat
        self.state = state
        self.answer = answer
        self.cards = cards
        self.timedOut = timedOut
    }
}

package struct AgentAskSent: Encodable, Sendable {
    package var chat: String
    package var ask: String
    package var message: String

    package init(chat: String, ask: String, message: String) {
        self.chat = chat
        self.ask = ask
        self.message = message
    }
}

package struct AgentAskWaited: Encodable, Sendable {
    package var ask: String
    package var state: String
    package var answer: String?
    package var file: String?
    package var timedOut: Bool

    package init(ask: String, state: String, answer: String? = nil, file: String? = nil, timedOut: Bool) {
        self.ask = ask
        self.state = state
        self.answer = answer
        self.file = file
        self.timedOut = timedOut
    }
}

package struct AgentFetched: Encodable, Sendable {
    package var file: String
    package var message: String

    package init(file: String, message: String) {
        self.file = file
        self.message = message
    }
}

package struct AgentReminders: Encodable, Sendable {
    package struct Reminder: Encodable, Sendable {
        package var chat: String
        package var short: String
        package var title: String
        package var at: String
        package var shown: String
        package var due: String
        package var note: String?
        package var by: String?

        package init(chat: String, short: String, title: String, at: String, shown: String, due: String, note: String?, by: String?) {
            (self.chat, self.short, self.title, self.at, self.shown, self.due, self.note, self.by) = (chat, short, title, at, shown, due, note, by)
        }
    }

    package var reminders: [Reminder]
    package init(reminders: [Reminder]) { self.reminders = reminders }
}

package struct AgentDone: Encodable, Sendable {
    package var chat: String
    package var message: String
    package var short: String? = nil

    package init(chat: String, message: String, short: String? = nil) {
        self.chat = chat
        self.message = message
        self.short = short
    }
}
