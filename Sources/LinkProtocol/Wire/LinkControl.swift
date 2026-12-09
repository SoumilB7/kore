import Foundation
import src

// KoreLink 1.2 (`z-docs/link-protocol.md` §11): what a companion granted full control for this run
// may also read and do. Without the grant every command and read here is answered
// `denied.control`, and none of the state below is sent: the link behaves exactly as 1.1.

/// The run's grant, from Kore's card: Allow (standard) or Allow with full control (full).
package enum LinkControlLevel: String, LenientEnum { case standard, full, unknown }

/// A 1.2 command's type on the wire.
package enum ControlKind: String, Sendable, CaseIterable {
    // Step 1: chats.
    case chatRename = "chat.rename"
    case chatClose = "chat.close"
    case chatSelect = "chat.select"
    case chatSetModel = "chat.setModel"
    case chatSetEffort = "chat.setEffort"
    case chatSetFast = "chat.setFast"
    case chatCompact = "chat.compact"
    case chatSetAutoCompact = "chat.setAutoCompact"
    case chatFork = "chat.fork"
    /// 1.13: the conversation back to a message (the Mac's rollback): from a user message (it and
    /// what follows leave, its text back in the draft), or `after` an answer (what follows leaves).
    case chatRollback = "chat.rollback"
    case chatRetry = "chat.retry"
    case chatContinue = "chat.continue"
    case chatSendAtReset = "chat.sendAtReset"
    case chatCancelContinue = "chat.cancelContinue"
    /// `chat.new` with a model or a place (a plain one stays 1.0's `chat.new`).
    case chatNew = "chat.new"
    // Step 2: tabs, groups, boards, windows, history.
    case chatSetDraft = "chat.setDraft"
    case tabMove = "tab.move"
    case tabReopen = "tab.reopen"
    case groupSet = "group.set"
    case groupEdit = "group.edit"
    case groupUngroup = "group.ungroup"
    case groupClose = "group.close"
    case boardNew = "board.new"
    case boardAttach = "board.attach"
    case boardDetach = "board.detach"
    case boardSection = "board.section"
    /// 0.3.14 (S6c): a board tab closed, its chats back to tabs where it was (as a Mac's).
    case boardClose = "board.close"
    case windowOpen = "window.open"
    case windowReopen = "window.reopen"
    case windowClose = "window.close"
    /// 0.3.14 (D1, a box with cap `window-shown`): the tab a Mac shows in a box folder's window
    /// (`windowId`; `chatId`, none for a tab that isn't a box chat). The box's window says it as
    /// its active tab, and a `chat.select` there goes to that Mac (`WindowShown.Select`).
    case windowShown = "window.shown"
    case historyOpen = "history.open"
    case historyRename = "history.rename"
    case historyArchive = "history.archive"
    case macStayAwake = "mac.stayAwake"
    // Steps 3–4: accounts. There is no `account.useKey`: no message carries a key.
    case accountSignIn = "account.signIn"
    case accountSubmit = "account.submit"
    case accountCancel = "account.cancel"
    case accountSwitch = "account.switch"
    case accountRemove = "account.remove"
    case accountSignOut = "account.signOut"
    case accountRefresh = "account.refresh"
    case accountPrivacy = "account.privacy"
    /// A box's Claude accounts (`LinkAccount`), read when asked, never polled; and one account's
    /// usage (`login`; Codex's one login is "main"). Without a login (1.14, a phone may): the
    /// node reads its logins of that CLI again for `clis[].usage`, at most once a minute each.
    case accountList = "account.list"
    case accountUsage = "account.usage"
    // 1.3: Arsenal, a chat's agent-control tier, and Stop agent control.
    case chatSetArsenal = "chat.setArsenal"
    /// A box chat's "Allow commands in Plan" (`on`), kept by the box with the chat.
    case chatSetPlanAllow = "chat.setPlanAllow"
    case arsenalStopAll = "arsenal.stopAll"
    /// 0.3.14 (S1, F9; a box with cap `arsenal-switch`): the box's own "Let chats use Arsenal"
    /// back on (`on` true), named by the switch version the client saw (`rev`). Off rides
    /// `arsenal.stopAll` with `on` false, which an older box takes as a plain Stop all.
    case arsenalSwitch = "arsenal.switch"
    // 1.4: a box's folders (its windows).
    case foldersList = "folders.list"
    case folderAdd = "folder.add"
    /// A folder's trust as the Mac decided it (`FolderTrust`): `path`, `on` for trusted. The box
    /// keeps it, and its chats' launches there read it. A Mac's grant only.
    case folderTrust = "folder.trust"
    /// 1.4: `gh` signs in to github.com on the box, by its device code.
    case authGh = "auth.gh"
    /// 1.4: a served folder's changes, pushed to this client as `sync.changed` while it's linked.
    case syncWatch = "sync.watch"
    case syncUnwatch = "sync.unwatch"
    /// 0.3.14 (`SyncTreeWire`): a tree watch's folders, each one's own files and subfolders' hashes.
    case syncTree = "sync.tree"
    /// 0.3.14 (S4, `LayoutExport`): a Mac's layout of the box's windows, a dry run only until the
    /// layout switch (S6).
    case layoutImport = "layout.import"
    /// 0.3.14 (S6, a box at `layout-authority`): back to each Mac's layout; answers the box's.
    case layoutRollback = "layout.rollback"
    /// 0.3.14 (S6, a box laying out its windows): a chat's reminder set (`reminder`) or cleared.
    case chatReminder = "chat.reminder"
    /// 0.3.14 (S6c, F30): a viewer saw a box chat's turn ends up to attention id `seen`: they go
    /// for every viewer (`attn.event` op `seen`).
    case attnAck = "attn.ack"
    /// 1.7: a box's files, read for the Mac's explorer and folder browser (`LinkFiles.swift`).
    case fsList = "fs.list"
    case fsRead = "fs.read"
    case fsMkdir = "fs.mkdir"
    /// 1.8: editing a served folder's files, finding in them, and watching open folders.
    case fsWrite = "fs.write"
    case fsCreate = "fs.create"
    case fsRename = "fs.rename"
    case fsDelete = "fs.delete"
    case fsSearch = "fs.search"
    case fsWatch = "fs.watch"
    /// 1.11: an entry copied within the served folders, and an entry's files and bytes counted
    /// (what a copy across devices checks before its source goes).
    case fsCopy = "fs.copy"
    case fsCount = "fs.count"
    /// 1.11: a running `fs.copy` stopped (its partial copy removed), named by its command's id;
    /// a running `fs.usage` too.
    case fsCancel = "fs.cancel"
    /// 1.10: a chat moves between the box and a Mac (`LinkMoves.swift`), and the sync says when
    /// both ends have settled.
    case chatRelease = "chat.release"
    case chatAdopt = "chat.adopt"
    case chatMirror = "chat.mirror"
    case syncFlush = "sync.flush"
    /// 1.11: a chat copied to another place (`LinkMoves.swift`): a chat's or past session's files
    /// named for a copy (and, for a cut, the source gone once the copy is placed), and a copy
    /// adopted here under a new session id.
    case chatCopy = "chat.copy"
    case chatAdoptCopy = "chat.adoptCopy"
    /// Cap "copyVia": a chat copied at a phone's ask (`copy`, a `CopyAsk`): the Mac runs it with its own
    /// grants, from one of its chats or its boxes' to a window on itself or one of its boxes.
    /// Copy only, never a cut; a box doesn't take it.
    case chatCopyVia = "chat.copyVia"
    /// 1.12: what the Mac ran in a shell over SSH (`LinkFsOps.swift`): a sync round's deletes and
    /// folders, a folder's files and the room left, and the files under a folder.
    case syncApply = "sync.apply"
    case fsStat = "fs.stat"
    case fsFind = "fs.find"
    /// A folder's Info (`FolderUsage`): its size, what it holds, its biggest entries and its
    /// newest change, counted by the box as it goes (`fs.usage` events), before the `result`;
    /// `fs.cancel` with its id stops it.
    case fsUsage = "fs.usage"
    /// A folder's last work (`LastWorkSeen`): the box chat that last edited a file in it or under it,
    /// when, and its title now. None, no `work`.
    case fsWork = "fs.work"
    /// 1.14: a CLI login moved between the owner's devices, and its fingerprints
    /// (`LinkLogins.swift`). The owner's Mac over KoreNet only.
    case accountImport = "account.import"
    case accountExport = "account.export"
    case accountFingerprints = "account.fingerprints"
    /// 1.16: rsync over KoreNet (`LinkPipe`): a ticket for one pipe session to this node, its
    /// remote command checked (`pipe.open`); a ticket another box's pipe will bring, from the
    /// Mac (`pipe.expect`); and a copy this box makes to another over a pipe (`pipe.send`).
    case pipeOpen = "pipe.open"
    case pipeExpect = "pipe.expect"
    case pipeSend = "pipe.send"

    /// A file command (1.7, 1.8, 1.12's `sync.apply`): answered with a `FilesResult`, full grants only.
    var onFiles: Bool {
        switch route {
        case .files, .pipe: true
        default: false
        }
    }

    /// It acts on a CLI's account.
    package var onAccount: Bool { rawValue.hasPrefix("account.") }

    /// It acts on one chat, named by `chatId`.
    package var onChat: Bool {
        if case .chat = route { true } else { false }
    }
}

