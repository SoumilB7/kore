import AgentTools
import Foundation

/// The agent channel's messages (`z-docs/agent-protocol.md`): one JSON object per line, each way.
/// A caller says `hello` first; every line after it is a command, answered by one `result` with
/// its id (and, for `tx.follow`, `event` lines carrying that id until it's closed).
package enum AgentProto {
    package static let version = 1
    /// The longest line Kore reads; a longer one ends the connection.
    package static let lineMax = 64 * 1024
    /// How long a new connection has to say hello.
    package static let helloWithin: TimeInterval = 5
}

/// A chat's Kore access, lowest first. Each adds to the one before (`kore-access.html`); step 1
/// serves Watch's reads, and the higher tiers hold the same reads until their commands exist.
package enum AgentTier: String, Codable, Sendable, CaseIterable, Comparable {
    case off, watch, own, drive, device, full

    package static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

/// A command and the lowest tier that may run it.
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
    /// Until a chat's turn ends or a card asks: its answer and state.
    package static let wait = Self(name: "chat.wait", tier: .watch)
    /// The chats' pending reminders, as their tabs show them.
    package static let reminders = Self(name: "reminders.list", tier: .watch)

    // Own: the caller's own chat. Each changes it as its composer would; a mode only downwards.
    package static let options = Self(name: "chat.options", tier: .own)
    package static let rename = Self(name: "chat.rename", tier: .own)
    package static let model = Self(name: "chat.model", tier: .own)
    package static let effort = Self(name: "chat.effort", tier: .own)
    package static let fast = Self(name: "chat.fast", tier: .own)
    /// "Allow commands in Plan" on or off: on ranks like Auto (`Chat.arsenalPlanAllow`).
    package static let planAllow = Self(name: "chat.planallow", tier: .own)
    package static let mode = Self(name: "chat.mode", tier: .own)
    package static let compact = Self(name: "chat.compact", tier: .own)
    /// Its auto-compact point, as the context wheel sets it: 50, 60, 70, 80, 90 or off.
    package static let autoCompact = Self(name: "chat.autocompact", tier: .own)
    /// A chat's one reminder, set or cleared: the caller's own at any tier (Off too, `atOff`);
    /// another it drives (Window in its window, Workspace in any), on another device with Device
    /// (`remindable`).
    package static let remind = Self(name: "chat.remind", tier: .watch)
    package static let unremind = Self(name: "chat.unremind", tier: .watch)

    // Window (`own`) and up (the owner, 2026-12-04): chats at or below the caller's mode, in its
    // window at Window, in any window at Workspace (`drive`); Device (`device`) adds what crosses
    // devices (a file, a reminder, an archive, another folder's window). Its changes (model, mode,
    // …) reach the same chats.
    package static let new = Self(name: "chat.new", tier: .own)
    /// A fork of a chat it reaches, in a tab of its own: a new chat for the limits.
    package static let fork = Self(name: "chat.fork", tier: .own)
    package static let send = Self(name: "chat.send", tier: .own)
    package static let stop = Self(name: "chat.stop", tier: .own)
    package static let showTab = Self(name: "tab.show", tier: .own)
    package static let answer = Self(name: "cards.answer", tier: .own)
    /// A past chat opened as History opens it: a new chat for the limits.
    package static let open = Self(name: "chat.open", tier: .own)
    /// A chat closed as its tab's close closes it, named by its id only.
    package static let close = Self(name: "chat.close", tier: .own)
    /// A chat archived (its tab closed first, when open) and put back in History, named by its id
    /// only (the owner via Kore-main, 2026-12-01): any chat at or below its mode, in its window
    /// at Window, in any at Workspace (`AgentChannel.archiveChat`).
    package static let archive = Self(name: "chat.archive", tier: .own)
    package static let unarchive = Self(name: "chat.unarchive", tier: .own)
    /// A whole window closed (the owner via Kore-main, for 0.3.12), named by its name or folder:
    /// Window and Workspace one all of whose tabs the caller opened (or none), Device any,
    /// a box's too; refused while anything in it would be lost; never the caller's own or the last
    /// (`AgentChannel.closeWindow`).
    package static let closeWindow = Self(name: "window.close", tier: .own)
    /// Chat to chat (the owner, 2026-11-17): a question to another chat at Window or above in its
    /// window (Workspace for another window's), queued as its next message; that chat's answer to
    /// one; a file from an open folder into the inbox (Window: its window's folder).
    package static let ask = Self(name: "chat.ask", tier: .own)
    package static let reply = Self(name: "chat.reply", tier: .own)
    package static let fetch = Self(name: "file.fetch", tier: .own)
    /// The caller's window's tabs and groups arranged: layout only, so Window's
    /// (the owner via Kore-main, 2026-11-24).
    package static let arrange = Self(name: "tabs.arrange", tier: .own)

    package static let all: [Self] = [
        whoami, caps, chats, show, read, follow, unfollow, cards, history, wait, reminders, options, rename, model, effort, fast, planAllow, mode, compact,
        autoCompact, remind, unremind, arrange, archive, unarchive, closeWindow, new, fork, send, stop, showTab, answer, open, close, ask, reply, fetch,
    ]

    /// Why `tier` may not run `name`; nil when it may.
    package static func refusal(_ name: String, tier: AgentTier, among commands: [Self] = all) -> AgentCode? {
        guard let command = commands.first(where: { $0.name == name }) else { return .unknownCommand }
        return command.tier <= tier ? nil : .tier
    }

    /// What a chat at Off may run (the owner via Kore-main, 2026-11-30): its own reminder set,
    /// cleared or read, and nothing else; on another chat each is Off's refusal.
    package static let atOff: [Self] = [reminders, remind, unremind]

    /// What `tier` may run, in the order above.
    package static func allowed(_ tier: AgentTier) -> [Self] { tier == .off ? [] : all.filter { $0.tier <= tier } }
}

