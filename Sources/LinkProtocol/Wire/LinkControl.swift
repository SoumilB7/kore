import Foundation
import src

package enum LinkControlLevel: String, LenientEnum { case standard, full, unknown }

package enum ControlKind: String, Sendable, CaseIterable {
    case chatRename = "chat.rename"
    case chatClose = "chat.close"
    case chatSelect = "chat.select"
    case chatSetModel = "chat.setModel"
    case chatSetEffort = "chat.setEffort"
    case chatSetFast = "chat.setFast"
    case chatCompact = "chat.compact"
    case chatSetAutoCompact = "chat.setAutoCompact"
    case chatFork = "chat.fork"
    case chatRollback = "chat.rollback"
    case chatRetry = "chat.retry"
    case chatContinue = "chat.continue"
    case chatSendAtReset = "chat.sendAtReset"
    case chatCancelContinue = "chat.cancelContinue"
    case chatNew = "chat.new"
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
    case boardClose = "board.close"
    case windowOpen = "window.open"
    case windowReopen = "window.reopen"
    case windowClose = "window.close"
    case windowShown = "window.shown"
    case historyOpen = "history.open"
    case historyRename = "history.rename"
    case historyArchive = "history.archive"
    case macStayAwake = "mac.stayAwake"
    case accountSignIn = "account.signIn"
    case accountSubmit = "account.submit"
    case accountCancel = "account.cancel"
    case accountSwitch = "account.switch"
    case accountRemove = "account.remove"
    case accountSignOut = "account.signOut"
    case accountRefresh = "account.refresh"
    case accountPrivacy = "account.privacy"
    case accountList = "account.list"
    case accountUsage = "account.usage"
    case chatSetArsenal = "chat.setArsenal"
    case chatSetPlanAllow = "chat.setPlanAllow"
    case arsenalStopAll = "arsenal.stopAll"
    case arsenalSwitch = "arsenal.switch"
    case foldersList = "folders.list"
    case folderAdd = "folder.add"
    case folderTrust = "folder.trust"
    case authGh = "auth.gh"
    case syncWatch = "sync.watch"
    case syncUnwatch = "sync.unwatch"
    case syncTree = "sync.tree"
    case layoutImport = "layout.import"
    case layoutRollback = "layout.rollback"
    case chatReminder = "chat.reminder"
    case attnAck = "attn.ack"
    case fsList = "fs.list"
    case fsRead = "fs.read"
    case fsMkdir = "fs.mkdir"
    case fsWrite = "fs.write"
    case fsCreate = "fs.create"
    case fsRename = "fs.rename"
    case fsDelete = "fs.delete"
    case fsSearch = "fs.search"
    case fsWatch = "fs.watch"
    case fsCopy = "fs.copy"
    case fsCount = "fs.count"
    case fsCancel = "fs.cancel"
    case chatRelease = "chat.release"
    case chatAdopt = "chat.adopt"
    case chatMirror = "chat.mirror"
    case syncFlush = "sync.flush"
    case chatCopy = "chat.copy"
    case chatAdoptCopy = "chat.adoptCopy"
    case windowSide = "window.side"
    case chatCopyVia = "chat.copyVia"
    case syncApply = "sync.apply"
    case fsStat = "fs.stat"
    case fsFind = "fs.find"
    case fsUsage = "fs.usage"
    case fsWork = "fs.work"
    case accountImport = "account.import"
    case accountExport = "account.export"
    case accountFingerprints = "account.fingerprints"
    case pipeOpen = "pipe.open"
    case pipeExpect = "pipe.expect"
    case pipeSend = "pipe.send"

    var onFiles: Bool {
        switch route {
        case .files, .pipe: true
        default: false
        }
    }

    package var onAccount: Bool { rawValue.hasPrefix("account.") }

    package var onChat: Bool {
        if case .chat = route { true } else { false }
    }
}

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