/// Where `chat.new` puts the chat: a board (and a section of it), or a tab group.
package struct ChatPlace: Codable, Sendable, Equatable {
    package var boardTabId: String?
    package var sectionId: String?
    package var groupId: String?
    package init(boardTabId: String? = nil, sectionId: String? = nil, groupId: String? = nil) {
        self.boardTabId = boardTabId
        self.sectionId = sectionId
        self.groupId = groupId
    }
}

/// `chat.copyVia` (cap "copyVia"): what a phone asks the Mac to copy, and where to. An end is a window on the
/// Mac (no `device`) or on one of its boxes (the box's device id); the source names an open chat
/// (`chatId`) or a past session in the window's History (`sessionId`). `id` is the ask's own: the
/// Mac runs an id once, and a phone whose link went before the answer asks `again` by it.
package struct CopyAsk: Codable, Sendable, Equatable {
    package struct End: Codable, Sendable, Equatable {
        package var device: String?
        package var windowId: String
        package var chatId: String?
        package var sessionId: String?

        package init(device: String? = nil, windowId: String, chatId: String? = nil, sessionId: String? = nil) {
            self.device = device
            self.windowId = windowId
            self.chatId = chatId
            self.sessionId = sessionId
        }
    }

    package var id: String
    package var again: Bool?
    package var from: End
    package var to: End
    /// The source's CLI and title, as the phone shows it (the Mac's own when it has the chat open).
    package var provider: String
    package var title: String

    package init(id: String, again: Bool? = nil, from: End, to: End, provider: String, title: String) {
        self.id = id
        self.again = again
        self.from = from
        self.to = to
        self.provider = provider
        self.title = title
    }
}