/// Why Kore said no, as `code` on a failed result or a `bye`.
package enum AgentCode: String, Codable, Sendable {
    /// The first line wasn't a hello, or a line wasn't JSON.
    case invalid
    /// A hello for another major version.
    case version
    /// The caller isn't a chat that has Kore access (and external callers aren't served yet).
    case denied
    /// The pass and the process tree name different chats, or the pass names none.
    case mismatch
    /// Above the caller's tier.
    case tier
    case unknownCommand = "unknown_command"
    case rateLimited = "rate_limited"
    case noChat = "no_chat"
    case ambiguous
    case noWindow = "no_window"
    /// Agent control was stopped, or this chat's access turned off.
    case stopped
    /// Own reaches only the caller's own chat; Drive, chats at or below its mode in its window.
    case notOwn = "not_own"
    /// Over Drive's limits: sends a minute, new chats an hour, chats it made open at once.
    case limit
    /// The chat can't take that now, or only the user may do it (raising a mode).
    case refused
}

// MARK: Lines in

package struct AgentIn: Decodable, Sendable {
    package var type: String
    package var proto: Int?
    package var client: String?
    package var pass: String?
    /// A service's hello (`kore send --as`): its grant's name, its pass in `pass`.
    package var service: String?
    /// `kore allow <name> --service …`: the request, answered once the owner has on the card.
    package var allow: ServiceRequest?
    package var id: String?
    package var cmd: String?
    package var args: AgentArgs?
}

/// Every command's arguments: each reads the ones it takes.
package struct AgentArgs: Codable, Sendable, Equatable {
    /// A chat: its id, short id, a unique part of its title, or `.` for the caller's own.
    package var chat: String?
    /// Rows to read (`tx.read`, `tx.follow`), and the row to read back from.
    package var last: Int?
    package var before: String?
    /// `history.list` and `chat.open`: the folder asked for: the caller's own chat's, or with Workspace
    /// any folder a Kore window on this Mac has open. `chat.new`: another folder's
    /// window, opened if none is (Device).
    package var folder: String?
    package var query: String?
    package var archived: Bool?
    package var offset: Int?
    /// Own's: what to set (`chat.rename`'s name, `chat.model`'s model, `chat.effort`'s level,
    /// `chat.mode`'s mode), and `chat.fast` and `chat.planallow` on or off.
    package var to: String?
    package var on: Bool?
    /// `chat.autocompact`: the point, "50" to "90" or "off".
    package var point: String?
    /// Drive's: `chat.new`'s CLI (`claude`, `codex`), model and mode; a message (`chat.new`'s first,
    /// `chat.send`'s); `cards.answer`'s card, an answer per question, or deny.
    package var provider: String?
    package var model: String?
    package var mode: String?
    package var text: String?
    package var card: String?
    package var answers: [String]?
    package var deny: Bool?
    /// `cards.answer`: a card allowed once, or its plan approved (any Act tier, in reach).
    package var allow: Bool?
    /// `cards.answer`: Always allow, where the card offers it (any Act tier, in reach).
    package var always: Bool?
    /// `chat.fork`: the user message to fork from (its row id, or its text or a part only it
    /// has); none forks at the end. `chat.wait`: seconds to wait, 300 at most.
    package var at: String?
    package var timeout: Int?
    /// `chat.new` from a chat on a box: `box` (its box and folder, the default) or `mac`.
    package var place: String?
    /// `chat.open`: the past chat's session id, or the start of it only one has.
    package var session: String?
    /// `chat.reply` and `chat.wait`: an ask's id, as `chat.ask` answered it.
    package var ask: String?
    /// `file.fetch` and `chat.reply`: a file, `device:path` or a path on the caller's device.
    package var path: String?
    /// `chat.new`, `chat.open` and `chat.send`'s wake: the tab made or opened without being put in
    /// front, its window left where it is and Kore not activated.
    package var silent: Bool?
    /// Tab groups and the strip (the owner via Kore-main, 2026-11-24): `chat.new`, `chat.open` and
    /// `chat.fork`'s group for the tab; `tabs.arrange`'s tabs, group, place (`to`), fold, name, end
    /// of the group, tab shown, and whether the user asked for a change to their own group.
    /// `chats.list`: one window only; `window.close`: the window closed.
    package var group: String?
    package var tabs: [String]?
    package var fold: Bool?
    package var name: String?
    package var ungroup: Bool?
    package var show: Bool?
    package var asked: Bool?
    package var window: String?
    /// `chat.send` and `chat.new`: false, no report back once that chat's work on the message ends.
    package var report: Bool?
    /// `chat.send` and `chat.ask`: "now" (to the chat's CLI at once) or "queue" (the default: Kore
    /// holds it until that chat's work ends).
    package var when: String?
    /// `chat.remind`: when, as a span from now ("45m", "2h") or (`at`) a clock or ISO time; its note.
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

// MARK: Lines out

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
    /// `chat` or `external`.
    package var `class`: String
    package var chat: String?
    package var short: String?
    package var title: String?
    /// The device the caller's chat runs on, by Kore's id (lowercase): this Mac's or a box's
    /// (F13); absent while it isn't known.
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
    /// The `tx.follow` it belongs to.
    package var id: String
    package var chat: String
    /// `row` (new or changed), `state` (the chat's status changed) or `gone` (the chat closed).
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

/// Nothing to say beyond `ok`.
package struct AgentEmpty: Encodable, Sendable {
    package init() {}
}

// MARK: Values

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
    /// The window's folder, home-relative; absent for a chat on another device than the caller's,
    /// below Device (F21, as `AgentWindow.folder`).
    package var folder: String?
    package var window: String
    /// `working`, `idle`, `needs-you`, `failed` or `stuck`.
    package var state: String
    package var mode: String
    package var modeLabel: String?
    package var planOn: Bool?
    package var model: String?
    package var queued: Int
    package var cards: Int
    /// The caller's own chat.
    package var own: Bool?
    /// Told Always allow on a card since its CLI started: a chat not told so doesn't drive it.
    package var alwaysAllowed: Bool?
    /// The short id of the chat whose agent opened its tab (open now), until the user took it over.
    package var openedBy: String?
    /// The caller opened it: its own to keep tidy.
    package var mine: Bool?
    /// The device it runs on, by Kore's id (lowercase): a chat is named by it and its id, never by
    /// a box's alias or host name (F13); absent while it isn't known.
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
    /// `user`, `answer`, `thinking`, `plan`, `tool`, `agent`, `notice`, `peer`, `divider`, `mode`, `summary`.
    package var kind: String
    package var turn: String?
    package var text: String?
    /// The whole text's length, when `text` was cut.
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
    /// Rows before the first one here.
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
    /// `permission`, `questions`, `plan`, `planReady` or `signIn`.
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
    /// Each window's strip: its tabs once each, by id, and its groups as lists of those ids.
    package var windows: [AgentWindow]?

    package init(chats: [AgentChat], windows: [AgentWindow]? = nil) {
        self.chats = chats
        self.windows = windows
    }
}