package struct ControlArgs: Codable, Sendable, Equatable {
    package var chatId: String?
    package var windowId: String?
    package var title: String?
    package var force: Bool?
    package var modelId: String?
    package var level: String?
    package var on: Bool?
    package var instructions: String?
    package var at: Int?
    package var entryId: String?
    package var after: Bool?
    package var turnId: String?
    package var text: String?
    package var blobs: [String]?
    package var files: [DraftFile]?
    package var rev: Int?
    package var sourceId: String?
    package var provider: String?
    package var place: ChatPlace?
    package var tabId: String?
    package var index: Int?
    package var groupId: String?
    package var name: String?
    package var color: String?
    package var folded: Bool?
    package var boardTabId: String?
    package var sectionId: String?
    package var toTab: Bool?
    package var swatch: String?
    package var mergeInto: String?
    package var remove: Bool?
    package var recentId: String?
    package var sessionId: String?
    package var mode: String?
    package var method: String?
    package var aim: String?
    package var login: String?
    package var serial: Int?
    package var input: String?
    package var tier: String?
    package var spare: [String]?
    package var folder: String?
    package var path: String?
    package var hidden: Bool?
    package var max: Int?
    package var data: String?
    package var blob: String?
    package var base: FileStamp?
    package var dir: Bool?
    package var from: String?
    package var to: String?
    package var root: String?
    package var query: String?
    package var folders: [String]?
    package var phase: String?
    package var gen: Int?
    package var moveId: String?
    package var stop: Bool?
    package var host: String?
    package var seq: Int?
    package var events: MirrorItems?
    package var rollbackAt: String?
    package var digests: [String: String]?
    package var copyId: String?
    package var resume: Bool?
    package var copiedFrom: String?
    package var deletes: [String]?
    package var mkdirs: [String]?
    package var landing: Bool?
    package var sha: String?
    package var key: String?
    package var settings: ChatSettings?
    package var sent: ArsenalRecord.Message?
    package var released: [String]?
    package var pace: Int?
    package var reclaim: Bool?
    package var watch: String?
    package var seen: Int?
    package var tree: Bool?
    package var offset: Int64?
    package var copy: CopyAsk?
    package var phone: String?
    package var argv: [String]?
    package var ticket: String?
    package var device: String?
    package var layout: LayoutExport?
    package var reminder: LinkReminder?
    package var side: String?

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

package struct ChatControls: Codable, Sendable, Equatable {
    package enum Remote: String, LenientEnum { case off, on, changing, unavailable, unknown }
    package var modelId: String?
    package var effort: String?
    package var fast: Bool?
    package var fastOffered: Bool
    package var planAllow: Bool
    package var contextPct: Int?
    package var autoCompactAt: Int?
    package var compacting: Bool
    package var remote: Remote
    package var contextUsed: Int?
    package var contextWindow: Int?
    package var draftRev: Int?
    package var draft: String?
    package var draftFiles: [DraftFile]?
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

package struct ChatRescue: Codable, Sendable, Equatable {
    package enum Connection: String, LenientEnum { case ok, stalled, offline, unknown }
    package var connection: Connection
    package var retryTurn: String?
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

package struct LinkGroup: Codable, Sendable, Equatable {
    package var id: String
    package var name: String
    package var color: String
    package var folded: Bool
    package var madeBy: String?
    package init(id: String, name: String, color: String, folded: Bool, madeBy: String? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.folded = folded
        self.madeBy = madeBy
    }
}

package struct MacState: Codable, Sendable, Equatable {
    package struct Recent: Codable, Sendable, Equatable {
        package var id: String
        package var name: String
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
    package var alsoOn: [String]?
    package init(recents: [Recent], canReopenWindow: Bool, stayAwake: StayAwake?, arsenalTiers: [String]? = nil, alsoOn: [String]? = nil) {
        self.alsoOn = alsoOn
        self.recents = recents
        self.canReopenWindow = canReopenWindow
        self.stayAwake = stayAwake
        self.arsenalTiers = arsenalTiers
    }
}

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
    package var usage: [AccountUsage]?
    package init(provider: String, models: [Model], effortScale: [String], account: LinkAccountState? = nil, usage: [AccountUsage]? = nil) {
        self.provider = provider
        self.models = models
        self.effortScale = effortScale
        self.account = account
        self.usage = usage
    }
}

package struct LinkExtras: Sendable, Equatable {
    package var mac: MacState?
    package var clis: [CLIState]?
    package var ghSignedIn: Bool?
    package var clisHash: String?
    package var arsenalOff: Bool?
    package var arsenalSwitchRev: Int?
    package var stateNote: String?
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

package struct HistorySession: Codable, Sendable, Equatable {
    package var id: String
    package var provider: String
    package var title: String
    package var updatedAt: Int64
    package var archived: Bool
    package var open: Bool
    var sessionId: String?
    package init(id: String, provider: String, title: String, updatedAt: Int64, archived: Bool, open: Bool, sessionId: String? = nil) {
        self.id = id
        self.sessionId = sessionId
        self.provider = provider
        self.title = title
        self.updatedAt = updatedAt
        self.archived = archived
        self.open = open
    }
}

package enum SyncTreeWire {
    package static let cap = "syncTree"
}