/// A 1.2 command's fields. Each command reads the ones its row in §11 names; the rest are absent.
package struct ControlArgs: Codable, Sendable, Equatable {
    package var chatId: String?
    package var windowId: String?
    package var title: String?
    package var force: Bool?
    package var modelId: String?
    package var level: String?
    package var on: Bool?
    package var instructions: String?
    /// `chat.setAutoCompact`: a percentage; absent or null turns it off.
    package var at: Int?
    package var entryId: String?
    package var after: Bool?
    package var turnId: String?
    package var text: String?
    package var blobs: [String]?
    /// 0.3.14 (D5): `chat.setDraft`'s pictures, the whole list (absent: they stay as they are);
    /// one the device doesn't hold yet names its upload (`DraftFile.blob`).
    package var files: [DraftFile]?
    /// Its own version where a command takes one; `chat.setArsenal` (0.3.13, a box): the tier's
    /// version the client saw (`ChatMeta.arsenalRev`).
    package var rev: Int?
    package var sourceId: String?
    package var provider: String?
    package var place: ChatPlace?
    package var tabId: String?
    package var index: Int?
    /// `group.set`: a group's id, "new", or null to take the tab out of its group.
    package var groupId: String?
    package var name: String?
    package var color: String?
    package var folded: Bool?
    package var boardTabId: String?
    package var sectionId: String?
    package var toTab: Bool?
    package var swatch: String?
    var mergeInto: String?
    package var remove: Bool?
    package var recentId: String?
    package var sessionId: String?
    package var mode: String?
    /// `account.*`: the sign-in method, its aim ("active", "new" or "login"), a login's id
    /// ("main" for main), the flow's serial, and the code the user typed from the manual page.
    package var method: String?
    package var aim: String?
    package var login: String?
    package var serial: Int?
    package var input: String?
    /// `chat.setArsenal` (1.3): a built tier's id, or "off".
    package var tier: String?
    /// `arsenal.stopAll` (0.3.13): the box chats the Mac sending it turned on again after it was
    /// given, while the box was away (T2): they stay on, every other chat stops. No clock is
    /// compared (FC2-2): one turned on at the box meanwhile stops too.
    package var spare: [String]?
    /// 1.4 (a box): `chat.new`'s folder in place of `windowId`; `folder.add`'s absolute path.
    package var folder: String?
    package var path: String?
    /// 1.7: `fs.list` lists dotfiles too; `fs.read` reads at most this many bytes.
    package var hidden: Bool?
    package var max: Int?
    /// 1.8: `fs.write`'s bytes (base64), or the upload holding them, and what it last read;
    /// `fs.create`'s kind; `fs.rename`'s ends; `fs.search`'s root and query; `fs.watch`'s folders.
    package var data: String?
    package var blob: String?
    package var base: FileStamp?
    package var dir: Bool?
    package var from: String?
    package var to: String?
    package var root: String?
    package var query: String?
    package var folders: [String]?
    /// 1.10: a move's phase (`prepare`, `commit`, `abort`), the owner's gen it expects, its id,
    /// stopping a working chat to move it, the sending side's folders, the holder's name, and a
    /// mirror's first seq and events.
    package var phase: String?
    package var gen: Int?
    package var moveId: String?
    package var stop: Bool?
    package var host: String?
    package var seq: Int?
    package var events: MirrorItems?
    /// `chat.adopt` and `chat.adoptCopy` commit: the Claude session's rollback point (`MoveInfo.rollbackAt`).
    package var rollbackAt: String?
    /// 1.11: `fs.cancel`'s copy: the `fs.copy` command's id.
    package var copyId: String?
    /// 1.11: `fs.copy` resumable: into a hidden name fixed by `to` (`LinkFiles.copyLanding`), kept
    /// when it stops, and a rerun skips the files already there with the same size and time.
    package var resume: Bool?
    /// 1.11: `chat.adoptCopy`'s line above the copy's history ("copied from “Repos” · MacBook").
    package var copiedFrom: String?
    /// 1.12: `sync.apply`'s files to delete and folders to make, by path inside `root`;
    /// `fs.delete`'s entry is a carry's landing (`LinkFsOps.isLanding`).
    package var deletes: [String]?
    package var mkdirs: [String]?
    package var landing: Bool?
    /// 1.14: a login's sha256 (`account.import`), and the fingerprints' key (base64).
    package var sha: String?
    package var key: String?
    /// A new chat's settings, all of them (`chat.new` for a fork, `chat.adopt` and
    /// `chat.adoptCopy` commits); the fields above say the four a box from before them reads.
    package var settings: ChatSettings?
    /// 0.3.14 `sync.watch`: "" for a watch the box keeps through a drop (this client takes watches
    /// up again); a watch's id to take that one up again, and only that (`gone.watch` when it can't).
    package var watch: String?
    /// With a watch's id: the `sync.changed` messages of it this client had (from its whole
    /// list's first): the box sends those after them again, as the last link may have lost them.
    /// `attn.ack` (S6c): the last attention id a viewer saw for the chat.
    package var seen: Int?
    /// 0.3.14 `sync.watch`: the client compares hash trees (`SyncTreeWire`): the whole list goes
    /// as the root's hash.
    package var tree: Bool?
    /// 1.15 (`LinkFiles.bytesCap`): `fs.read` from this byte: the file's own bytes (`data`), of any
    /// kind, at most `max` (`LinkFiles.readMax`), for a preview that needs the file on the Mac.
    package var offset: Int64?
    /// `chat.copyVia` (cap "copyVia"): the copy asked for.
    package var copy: CopyAsk?
    /// The phone a copy is made for (`chat.copy`, `chat.adoptCopy`; cap "copyFor"): the box takes
    /// it only for a phone its own devices allow to ask.
    package var phone: String?
    /// 1.16 (`LinkPipe`): the remote command rsync gave its remote shell (`pipe.open`,
    /// `pipe.expect`), a pipe's ticket (base64), and the other box's device id.
    package var argv: [String]?
    package var ticket: String?
    package var device: String?
    /// `layout.import`: the Mac's layout of the box's windows.
    package var layout: LayoutExport?
    /// 0.3.14 `chat.reminder`: the reminder; absent clears it (its dot too).
    package var reminder: LinkReminder?

    package init(
        chatId: String? = nil, windowId: String? = nil, title: String? = nil, force: Bool? = nil, modelId: String? = nil,
        level: String? = nil, on: Bool? = nil, instructions: String? = nil, at: Int? = nil, entryId: String? = nil,
        after: Bool? = nil, turnId: String? = nil, text: String? = nil, blobs: [String]? = nil, rev: Int? = nil,
        sourceId: String? = nil, provider: String? = nil, place: ChatPlace? = nil, tabId: String? = nil, index: Int? = nil,
        groupId: String? = nil, name: String? = nil, color: String? = nil, folded: Bool? = nil, boardTabId: String? = nil,
        sectionId: String? = nil, toTab: Bool? = nil, swatch: String? = nil, mergeInto: String? = nil, remove: Bool? = nil,
        recentId: String? = nil, sessionId: String? = nil, mode: String? = nil, method: String? = nil, aim: String? = nil,
        login: String? = nil, serial: Int? = nil, input: String? = nil, tier: String? = nil,
        folder: String? = nil, path: String? = nil, hidden: Bool? = nil, max: Int? = nil, data: String? = nil, blob: String? = nil,
        base: FileStamp? = nil, dir: Bool? = nil, from: String? = nil, to: String? = nil, root: String? = nil, query: String? = nil,
        folders: [String]? = nil, phase: String? = nil, gen: Int? = nil, moveId: String? = nil, stop: Bool? = nil, host: String? = nil,
        seq: Int? = nil, events: MirrorItems? = nil, copiedFrom: String? = nil, resume: Bool? = nil, deletes: [String]? = nil,
        mkdirs: [String]? = nil, landing: Bool? = nil, sha: String? = nil, key: String? = nil, settings: ChatSettings? = nil,
        watch: String? = nil, seen: Int? = nil, tree: Bool? = nil, files: [DraftFile]? = nil, layout: LayoutExport? = nil,
        reminder: LinkReminder? = nil
    ) {
        self.layout = layout
        self.reminder = reminder
        self.tree = tree
        self.files = files
        self.settings = settings
        self.watch = watch
        self.seen = seen
        self.sha = sha
        self.key = key
        self.deletes = deletes
        self.mkdirs = mkdirs
        self.landing = landing
        self.copiedFrom = copiedFrom
        self.resume = resume
        self.phase = phase
        self.gen = gen
        self.moveId = moveId
        self.stop = stop
        self.host = host
        self.seq = seq
        self.events = events
        self.data = data
        self.blob = blob
        self.base = base
        self.dir = dir
        self.from = from
        self.to = to
        self.root = root
        self.query = query
        self.folders = folders
        self.chatId = chatId
        self.windowId = windowId
        self.title = title
        self.force = force
        self.modelId = modelId
        self.level = level
        self.on = on
        self.instructions = instructions
        self.at = at
        self.entryId = entryId
        self.after = after
        self.turnId = turnId
        self.text = text
        self.blobs = blobs
        self.rev = rev
        self.sourceId = sourceId
        self.provider = provider
        self.place = place
        self.tabId = tabId
        self.index = index
        self.groupId = groupId
        self.name = name
        self.color = color
        self.folded = folded
        self.boardTabId = boardTabId
        self.sectionId = sectionId
        self.toTab = toTab
        self.swatch = swatch
        self.mergeInto = mergeInto
        self.remove = remove
        self.recentId = recentId
        self.sessionId = sessionId
        self.mode = mode
        self.method = method
        self.aim = aim
        self.login = login
        self.serial = serial
        self.input = input
        self.tier = tier
        self.folder = folder
        self.path = path
        self.hidden = hidden
        self.max = max
    }
}