/// A window's strip as an agent reads it: a chat's tab by its chat's short id, any other tab by a
/// tab id named in `other`; the tab in front; its groups, `by` `user` or the short id of the chat
/// that made one; `here`, the caller's own window (the one `tabs.arrange` acts on).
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
    /// Its folder ("~/Code/OnFinance"; a box window's "mybox:~/app").
    package var folder: String?
    /// Minimised to the Dock: still open, its chats too.
    package var minimised: Bool?
    package var selected: String?
    package var tabs: [String]
    package var groups: [Group]?
    package var other: [String: String]?
    package var here: Bool?
    /// The device it's on, by Kore's id (lowercase): this Mac's or a box's (F13).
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
    /// ISO 8601.
    package var updated: String
    package var archived: Bool
    /// Open in a tab now.
    package var open: Bool
    /// Its short id, its own among the folder's History (`ShortID`): what `kore open` takes.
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

/// What Own may set on a chat now.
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
        /// At or below the chat's mode now.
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

/// What a change did, in a line.
/// `chat.wait`: how the chat stands when the wait ended, and its last answer.
package struct AgentWaited: Encodable, Sendable {
    package var chat: String
    /// `idle`, `needs-you` (a card asks), `failed`, `stuck`, or `working` when it timed out.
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

/// `chat.ask`: the ask's id, for `chat.wait`, and the chat asked.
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

/// `chat.wait` on an ask: `answered`, `waiting` (timed out), or `expired`, with the answer and
/// where its file landed.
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

/// `file.fetch`: where the copy landed.
package struct AgentFetched: Encodable, Sendable {
    package var file: String
    package var message: String

    package init(file: String, message: String) {
        self.file = file
        self.message = message
    }
}

/// `reminders.list`: each readable chat's pending reminder.
package struct AgentReminders: Encodable, Sendable {
    package struct Reminder: Encodable, Sendable {
        package var chat: String
        package var short: String
        package var title: String
        /// ISO 8601, and as a person reads it ("17:30", "in 45 min" or "due").
        package var at: String
        package var shown: String
        package var due: String
        package var note: String?
        /// The chat that set it; nil: the user.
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
    /// `chat.new`: the new chat's short id, for the next command.
    package var short: String? = nil

    package init(chat: String, message: String, short: String? = nil) {
        self.chat = chat
        self.message = message
        self.short = short
    }
}
