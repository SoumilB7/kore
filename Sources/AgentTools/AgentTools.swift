import Foundation

/// Kore's `kore_app` tools as an MCP server lists them: one list for `kore mcp` on the Mac and
/// `kore-host mcp` on a box, so a chat's agent sees the same tools wherever its CLI runs. Each tool
/// is one command on Kore's agent channel (`z-docs/agent-protocol.md`); Kore decides every call
/// by the chat's Arsenal tier. Foundation only: `kore` stays small and starts fast.
package enum AgentTools {
    package typealias Object = [String: Any]

    package struct Tool: Sendable {
        package let name: String
        package let command: String
        package let description: String
        /// Argument name, JSON type, description.
        package let args: [(String, String, String)]
        package let required: [String]
    }

    static let chatArg = ("chat", "string", "The chat: its title (any part only it has), its short id, or . for this chat.")
    /// Own's tools: this chat, or with Drive another chat it reaches.
    static let ownChatArg = ("chat", "string", "Default: this chat. Another at or below this chat's mode (title, short id): in this window with Window, any with Workspace.")

    /// The chat a reminder is for: Own's reach, and Device's for another device's chat.
    static let remindChatArg = (
        "chat", "string", "Default: this chat (works with Arsenal off). Another at or below this chat's mode (title, short id): in this window with Window, any with Workspace; one on another device needs Device."
    )

    /// A message's sender told once that chat's work on it ends, unless false (`arsenalReportDone`).
    static let reportArg = (
        "report", "boolean",
        "false: no message from Kore once that chat finishes this one (default: one, when its work on it ends, if nothing was sent to it after)."
    )
    /// How a message goes (the owner via Kore-main, 2026-12-03): queue by default.
    static let whenArg = (
        "when", "string",
        "queue (default): Kore holds it until that chat's work ends (its turn, background work, cards), then sends it; it survives a relaunch or a closed tab. now: to its CLI at once, into its running turn as that CLI takes one."
    )
    /// A tab made or opened without coming to the front (`--silent`).
    static let silentArg = (
        "silent", "boolean",
        "true when the user won't watch this tab now: the tab isn't selected, its window isn't brought forward, Kore isn't activated. " + silentGuide
    )

    /// When a chat opens tabs silently: its own call, from what the user asked (the owner, 2026-11-23).
    package static let silentGuide =
        "Silent for several chats, background workers, fan-out, or tabs the user didn't ask to look at; in front for one chat the user wants to see or read. Unclear: one chat in front, several silent."


    /// The tab a chat opens, put in a group of its window (the owner via Kore-main, 2026-11-24).
    static let groupArg = ("group", "string", "Put its tab in this tab group, joined or made.")

    /// Where a tab a chat opens goes (the owner via Kore-main, 2026-11-30): beside the chat by default.
    static let toArg = ("to", "string", "Where its tab goes: start, end, before:<tab|group> or after:<tab|group> (default: beside this chat).")

    /// A chat on a box opens its new chats on that box, in its folder; `place` opens one on the Mac.
    static let placeArg = (
        "place", "string",
        "box (default: this chat's box and folder) or mac: the Mac window of the folder this one syncs with, or with folder, that open Mac window (its path or name). Refused otherwise, with the open Mac windows; Device only."
    )

    /// Every tool, in the order an agent reads them. `box`: as a chat on a box sees them.
    package static func tools(box: Bool = false) -> [Tool] {
        guard box else { return all }
        return all.map { tool in
            guard tool.command == "chat.new" else { return tool }
            return Tool(name: tool.name, command: tool.command, description: tool.description, args: tool.args + [placeArg], required: tool.required)
        }
    }

    package static func tool(_ name: String, box: Bool = false) -> Tool? { tools(box: box).first { $0.name == name } }

    static let all: [Tool] = [
        Tool(name: "kore_whoami", command: "agent.whoami", description: "Who Kore sees calling (this chat or an outside tool) and its Kore access tier.", args: [], required: []),
        Tool(name: "kore_caps", command: "agent.caps", description: "The Kore commands this caller's access allows.", args: [], required: []),
        Tool(
            name: "kore_list_chats", command: "chats.list",
            description: "List the chats open in Kore (its tabs): id, title, CLI, folder, state (working, idle, needs-you), mode, model, waiting cards, the chat that opened it (openedBy; mine: this one did); and each window's tab order, front tab and tab groups.",
            args: [("window", "string", "Only this window.")], required: []),
        Tool(
            name: "kore_show_chat", command: "chat.show", description: "One chat in detail: state, model, effort, context use, waiting cards.",
            args: [chatArg], required: ["chat"]),
        Tool(
            name: "kore_read_chat", command: "tx.read", description: "Read a chat's transcript, newest last, a page at a time.",
            args: [
                chatArg, ("last", "integer", "How many rows (default 20, at most 200)."),
                ("before", "string", "A row id: read the rows before it (the next page back)."),
            ], required: ["chat"]),
        Tool(
            name: "kore_pending", command: "cards.list",
            description: "Cards waiting on the user across chats (permissions, questions, plans). Read only: only the user answers them.",
            args: [("chat", "string", "Only this chat's cards.")], required: []),
        Tool(
            name: "kore_history", command: "history.list", description: "A Kore window's past chats, newest first.",
            args: [
                ("folder", "string", "The window's folder (default: this chat's window; another open folder's with Workspace)."), ("query", "string", "Words the title holds."),
                ("archived", "boolean", "Archived chats instead."), ("offset", "integer", "Skip this many (pages of 50)."),
            ], required: []),
        Tool(
            name: "kore_reminders", command: "reminders.list",
            description: "The open chats' reminders: when, what for, and who set it (a chat, or the user). With Arsenal off, this chat's only.", args: [], required: []),
        Tool(
            name: "kore_options", command: "chat.options",
            description: "A chat's models, efforts and modes, and which modes it may lower to (Window; another chat in this window too, in any with Workspace).", args: [ownChatArg], required: []),
        Tool(name: "kore_rename", command: "chat.rename", description: "Rename this chat or another in this window (Window), or in any window (Workspace).", args: [ownChatArg, ("to", "string", "The new name.")], required: ["to"]),
        Tool(
            name: "kore_set_model", command: "chat.model",
            description: "Switch a chat's model to one its CLI lists (kore_options): this chat or another in this window (Window), or in any window (Workspace). A Codex chat takes Codex models.",
            args: [ownChatArg, ("to", "string", "The model's id or name, written loosely (\"gpt 6 sol\"); a one-letter typo is forgiven when only one model is that close.")], required: ["to"]),
        Tool(
            name: "kore_set_effort", command: "chat.effort", description: "Set a chat's effort to a level its model offers: this chat or another in this window (Window), or in any window (Workspace).",
            args: [ownChatArg, ("to", "string", "The level.")], required: ["to"]),
        Tool(
            name: "kore_set_fast", command: "chat.fast", description: "Turn a chat's fast mode on or off: this chat or another in this window (Window), or in any window (Workspace).",
            args: [ownChatArg, ("on", "boolean", "On or off.")], required: ["on"]),
        Tool(
            name: "kore_set_plan_allow", command: "chat.planallow",
            description: "Turn a chat's Allow commands in Plan on or off: while planning, Kore allows its commands itself, except what Auto would stop (those still ask). It ranks like Auto, so on is for this chat at Auto or above, or another from Auto or above, in this window (Window) or any (Workspace); off always.",
            args: [ownChatArg, ("on", "boolean", "On or off.")], required: ["on"]),
        Tool(
            name: "kore_lower_mode", command: "chat.mode",
            description: "Lower a chat's mode, to one kore_options marks allowed: this chat or another in this window (Window), or in any window (Workspace). Only the user raises a mode.",
            args: [ownChatArg, ("to", "string", "The mode's id or label.")], required: ["to"]),
        Tool(
            name: "kore_set_compact", command: "chat.autocompact",
            description: "Set a chat's auto-compact point, as its context wheel does: this chat or another in this window (Window), or in any window (Workspace).",
            args: [ownChatArg, ("point", "string", "50, 60, 70, 80 or 90 (percent of the context), or off.")], required: ["point"]),
        Tool(
            name: "kore_remind", command: "chat.remind",
            description: "Set a chat's reminder (a timer): when it's due, its tab shows a dot for the user to come and check it. Nothing is sent to the chat and no agent wakes. When the user asks for a timer on this chat, pick when from your own ETA for the work: the time you expect it to need them next. One per chat: a new one replaces the one an agent set; the user's own stays. 1 min to 7 days off. This chat at any tier, Arsenal off too; another in this window (Window) or any (Workspace); one on another device (Device).",
            args: [
                remindChatArg, ("after", "string", "How long from now: 45m, 2h, 1h30m, 1d."),
                ("at", "string", "Or when: a time on this Mac's clock (17:30, 5pm: the next one), or an ISO time (2026-12-01T09:00)."),
                ("note", "string", "What it's for, one line (200 characters at most); its tip shows it."),
            ], required: []),
        Tool(
            name: "kore_remind_clear", command: "chat.unremind",
            description: "Clear the reminder an agent set on a chat; the user's own stays. This chat at any tier, Arsenal off too; another in this window (Window) or any (Workspace); one on another device (Device).",
            args: [remindChatArg], required: []),
        Tool(name: "kore_compact", command: "chat.compact", description: "Compact this chat or another in this window once its turn ends (Window), or one in any window (Workspace).", args: [ownChatArg], required: []),
        Tool(
            name: "kore_new_chat", command: "chat.new",
            description: "Open a new chat in a new Kore tab, in front, beside this chat in this window (or another folder's with folder), and send it a first message if given. Use when the user asks for another tab, chat or agent. It starts at this chat's mode or lower, with its own Arsenal off. Returns its short id for kore_send. It's yours to tidy: reuse it while idle, close it once done. silent: true when the user won't watch it now (Window; folder: Device).",
            args: [
                ("provider", "string", "claude or codex (default: this chat's)."),
                ("model", "string", "A model the CLI lists, by id or name, written loosely (\"gpt 6 sol\" is gpt-6-sol). Default: the CLI's."),
                ("mode", "string", "A mode at or below this chat's (default: the CLI's usual one, capped)."), ("text", "string", "The first message."),
                ("folder", "string", "Another folder's window, opened if none is: an existing folder on this chat's device (~ and links resolved), or device:path on a connected box Kore has (Device)."),
                silentArg, groupArg, toArg, reportArg,
            ], required: []),
        Tool(
            name: "kore_fork", command: "chat.fork",
            description: "Fork a chat into a new Kore tab, in front, carrying its conversation (to a message with at, else all of it), in that chat's mode, its Arsenal off, and send it a message if given. Counts as a new chat (Window: one in this window; Workspace: any).",
            args: [
                ("chat", "string", "The chat to fork: . for this one, or another it reaches (title, short id)."),
                ("at", "string", "Fork before this user message: -N for the Nth from the end (-1 the last, as the chat's message scroller counts), its row id (kore_read_chat) or its text. Default: after the last answer."),
                ("provider", "string", "claude or codex: fork into the other CLI, carrying the whole conversation (no at). Default: the chat's own."),
                ("model", "string", "A model the fork's CLI lists (default: the chat's, or that CLI's usual)."), ("text", "string", "A message to send the fork."),
                groupArg, toArg,
            ], required: ["chat"]),
        Tool(
            name: "kore_wait", command: "chat.wait",
            description: "Wait until another chat's current turn ends, or a card asks the user: returns its state and last answer. Use after kore_send or kore_new_chat to get the reply (Read).",
            args: [
                chatArg, ("ask", "string", "Instead of a chat: an ask this chat made (kore_ask's id); returns its answer and where its file landed."),
                ("timeout", "integer", "Seconds, 300 at most (default 300)."),
            ], required: []),
        Tool(
            name: "kore_send", command: "chat.send",
            description: "Send a message to another chat, as the user would type it: held in Kore's queue while it works (when: now sends it into its running turn). It shows who sent it. A chat that isn't open (closed, or in History) is opened first, as kore_open_chat opens it, then sent; a title several past chats share is refused with their ids. Only chats at this chat's mode or lower, in this window (Window) or any (Workspace).",
            args: [
                ("chat", "string", "The chat: its title (any part only it has), its short id, its CLI session id (or the start of it), or a past chat's id from kore_history."),
                ("text", "string", "The message. A \"/\" command that chat's CLI has goes too, except sign-in, account, permission and settings ones (mode and model: their own tools); never a \"!\" line."),
                ("folder", "string", "Look only in this folder's window, as kore_history names one (default: open chats anywhere, then this chat's window's History). Past chats wake only in this chat's own folder."),
                silentArg, reportArg, whenArg,
            ], required: ["chat", "text"]),
        Tool(name: "kore_stop", command: "chat.stop", description: "Stop another chat's turn, in this window (Window) or any (Workspace).", args: [chatArg], required: ["chat"]),
        Tool(
            name: "kore_open_chat", command: "chat.open",
            description: "Open a past chat (kore_history lists them) in a tab, in front, as History opens it; its tab if it's open already. silent: true when the user won't watch it now (Window: this window's History; Workspace: another folder's).",
            args: [("session", "string", "Its session id, or the start of it."), ("folder", "string", "Its folder (default: this chat's window)."), silentArg, groupArg, toArg],
            required: ["session"]),
        Tool(
            name: "kore_close", command: "chat.close",
            description: "Close another chat as its tab's close does. History keeps it, and kore_open_chat brings it back. By its id only (short or full), never a title. Refused while it works or anything in it would be lost. Its window's last tab closes the window with it when kore_close_window may close that window (Window: a chat in this window; Workspace: any).",
            args: [("chat", "string", "Its short id (kore_list_chats) or full id.")], required: ["chat"]),
        Tool(
            name: "kore_close_window", command: "window.close",
            description: "Close a whole window as its close button does; its chats go to History. Window and Workspace: a window whose tabs this chat all opened (none the user's or another chat's), or one with no tabs; Device: any window, a box's too. Refused while anything in it would be lost (a chat working, a card waiting, a draft or file unsent, a file unsaved, a terminal busy). Never this chat's own window or Kore's last one.",
            args: [("window", "string", "Its name or folder, as kore_list_chats shows it.")], required: ["window"]),
        Tool(
            name: "kore_archive", command: "chat.archive",
            description: "Archive a chat: an open one's tab closes, then History archives it; a past one is archived in History. Window: a chat in this window, Workspace: in any; at or below this chat's mode, the user's own too (this chat once this turn ends). By id only, never a title. Refused while it works or anything in it would be lost. Its window's last tab closes the window with it when kore_close_window may close that window.",
            args: [("chat", "string", "Its short id (kore_list_chats), full id, or a past chat's id (kore_history); . for this chat.")], required: ["chat"]),
        Tool(
            name: "kore_unarchive", command: "chat.unarchive",
            description: "Put an archived chat back in History, not opened (kore_open_chat opens it), from this window's History (Window). By its id only.",
            args: [("chat", "string", "Its id, as kore_history --archived lists it.")], required: ["chat"]),
        Tool(
            name: "kore_ask", command: "chat.ask",
            description: "Ask another chat a question. Kore sends it as that chat's next message once it's idle, marked as from this chat, and its answer comes back with kore_wait (ask) and as a line here. Both chats need Window, in one window (Workspace for another window's); by id only; one hop (a chat answering an ask can't ask); 20 an hour; ends after 30 min.",
            args: [
                ("chat", "string", "Its short id (kore_list_chats) or full id."), ("text", "string", "The question."),
                ("when", "string", "queue (default): once that chat's work ends. now: at once, into its running turn as its CLI takes one."),
            ], required: ["chat", "text"]),
        Tool(
            name: "kore_reply", command: "chat.reply",
            description: "Answer an ask this chat was asked (its id is in Kore's note with the question). A file from this chat's folder can go with it, into the asker's .kore/inbox/ (fetch's rules) (Window; an asker in another window: Workspace).",
            args: [("ask", "string", "The ask's id."), ("text", "string", "The answer."), ("path", "string", "A file in this chat's folder to send with it.")],
            required: ["ask", "text"]),
        Tool(
            name: "kore_fetch", command: "file.fetch",
            description: "Copy one file from a folder a Kore window has open (this Mac's, or a box's as device:path) into this chat's .kore/inbox/. Copies only, 50 MB at most, never a secret-looking path (.env, keys, credentials, .ssh); 50 an hour (Window: this window's folder; Workspace: any open folder; from another device, Device).",
            args: [("path", "string", "device:path (a box's name, then its path), or a path on this chat's device.")], required: ["path"]),
        Tool(name: "kore_show_tab", command: "tab.show", description: "Bring a chat's tab to the front, in this window (Window) or any (Workspace).", args: [chatArg], required: ["chat"]),
        Tool(
            name: "kore_arrange", command: "tabs.arrange",
            description: "Arrange tabs in this chat's window: group, move, fold, rename, show; never closes one. Any group folds or opens, the user's too; the user's own groups otherwise stay unless the user asked here. Returns the new order (Window).",
            args: [
                ("tabs", "array", "Tab ids (kore_list_chats), in order."),
                ("group", "string", "Group name (@<tab id>: its group): the tabs join it, made if new; \"\" takes them out."),
                ("to", "string", "start, end, before:<tab|group> or after:<tab|group>: for the tabs, else the group."),
                ("fold", "boolean", "Fold (true) or open the group: any group here, the user's too; the tab in front stays shown."), ("name", "string", "Rename the group."),
                ("ungroup", "boolean", "Dissolve the group; tabs stay put."),
                ("show", "boolean", "Select the first tab (out of a chat's group) and bring its window forward; a group alone: open it."),
                ("asked", "boolean", "The user asked here for this change to their own group or its tabs (rename, ungroup, move); folding or opening needs none."),
            ], required: []),
        Tool(
            name: "kore_answer", command: "cards.answer",
            description: "Answer another chat's card (kore_pending lists them) as the user would: allow a command or file change once, Always allow it, approve a plan, answer a question card (one answer per question), or deny any card. An Auto asks card is run once with allow or kept with always. Never a command that removes the working folder or above, a home folder or a system path, on any card, and always keeps only a rule for the one line, never a wider one (allow it once instead). A peer-hold card's messages are let in with allow, never by a chat whose own message is held. Sign-ins and secret questions stay the user's. The chat's line says this chat answered (Window: in this window; Workspace: any; Device: any device).",
            args: [
                chatArg, ("card", "string", "The card's id."), ("answers", "array", "One option label (or typed text) per question, in order."),
                ("deny", "boolean", "Deny the card instead."), ("allow", "boolean", "Allow the card once (a command, a file change), approve its plan, or let a peer-hold card's messages in."),
                ("always", "boolean", "Always allow it, where the card offers that and its rule is the one line (no wildcard)."),
            ], required: ["chat", "card"]),
    ]

    /// What the server tells the CLI about itself.
    package static let serverInstructions = """
        Kore's own controls, for when the user asks for something in Kore: open a tab with a new claude or codex \
        chat (kore_new_chat), message another chat (kore_send), list and read chats, change this chat's model. \
        They act only while the user has Arsenal on for this chat; a tool says so when it's off. \
        One works with it off: kore_remind on this chat, a timer for the user to come back to it. \
        kore_new_chat, kore_open_chat and kore_send take silent: \(silentGuide)
        Tabs: the tabs you open are yours to keep tidy, like sub-agents. Read the windows in kore_list_chats first; open in this \
        window unless the work belongs to another folder's. One chat: no group, it opens beside you. Several for one task: one \
        group named for the task (group). Join a group only if it's yours and the same work; never move, regroup or close the \
        user's tabs or groups unless they asked (folding or opening any group is fine). Reuse an idle tab you opened (kore_send) before opening another. Once its work \
        is done and you have its answer (Kore's done note says so) and have read it, archive it (kore_archive); close \
        (kore_close) keeps it in History, for one the user may want back; keep it open only if the user should read it, and \
        say so. Fold your group while it waits; archive its tabs when the task ends.
        """

    /// The tier each command needs, lowest first: wire ids (`tierName` names them).
    package static func tierNeeded(_ command: String) -> String {
        if ownCommands.contains(command) || driveCommands.contains(command) || ["tabs.arrange", "chat.archive", "chat.unarchive", "window.close"].contains(command) { return "own" }
        return "watch"
    }

    /// A reminder's: the chat's own at any tier, another's at Workspace; always the Mac's to
    /// answer, where the dot shows (a box only passes them on).
    package static let remindCommands = ["chat.remind", "chat.unremind"]

    /// What Window does to other chats in its window, and Workspace in any (the owner, 2026-12-04).
    package static let driveCommands = ["chat.new", "chat.fork", "chat.send", "chat.stop", "tab.show", "cards.answer", "chat.open", "chat.close", "chat.ask", "chat.reply", "file.fetch"]

    package static let ownCommands = ["chat.options", "chat.rename", "chat.model", "chat.effort", "chat.fast", "chat.planallow", "chat.mode", "chat.compact", "chat.autocompact"]

    /// A tier's name as the user sees it, from its wire id (`watch`, `own`, `drive`, `device`, `full`, `off`).
    package static func tierName(_ id: String) -> String {
        switch id {
        case "watch": "Read"
        case "own": "Window"
        case "drive": "Workspace"
        case "device": "Device"
        case "full": "Full"
        case "off", "": "Off"
        default: id
        }
    }

    /// How long a caller waits for Kore's answer to a command, in seconds: the same for `kore`,
    /// `kore mcp` and a box chat's calls (which add `linkMargin`). A wait holds until the chat's
    /// turn ends (`timeout`, 300 s at most); the CLI makes a fork; a file crosses to or from a box;
    /// a box's History opens its chat over the link.
    package static func answerWait(_ command: String, _ args: Object = [:]) -> Int {
        switch command {
        case "chat.wait": min(max(args["timeout"] as? Int ?? 300, 1), 300) + 15
        case "chat.fork": 75
        case "file.fetch", "chat.reply": 120
        case "chat.open": 30
        // A box's History is written over the link.
        case "chat.archive", "chat.unarchive": 30
        // A chat that isn't open is woken first: opened, its CLI started, then sent.
        case "chat.send": 60
        // Another folder's window, opened when none is (a box's dialed first): it can take a while.
        case "chat.new" where args["folder"] != nil: 60
        default: 10
        }
    }

    /// A box chat's call crosses the box's link to the Mac and back: kore-host waits this much
    /// longer than a caller on the Mac would.
    package static let linkMargin = 20

    /// Nothing came back within `answerWait`: what the agent reads on the Mac and on a box.
    package static let noAnswerLine = "Kore didn't answer in time."

    /// More calls at once than a chat may make: a chat's own process on the Mac
    /// (`AgentSlots.perProcess`), a box chat's calls in flight.
    package static let callsAtOnce = 4
    package static let tooManyLine = "Too many connections to Kore from this process, or at once."

    /// A call's arguments as the command takes them: only the tool's own, and Own's tools act on
    /// the chat this runs in unless one is named.
    package static func arguments(_ tool: Tool, _ given: Object) -> Object {
        var args = given.filter { key, _ in tool.args.contains { $0.0 == key } }
        if ownCommands.contains(tool.command) || remindCommands.contains(tool.command) { args["chat"] = args["chat"] ?? "." }
        // A point given as a number (50) is the same as "50".
        if let point = args["point"] as? NSNumber { args["point"] = point.stringValue }
        return args
    }

    /// Kore's off, or this chat's Arsenal is: what the agent tells the user. A chat on a box
    /// reaches Kore through this server alone, so Codex's sandbox doesn't come into it.
    package static func offLine(box: Bool = false) -> String {
        "Arsenal is off for this chat. " + howLine + (box ? "" : " A Codex chat needs Full access.")
    }

    /// How the user sets a chat's Arsenal, said the same wherever it's said: on from the tab, its
    /// tier from the icon that shows in the window's top row while it's on.
    package static let howLine =
        "The user turns it on from the chat's tab (right-click → Arsenal, or ⌥⌘K) and picks a tier from the Arsenal icon at the top right of Kore's window."

    /// A command above the chat's tier: which one it needs.
    package static func tierLine(_ command: String, has tier: String) -> String {
        "This needs Arsenal's \(tierName(tierNeeded(command))) tier; this chat has \(tierName(tier)). " + howLine
    }

    /// A chat in another window than the caller's, below Workspace (the owner, 2026-12-04): Window
    /// acts only in its own window; on a box, the box window (its folder) the chat is in.
    package static func otherWindowLine(has tier: String) -> String {
        "A chat in another window needs Arsenal's \(tierName("drive")) tier; this chat has \(tierName(tier)). " + howLine
    }

    /// A chat on another device, or a new one there, below Device (the owner, 2026-12-06).
    package static func otherDeviceLine(has tier: String) -> String {
        "A chat on another device needs Arsenal's \(tierName("device")) tier; this chat has \(tierName(tier)). " + howLine
    }

    /// `chat.new` with `folder` below Device (the owner, 2026-11-22), on the Mac and on a box.
    package static func folderTierLine(has tier: String) -> String {
        "A chat in another folder needs Arsenal's \(tierName("device")) tier; this chat has \(tierName(tier)). " + howLine
    }

    /// Kore's line for a call (its result, or a `bye`) as the agent reads it, the same from
    /// `kore mcp` on the Mac and from kore-host on a box: the command's data, or why not. Off, or
    /// turned off as it asked, says how the user turns Arsenal on (`inChat`: a chat's caller).
    /// Reports a result carries (`reports`) follow its text as a note, a line each.
    package static func answer(_ line: Object, box: Bool, inChat: Bool = true) -> (ok: Bool, code: String?, text: String) {
        if line["type"] as? String == "result", line["ok"] as? Bool == true { return (true, nil, withReports(text(line["data"] as? Object ?? [:]), line)) }
        let code = line["code"] as? String ?? "refused"
        let off = inChat && ["denied", "stopped"].contains(code)
        return (false, code, withReports(off ? offLine(box: box) : line["message"] as? String ?? "Kore refused.", line))
    }

    /// The lines of the reports a result carries (`reports`, each with its `line`).
    package static func reportLines(_ line: Object) -> [String] {
        (line["reports"] as? [Object] ?? []).compactMap { $0["line"] as? String }.filter { !$0.isEmpty }
    }

    /// Between a result's text and its reports' note.
    package static let reportsBreak = "\n\nReports: "

    /// `text`, then the note of the reports `line` carries: "Reports: <line>", a line each.
    package static func withReports(_ text: String, _ line: Object) -> String { withReports(text, reportLines(line)) }

    package static func withReports(_ text: String, _ reports: [String]) -> String {
        reports.isEmpty ? text : text + "\n\n" + reports.map { "Reports: " + $0 }.joined(separator: "\n")
    }

    /// The report lines in a text's note (`withReports`).
    package static func reportLines(inNote text: String) -> [String] {
        guard let at = text.range(of: reportsBreak) else { return [] }
        return text[at.lowerBound...].split(separator: "\n").compactMap { $0.hasPrefix("Reports: ") ? String($0.dropFirst(9)) : nil }
    }

    /// A text read back without its reports' note (a box's call, whose data is the text).
    package static func withoutReports(_ text: String) -> String {
        text.range(of: reportsBreak).map { String(text[..<$0.lowerBound]) } ?? text
    }

    /// A command's data as the agent reads it.
    package static func text(_ data: Object) -> String {
        (try? JSONSerialization.data(withJSONObject: data, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    package static func describe(_ tool: Tool) -> Object {
        var properties: Object = [:]
        for (name, type, description) in tool.args {
            properties[name] = type == "array" ? ["type": type, "items": ["type": "string"], "description": description] : ["type": type, "description": description]
        }
        return [
            "name": tool.name, "description": tool.description,
            "inputSchema": ["type": "object", "properties": properties, "required": tool.required],
        ]
    }
}

/// An MCP server on stdio (JSON-RPC, one message a line): initialize, ping, the tools and their
/// calls. Blocking; it ends when stdin does.
package enum MCPStdio {
    package typealias Object = AgentTools.Object

    /// `list`: the tools to list. `call`: a call's result (`content`, `isError`).
    package static func run(list: () -> [AgentTools.Tool], call: (String, Object) -> Object) -> Int32 {
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8), let message = (try? JSONSerialization.jsonObject(with: data)) as? Object else {
                reply(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
                continue
            }
            // Notifications (no id) need no answer.
            guard let id = message["id"] else { continue }
            let params = message["params"] as? Object ?? [:]
            switch message["method"] as? String {
            case "initialize":
                let version = params["protocolVersion"] as? String ?? "2025-06-18"
                answer(id, [
                    "protocolVersion": version, "capabilities": ["tools": ["listChanged": false]], "serverInfo": ["name": "kore", "version": "1"],
                    "instructions": AgentTools.serverInstructions,
                ])
            case "ping":
                answer(id, [:])
            case "tools/list":
                answer(id, ["tools": list().map(AgentTools.describe)])
            case "tools/call":
                answer(id, call(params["name"] as? String ?? "", params["arguments"] as? Object ?? [:]))
            default:
                reply(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
            }
        }
        return 0
    }

    package static func success(_ text: String) -> Object { ["content": [["type": "text", "text": text]], "isError": false] }
    package static func failure(_ message: String) -> Object { ["content": [["type": "text", "text": message]], "isError": true] }

    static func answer(_ id: Any, _ result: Object) { reply(["jsonrpc": "2.0", "id": id, "result": result]) }

    static func reply(_ message: Object) {
        guard var data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    }
}