// MARK: - State (sent only with full control)

/// A chat's controls, as its composer shows them.
package struct ChatControls: Codable, Sendable, Equatable {
    package enum Remote: String, LenientEnum { case off, on, changing, unavailable, unknown }
    package var modelId: String?
    package var effort: String?
    package var fast: Bool?
    package var fastOffered: Bool
    package var planAllow: Bool
    /// How full the context is, 0–100; absent until the CLI says.
    package var contextPct: Int?
    package var autoCompactAt: Int?
    package var compacting: Bool
    package var remote: Remote
    /// 1.4 (a box): the tokens in context and the window they're measured against, as the CLI
    /// last said; absent until it says.
    package var contextUsed: Int?
    package var contextWindow: Int?
    /// 1.9 (a box): how many times the chat's kept draft changed (`setDraft`); absent before the
    /// first. The draft itself is read with the `draft` call, only when this moves.
    package var draftRev: Int?
    /// The kept draft itself, for a client that can't `call` for it (a phone): sent with
    /// `draftRev` ("" when there is none); absent when longer than `LinkPolicy.maxText`.
    package var draft: String?
    /// 0.3.14 (D5): the draft's pictures, by their bytes' SHA-256 (`blob.get` reads one as
    /// `draft:<sha256>`); a change to them moves `draftRev` too. Absent when there are none.
    package var draftFiles: [DraftFile]?
    /// 1.14 (a box's Claude chat): the account it runs on ("main" for the default), so a client
    /// shows that login's usage (`clis[].usage`); absent where every chat runs on the active one.
    package var login: String?

    package init(
        modelId: String?, effort: String?, fast: Bool?, fastOffered: Bool, planAllow: Bool, contextPct: Int?, autoCompactAt: Int?,
        compacting: Bool, remote: Remote, contextUsed: Int? = nil, contextWindow: Int? = nil
    ) {
        self.modelId = modelId
        self.effort = effort
        self.fast = fast
        self.fastOffered = fastOffered
        self.planAllow = planAllow
        self.contextPct = contextPct
        self.autoCompactAt = autoCompactAt
        self.compacting = compacting
        self.remote = remote
        self.contextUsed = contextUsed
        self.contextWindow = contextWindow
    }
}

/// What a chat offers to get going again. Times are ms since 1970.
package struct ChatRescue: Codable, Sendable, Equatable {
    package enum Connection: String, LenientEnum { case ok, stalled, offline, unknown }
    package var connection: Connection
    /// The ended turn `chat.retry` with a `turnId` retries.
    package var retryTurn: String?
    /// A turn the Mac's sleep cut off: `chat.continue`.
    package var slept: Bool?
    package var limitReset: Int64?
    package var continuesAt: Int64?
    package var sendsAtReset: Bool?

    package init(
        connection: Connection, retryTurn: String? = nil, slept: Bool? = nil, limitReset: Int64? = nil, continuesAt: Int64? = nil,
        sendsAtReset: Bool? = nil
    ) {
        self.connection = connection
        self.retryTurn = retryTurn
        self.slept = slept
        self.limitReset = limitReset
        self.continuesAt = continuesAt
        self.sendsAtReset = sendsAtReset
    }
}

/// A window's tab groups.
package struct LinkGroup: Codable, Sendable, Equatable {
    package var id: String
    package var name: String
    package var color: String
    package var folded: Bool
    /// A box window's group a box chat made, by its id (S6c); none: the user's.
    package var madeBy: String?
    package init(id: String, name: String, color: String, folded: Bool, madeBy: String? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.folded = folded
        self.madeBy = madeBy
    }
}

/// The Mac's side: recent folders by opaque id (never a path the link could name), whether a
/// closed window can come back, Stay awake, and (1.3) Arsenal's built tiers in order.
package struct MacState: Codable, Sendable, Equatable {
    package struct Recent: Codable, Sendable, Equatable {
        package var id: String
        package var name: String
        /// Relative to `~`.
        package var path: String
        package init(id: String, name: String, path: String) {
            self.id = id
            self.name = name
            self.path = path
        }
    }

    package struct StayAwake: Codable, Sendable, Equatable {
        package var mode: String
        package var on: Bool
        package init(mode: String, on: Bool) {
            self.mode = mode
            self.on = on
        }
    }

    package var recents: [Recent]
    package var canReopenWindow: Bool
    package var stayAwake: StayAwake?
    package var arsenalTiers: [String]?
    /// 1.14: the devices (KoreNet ids) holding a login also held on another device: a phone
    /// shows an amber point beside each one's name. Absent when there's none.
    package var alsoOn: [String]?
    package init(recents: [Recent], canReopenWindow: Bool, stayAwake: StayAwake?, arsenalTiers: [String]? = nil, alsoOn: [String]? = nil) {
        self.alsoOn = alsoOn
        self.recents = recents
        self.canReopenWindow = canReopenWindow
        self.stayAwake = stayAwake
        self.arsenalTiers = arsenalTiers
    }
}

/// A CLI's account (1.2 steps 3–4): who it's signed in as, its logins, how it can sign in, and
/// the sign-in under way. Emails are masked while Kore's privacy mode is on.
package struct LinkAccountState: Codable, Sendable, Equatable {
    package struct Login: Codable, Sendable, Equatable {
        package var id: String
        package var email: String?
        package var workspace: String?
        package var active: Bool
        package var signedOut: Bool
        package var duplicate: Bool
        package init(id: String, email: String?, workspace: String?, active: Bool, signedOut: Bool, duplicate: Bool) {
            self.id = id
            self.email = email
            self.workspace = workspace
            self.active = active
            self.signedOut = signedOut
            self.duplicate = duplicate
        }
    }

    package struct Method: Codable, Sendable, Equatable {
        package enum Where: String, LenientEnum { case link, mac, unknown }
        package var id: String
        package var label: String
        package var hint: String?
        package var group: String?
        package var kind: String
        package var `where`: Where
        package init(id: String, label: String, hint: String?, group: String?, kind: String, where place: Where) {
            self.id = id
            self.label = label
            self.hint = hint
            self.group = group
            self.kind = kind
            self.where = place
        }
    }

    /// A sign-in under way. One the Mac started carries only its step; one the link started also
    /// its page (never a callback on the Mac) and, for a device code, the code.
    package struct Flow: Codable, Sendable, Equatable {
        package var serial: Int
        package var method: String?
        package var startedByLink: Bool
        package var switching: Bool
        package var step: String
        package var url: String?
        package var code: String?
        package var takesPaste: Bool
        package var error: String?
        package init(
            serial: Int, method: String?, startedByLink: Bool, switching: Bool, step: String, url: String?, code: String?,
            takesPaste: Bool, error: String?
        ) {
            self.serial = serial
            self.method = method
            self.startedByLink = startedByLink
            self.switching = switching
            self.step = step
            self.url = url
            self.code = code
            self.takesPaste = takesPaste
            self.error = error
        }
    }

    package var status: String
    package var email: String?
    package var plan: String?
    package var workspace: String?
    package var method: String?
    package var privacy: Bool
    package var logins: [Login]
    package var methods: [Method]
    package var workingChats: Int
    package var flow: Flow?
    package init(
        status: String, email: String?, plan: String?, workspace: String?, method: String?, privacy: Bool, logins: [Login],
        methods: [Method], workingChats: Int, flow: Flow?
    ) {
        self.status = status
        self.email = email
        self.plan = plan
        self.workspace = workspace
        self.method = method
        self.privacy = privacy
        self.logins = logins
        self.methods = methods
        self.workingChats = workingChats
        self.flow = flow
    }
}

/// A CLI's models (1.2 step 1) and account (steps 3–4).
package struct CLIState: Codable, Sendable, Equatable {
    package struct Model: Codable, Sendable, Equatable {
        package var id: String
        package var name: String
        package var efforts: [String]
        package var fast: Bool
        package var auto: Bool
        package init(id: String, name: String, efforts: [String], fast: Bool, auto: Bool) {
            self.id = id
            self.name = name
            self.efforts = efforts
            self.fast = fast
            self.auto = auto
        }
    }

    package var provider: String
    package var models: [Model]
    package var effortScale: [String]
    package var account: LinkAccountState?
    /// 1.14: each login's plan windows as the node knows them (`AccountUsage`); a phone gets
    /// these without `account`. Absent from a node that sends none.
    package var usage: [AccountUsage]?
    package init(provider: String, models: [Model], effortScale: [String], account: LinkAccountState? = nil, usage: [AccountUsage]? = nil) {
        self.provider = provider
        self.models = models
        self.effortScale = effortScale
        self.account = account
        self.usage = usage
    }
}

/// What a snapshot or delta adds with full control.
package struct LinkExtras: Sendable, Equatable {
    package var mac: MacState?
    package var clis: [CLIState]?
    /// 1.4 (a box): whether `gh` is signed in to github.com there.
    package var ghSignedIn: Bool?
    /// 0.3.13 (a box): `hash(clis)` of the CLIs it has now, with them or, in a hello's snapshot, in
    /// their place when the client said it holds the same (`Client.clisHash`): it keeps its own.
    package var clisHash: String?
    /// 0.3.14 (a box, F9): its own Arsenal switch, off; absent while on.
    package var arsenalOff: Bool?
    /// 0.3.14 (a box): the switch's version, which `arsenal.switch` names.
    package var arsenalSwitchRev: Int?
    /// 0.3.14 (a box, F24): one line on state it found unreadable and rebuilt this run; absent
    /// while all was read.
    package var stateNote: String?
    /// 0.3.14 (a box at `layout-authority`, S6): who lays out its windows now; with every
    /// snapshot, and with a delta whenever it changes.
    package var layout: LayoutState?
    package init(
        mac: MacState? = nil, clis: [CLIState]? = nil, ghSignedIn: Bool? = nil, clisHash: String? = nil, arsenalOff: Bool? = nil, arsenalSwitchRev: Int? = nil,
        stateNote: String? = nil, layout: LayoutState? = nil
    ) {
        self.stateNote = stateNote
        self.layout = layout
        self.mac = mac
        self.clis = clis
        self.ghSignedIn = ghSignedIn
        self.clisHash = clisHash
        self.arsenalOff = arsenalOff
        self.arsenalSwitchRev = arsenalSwitchRev
    }
}

// MARK: - Reads

/// One past chat in a window's history.
package struct HistorySession: Codable, Sendable, Equatable {
    package var id: String
    package var provider: String
    package var title: String
    /// ms since 1970.
    package var updatedAt: Int64
    package var archived: Bool
    package var open: Bool
    package init(id: String, provider: String, title: String, updatedAt: Int64, archived: Bool, open: Bool) {
        self.id = id
        self.provider = provider
        self.title = title
        self.updatedAt = updatedAt
        self.archived = archived
        self.open = open
    }
}

/// 0.3.14 (the owner: sync by hashes, "even lower of a signature"): a box that says `syncTree`
/// keeps a hash tree of a watched folder (`SyncFolders`) for a client that asks (`sync.watch
/// {tree}`): its whole list is the root's hash alone; the client, which keeps the same tree of
/// what both last agreed, asks `sync.tree {folder, watch, folders}` for the folders whose hashes
/// differ, level by level, and lists only those. Changes carry each file's content hash (`h`), and
/// a file touched but not changed isn't said. A box without it lists the whole folder as before.
package enum SyncTreeWire {
    package static let cap = "syncTree"
}
