#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import KoreCore
import src

/// One message on the link: its type in `t`, then its fields.
package enum LinkMessage: Sendable, Equatable {
    /// `replaced` (a box): a newer connection of the same grant took over.
    /// `restart`: kore-host is going and coming straight back (an update, a service restart):
    /// dial again at once, not after a stop's long wait. Older peers read it as `unknown`.
    package enum ByeReason: String, LenientEnum { case quit, restart, disconnected, slow, auth, version, invalid, rateLimited, replaced, revoked, paused, stale, rekeyed, unreadable, unknown }
    package enum Field: String, LenientEnum { case text, input, result, unknown }
    package enum AttnOp: String, LenientEnum { case open, clear, turn, seen, unknown }
    package enum Variant: String, LenientEnum { case thumb, full, unknown }

    package struct Client: Codable, Sendable, Equatable {
        package var name: String
        package var build: String
        /// 0.3.13: the `LinkExtras.clisHash` of the CLIs this client holds from the box. A box whose
        /// CLIs still hash the same leaves them out of the hello's snapshot (they're the bulk of it).
        /// Absent from an older client, or one holding none: it's sent them all, as before.
        package var clisHash: String?
        /// 0.3.13: the "/" lists (`ChatMeta.commandsHash`) it holds; present (even empty), the box
        /// sends each list once and names it after. Absent (an older client): every meta carries
        /// its list, as before.
        package var commandLists: [String]?
        /// 0.3.14: what this client does that a box decides by (an older one sends none).
        package var caps: [String]?
        /// 0.3.14 (S4, §7b): the box run and revision this client last applied; a box that kept
        /// what changed since sends only that (`delta` with `since`), else a snapshot.
        package var at: Cursor?
        package init(
            name: String, build: String, clisHash: String? = nil, commandLists: [String]? = nil, caps: [String]? = nil, at: Cursor? = nil
        ) {
            self.name = name
            self.build = build
            self.clisHash = clisHash
            self.commandLists = commandLists
            self.caps = caps
            self.at = at
        }

        /// 0.3.14 (S1): the box keeps a chat's opener, and this client says only a change made on
        /// it, never one it remembers: a client without it has its `setOpener` ignored.
        package static let boxOpeners = "box-openers"
        /// 0.3.14 (S2, F19): the box runs a chat's own "Continue" and compaction itself, whoever
        /// follows it, and this client's chat leaves both to it (said by both ends). A full client
        /// without it still does both while it drives the chat, and the box doesn't then.
        package static let boxRuns = "box-runs"
        /// 0.3.14 (S2): a box's own state is the box's, by its device: its folders' trust (F40)
        /// and its chats' tier notes (F25) are decided there; a client without it may not write
        /// a folder's trust (refused, saying why).
        package static let deviceIds = "device-ids"
    }

    /// A client's place in a box's revisions: the box run (`Welcome.epoch`) and the last revision
    /// it applied (a snapshot's or a delta's).
    package struct Cursor: Codable, Sendable, Equatable {
        package var epoch: String
        package var rev: Int
        package init(epoch: String, rev: Int) {
            self.epoch = epoch
            self.rev = rev
        }
    }

    /// A command the companion offers in Kore's "/" menu while it's allowed (at most 6).
    package struct CompanionCommand: Codable, Sendable, Equatable {
        package var id: String
        package var label: String
        package init(id: String, label: String) {
            self.id = id
            self.label = label
        }
    }

    package struct Host: Codable, Sendable, Equatable {
        package var name: String
        package var koreVersion: String
        /// 1.4: "box" for a headless host (`kore-host`); absent for the Mac.
        package var kind: String?
        /// 1.4 (a box): whether `gh` is signed in to github.com there.
        package var ghSignedIn: Bool?
        /// 0.3.12 (a box, additive): the device whose unsigned build of kore-host runs there
        /// (`host.update.push`); absent for a signed release.
        package var unsignedBy: String?
        /// 0.3.14 (a box, additive): the name the owner gave it on a Mac (`BoxName`), which
        /// `name` says too; absent until a Mac sent one, and from an older box.
        package var named: String?
        package init(name: String, koreVersion: String, kind: String? = nil, ghSignedIn: Bool? = nil, unsignedBy: String? = nil, named: String? = nil) {
            self.name = name
            self.koreVersion = koreVersion
            self.kind = kind
            self.ghSignedIn = ghSignedIn
            self.unsignedBy = unsignedBy
            self.named = named
        }
    }

    /// 1.4: a folder a box serves, as `folders.list` and `folder.add` answer: its window's id and path.
    package struct Folder: Codable, Sendable, Equatable {
        package var windowId: String
        package var path: String
        /// 1.4 (additive): true when the folder isn't on the box any more; it stays listed.
        package var missing: Bool?
        package init(windowId: String, path: String, missing: Bool? = nil) {
            self.windowId = windowId
            self.path = path
            self.missing = missing
        }
    }

    package struct Policy: Codable, Sendable, Equatable {
        package var sendMaxLevel: ModeLevel
        /// 1.2: whether the Mac granted full control for this run.
        package var control: LinkControlLevel?
        package init(sendMaxLevel: ModeLevel, control: LinkControlLevel? = nil) {
            self.sendMaxLevel = sendMaxLevel
            self.control = control
        }
    }

    /// A diff hunk (1.2 `diff.hunks`).
    package struct Hunk: Codable, Sendable, Equatable {
        package var oldStart: Int
        package var newStart: Int
        package var lines: [String]
        package init(oldStart: Int, newStart: Int, lines: [String]) {
            self.oldStart = oldStart
            self.newStart = newStart
            self.lines = lines
        }
    }

    package struct Welcome: Sendable, Equatable {
        package var proto: LinkVersion
        package var epoch: String
        package var host: Host
        package var providers: [ProviderInfo]
        package var policy: Policy
        package var caps: [String]
        package init(proto: LinkVersion, epoch: String, host: Host, providers: [ProviderInfo], policy: Policy, caps: [String]) {
            self.proto = proto
            self.epoch = epoch
            self.host = host
            self.providers = providers
            self.policy = policy
            self.caps = caps
        }
    }

    package struct TxDelta: Sendable, Equatable {
        package var chatId: String
        package var txRev: Int
        package var upserts: [LinkEntry]
        package var removed: [String]
        package var order: [String]?
        package var turns: [LinkTurn]?
        package var hasEarlier: Bool?
        package init(
            chatId: String, txRev: Int, upserts: [LinkEntry], removed: [String], order: [String]? = nil, turns: [LinkTurn]? = nil,
            hasEarlier: Bool? = nil
        ) {
            self.chatId = chatId
            self.txRev = txRev
            self.upserts = upserts
            self.removed = removed
            self.order = order
            self.turns = turns
            self.hasEarlier = hasEarlier
        }
    }

    package struct Result: Sendable, Equatable {
        package var id: String
        package var ok: Bool
        package var code: ResultCode?
        package var message: String?
        /// Set on a `chat.new`'s result.
        package var chatId: String?
        package var windowId: String?
        /// Set on a finished upload's result (1.1).
        package var blobId: String?
        /// Set on a `board.new`'s result (1.2).
        package var tabId: String?
        /// Set on `folders.list`'s and `folder.add`'s results (1.4).
        package var folders: [Folder]?
        /// Set on `auth.gh`'s result (1.4): the page to open and the one-time code to type there.
        package var url: String?
        package var authCode: String?
        /// Set on `account.refresh`'s and a sign-in's results (1.5, a box): whether the CLI is
        /// signed in there.
        package var signedIn: Bool?
        /// 1.7, with `signedIn: true`: who the CLI there is signed in as, for the Account popup.
        package var account: LinkIdentity?
        /// `account.list` (a box, Claude only): the box's Claude accounts, the one the named chat
        /// runs on (`login`, "main" for the default) and the folder's default for new chats.
        package var accounts: [LinkAccount]?
        package var login: String?
        package var folderLogin: String?
        /// `account.usage`: that account's plan and limits, as its CLI reads them.
        package var reading: PlanReading?
        /// `layout.import`'s (S6): what the box took of the export, item by item.
        package var receipt: LayoutReceipt?
        /// `layout.rollback`'s (S6): the box's layout as an export, for this Mac's own keys.
        package var layout: LayoutExport?
        package init(
            id: String, ok: Bool, code: ResultCode? = nil, message: String? = nil, chatId: String? = nil, windowId: String? = nil,
            blobId: String? = nil, tabId: String? = nil, folders: [Folder]? = nil, url: String? = nil, authCode: String? = nil,
            signedIn: Bool? = nil, account: LinkIdentity? = nil, accounts: [LinkAccount]? = nil, login: String? = nil,
            folderLogin: String? = nil, reading: PlanReading? = nil
        ) {
            self.account = account
            self.accounts = accounts
            self.login = login
            self.folderLogin = folderLogin
            self.reading = reading
            self.id = id
            self.ok = ok
            self.code = code
            self.message = message
            self.chatId = chatId
            self.windowId = windowId
            self.blobId = blobId
            self.tabId = tabId
            self.folders = folders
            self.url = url
            self.authCode = authCode
            self.signedIn = signedIn
        }
    }

    // Session
    case challenge(nonce: String)
    /// `grant` (1.4): the box grant the proof is keyed by; absent for the Mac.
    case hello(proto: LinkVersion, client: Client, proof: String, commands: [CompanionCommand]? = nil, grant: String? = nil)
    case welcome(Welcome)
    case bye(ByeReason)
    /// Kore to the client: the user chose one of its commands in "/". No reply.
    case command(id: String)
    // State
    case snapshot(rev: Int, windows: [LinkWindow], chats: [ChatMeta], extras: LinkExtras? = nil)
    /// `since`: a reconnect's catch-up, all that changed after the revision the client named
    /// (0.3.14); it stands in for the snapshot, so what the client holds stays.
    case delta(rev: Int, windows: [LinkWindow]?, chats: [ChatMeta]?, removed: [String]?, extras: LinkExtras? = nil, since: Int? = nil)
    /// 1.2: the run's grant changed.
    case policy(control: LinkControlLevel)
    // Transcripts
    case txOpen(chatId: String, last: Int?)
    case txMore(chatId: String, count: Int)
    case txClose(chatId: String)
    case txPage(chatId: String, txRev: Int, entries: [LinkEntry], turns: [LinkTurn], hasEarlier: Bool)
    case txDelta(TxDelta)
    case txReset(chatId: String)
    /// 1.2: the conversation before a compaction, ten turns at a time, as `tx.delta`.
    case txEarlier(chatId: String)
    case entryMore(id: String, chatId: String, entryId: String, field: Field, offset: Int)
    case entryChunk(id: String, text: String, offset: Int, total: Int)
    case cardMore(id: String, chatId: String, cardId: String, offset: Int)
    case cardChunk(id: String, text: String, offset: Int, total: Int)
    // Files (1.1): an upload is begun, sent in chunks and ended; its result carries the blob's id,
    // which `chat.send` attaches. `blob.get` reads a transcript attachment in pieces.
    case blobPutBegin(uploadId: String, name: String, mime: String, size: Int, sha256: String)
    case blobPutChunk(uploadId: String, index: Int, data: String)
    case blobPutEnd(uploadId: String)
    case blobGet(id: String, chatId: String, ref: String, variant: Variant, offset: Int)
    case blobChunk(id: String, mime: String, offset: Int, total: Int, data: String)
    /// Phone updates from the Mac (1.13): one part of the phone app the Mac has (`sums`, the
    /// release's SHA256SUMS; `sig`, its signature; `apk`), from `offset`, answered with
    /// `blob.chunk`s, or a `result` with `gone.blob` when the Mac has none. The phone verifies.
    case appGet(id: String, part: String, offset: Int)
    /// A phone's own content-free log (1.13): a Mac or box asks (`logs.get`, from `offset`), the
    /// phone answers `logs.chunk`s (at most 32 Ki characters each) of the one log it read first.
    case logsGet(id: String, offset: Int)
    case logsChunk(id: String, offset: Int, total: Int, text: String)
    // Reads (1.2, with full control): a window's history, and a turn's changes to one file.
    case historyList(id: String, windowId: String, query: String?, archived: Bool, offset: Int)
    case historyPage(id: String, windowId: String, sessions: [HistorySession], more: Bool)
    case diffGet(id: String, chatId: String, turnId: String, path: String)
    case diffHunks(id: String, path: String, hunks: [Hunk], more: Bool)
    // Commands
    case cmd(id: String, LinkCommand)
    case result(Result)
    // Attention
    case attnState(aid: Int, open: [AttnItem], recent: [AttnTurn])
    case attnEvent(aid: Int, op: AttnOp, item: AttnItem?, key: String?, turn: AttnTurn?)
    /// Box 1.12, client to box: whether the client's user is looking at it (and at which chat). A
    /// client that isn't (`onScreen: false`) is sent attention only; one that never says is.
    case presence(onScreen: Bool, chatId: String?)
    /// A type from a newer peer: skipped.
    case unknown(String)

    /// Its type on the wire.
    package var type: String {
        switch self {
        case .challenge: "challenge"
        case .hello: "hello"
        case .welcome: "welcome"
        case .bye: "bye"
        case .command: "command"
        case .snapshot: "snapshot"
        case .delta: "delta"
        case .txOpen: "tx.open"
        case .txMore: "tx.more"
        case .txClose: "tx.close"
        case .txPage: "tx.page"
        case .txDelta: "tx.delta"
        case .txReset: "tx.reset"
        case .txEarlier: "tx.earlier"
        case .policy: "policy"
        case .historyList: "history.list"
        case .historyPage: "history.page"
        case .diffGet: "diff.get"
        case .diffHunks: "diff.hunks"
        case .entryMore: "entry.more"
        case .entryChunk: "entry.chunk"
        case .cardMore: "card.more"
        case .cardChunk: "card.chunk"
        case .blobPutBegin: "blob.put.begin"
        case .blobPutChunk: "blob.put.chunk"
        case .blobPutEnd: "blob.put.end"
        case .blobGet: "blob.get"
        case .blobChunk: "blob.chunk"
        case .appGet: "app.get"
        case .logsGet: "logs.get"
        case .logsChunk: "logs.chunk"
        case .cmd: "cmd"
        case .result: "result"
        case .attnState: "attn.state"
        case .attnEvent: "attn.event"
        case .presence: "presence"
        case .unknown(let t): t
        }
    }

    /// Every type, for the fixture manifest's coverage check.
    package static let types: Set<String> = [
        "challenge", "hello", "welcome", "bye", "command", "snapshot", "delta", "tx.open", "tx.more", "tx.close", "tx.page", "tx.delta", "tx.reset",
        "entry.more", "entry.chunk", "card.more", "card.chunk", "cmd", "result", "attn.state", "attn.event",
        "blob.put.begin", "blob.put.chunk", "blob.put.end", "blob.get", "blob.chunk", "app.get", "logs.get", "logs.chunk",
        "tx.earlier", "policy", "history.list", "history.page", "diff.get", "diff.hunks", "presence",
    ]
}

extension LinkMessage: Codable {
    private enum Key: String, CodingKey {
        case t, nonce, proto, client, proof, commands, epoch, host, providers, policy, caps, reason, rev, windows, chats, removed, chatId, last,
            count, txRev, entries, turns, hasEarlier, upserts, order, id, entryId, field, offset, text, total, cardId, cmd, ok, code,
            message, windowId, aid, open, recent, op, item, key, turn, uploadId, name, mime, size, sha256, index, data, ref, variant, blobId,
            mac, clis, clisHash, control, query, archived, sessions, more, turnId, path, hunks, tabId, grant, folders, ghSignedIn, url, authCode, signedIn, account, onScreen,
            part, accounts, login, folderLogin, reading, arsenalOff, arsenalSwitchRev, since, stateNote, layout, receipt
    }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let t = try c.decode(String.self, forKey: .t)
        func d<T: Decodable>(_ key: Key) throws -> T { try c.decode(T.self, forKey: key) }
        func o<T: Decodable>(_ key: Key) throws -> T? { try c.decodeIfPresent(T.self, forKey: key) }
        func extras() throws -> LinkExtras? {
            let mac: MacState? = try o(.mac)
            let clis: [CLIState]? = try o(.clis)
            let gh: Bool? = try o(.ghSignedIn)
            let hash: String? = try o(.clisHash)
            let off: Bool? = try o(.arsenalOff)
            let switchRev: Int? = try o(.arsenalSwitchRev)
            let note: String? = try o(.stateNote)
            let layout: LayoutState? = try o(.layout)
            return mac == nil && clis == nil && gh == nil && hash == nil && off == nil && switchRev == nil && note == nil && layout == nil
                ? nil
                : LinkExtras(mac: mac, clis: clis, ghSignedIn: gh, clisHash: hash, arsenalOff: off, arsenalSwitchRev: switchRev, stateNote: note, layout: layout)
        }
        switch t {
        case "challenge": self = .challenge(nonce: try d(.nonce))
        case "hello": self = .hello(proto: try d(.proto), client: try d(.client), proof: try d(.proof), commands: try o(.commands), grant: try o(.grant))
        case "welcome":
            self = .welcome(
                .init(
                    proto: try d(.proto), epoch: try d(.epoch), host: try d(.host), providers: try d(.providers), policy: try d(.policy),
                    caps: try d(.caps)))
        case "bye": self = .bye(try d(.reason))
        case "command": self = .command(id: try d(.id))
        case "snapshot": self = .snapshot(rev: try d(.rev), windows: try d(.windows), chats: try d(.chats), extras: try extras())
        case "delta":
            self = .delta(
                rev: try d(.rev), windows: try o(.windows), chats: try o(.chats), removed: try o(.removed), extras: try extras(), since: try o(.since))
        case "policy": self = .policy(control: try d(.control))
        case "tx.earlier": self = .txEarlier(chatId: try d(.chatId))
        case "history.list":
            self = .historyList(
                id: try d(.id), windowId: try d(.windowId), query: try o(.query), archived: try o(.archived) ?? false, offset: try o(.offset) ?? 0)
        case "history.page": self = .historyPage(id: try d(.id), windowId: try d(.windowId), sessions: try d(.sessions), more: try d(.more))
        case "diff.get": self = .diffGet(id: try d(.id), chatId: try d(.chatId), turnId: try d(.turnId), path: try d(.path))
        case "diff.hunks": self = .diffHunks(id: try d(.id), path: try d(.path), hunks: try d(.hunks), more: try d(.more))
        case "tx.open": self = .txOpen(chatId: try d(.chatId), last: try o(.last))
        case "tx.more": self = .txMore(chatId: try d(.chatId), count: try d(.count))
        case "tx.close": self = .txClose(chatId: try d(.chatId))
        case "tx.page":
            self = .txPage(chatId: try d(.chatId), txRev: try d(.txRev), entries: try d(.entries), turns: try d(.turns), hasEarlier: try d(.hasEarlier))
        case "tx.delta":
            self = .txDelta(
                .init(
                    chatId: try d(.chatId), txRev: try d(.txRev), upserts: try d(.upserts), removed: try d(.removed), order: try o(.order),
                    turns: try o(.turns), hasEarlier: try o(.hasEarlier)))
        case "tx.reset": self = .txReset(chatId: try d(.chatId))
        case "entry.more":
            self = .entryMore(id: try d(.id), chatId: try d(.chatId), entryId: try d(.entryId), field: try d(.field), offset: try d(.offset))
        case "entry.chunk": self = .entryChunk(id: try d(.id), text: try d(.text), offset: try d(.offset), total: try d(.total))
        case "card.more": self = .cardMore(id: try d(.id), chatId: try d(.chatId), cardId: try d(.cardId), offset: try d(.offset))
        case "card.chunk": self = .cardChunk(id: try d(.id), text: try d(.text), offset: try d(.offset), total: try d(.total))
        case "blob.put.begin":
            self = .blobPutBegin(uploadId: try d(.uploadId), name: try d(.name), mime: try d(.mime), size: try d(.size), sha256: try d(.sha256))
        case "blob.put.chunk": self = .blobPutChunk(uploadId: try d(.uploadId), index: try d(.index), data: try d(.data))
        case "blob.put.end": self = .blobPutEnd(uploadId: try d(.uploadId))
        case "blob.get":
            self = .blobGet(id: try d(.id), chatId: try d(.chatId), ref: try d(.ref), variant: try d(.variant), offset: try o(.offset) ?? 0)
        case "blob.chunk": self = .blobChunk(id: try d(.id), mime: try d(.mime), offset: try d(.offset), total: try d(.total), data: try d(.data))
        case "app.get": self = .appGet(id: try d(.id), part: try d(.part), offset: try o(.offset) ?? 0)
        case "logs.get": self = .logsGet(id: try d(.id), offset: try o(.offset) ?? 0)
        case "logs.chunk": self = .logsChunk(id: try d(.id), offset: try d(.offset), total: try d(.total), text: try d(.text))
        case "cmd": self = .cmd(id: try d(.id), try d(.cmd))
        case "result":
            var result = Result(
                id: try d(.id), ok: try d(.ok), code: try o(.code), message: try o(.message), chatId: try o(.chatId), windowId: try o(.windowId),
                blobId: try o(.blobId), tabId: try o(.tabId), folders: try o(.folders), url: try o(.url),
                authCode: try o(.authCode), signedIn: try o(.signedIn), account: try? o(.account), accounts: try? o(.accounts),
                login: try? o(.login), folderLogin: try? o(.folderLogin), reading: try? o(.reading))
            result.receipt = try? o(.receipt)
            result.layout = try? o(.layout)
            self = .result(result)
        case "attn.state": self = .attnState(aid: try d(.aid), open: try d(.open), recent: try d(.recent))
        case "attn.event": self = .attnEvent(aid: try d(.aid), op: try d(.op), item: try o(.item), key: try o(.key), turn: try o(.turn))
        case "presence": self = .presence(onScreen: try d(.onScreen), chatId: try o(.chatId))
        default: self = .unknown(t)
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(type, forKey: .t)
        switch self {
        case .challenge(let nonce): try c.encode(nonce, forKey: .nonce)
        case .hello(let proto, let client, let proof, let commands, let grant):
            try c.encode(proto, forKey: .proto)
            try c.encode(client, forKey: .client)
            try c.encode(proof, forKey: .proof)
            try c.encodeIfPresent(commands, forKey: .commands)
            try c.encodeIfPresent(grant, forKey: .grant)
        case .welcome(let w):
            try c.encode(w.proto, forKey: .proto)
            try c.encode(w.epoch, forKey: .epoch)
            try c.encode(w.host, forKey: .host)
            try c.encode(w.providers, forKey: .providers)
            try c.encode(w.policy, forKey: .policy)
            try c.encode(w.caps, forKey: .caps)
        case .bye(let reason): try c.encode(reason, forKey: .reason)
        case .command(let id): try c.encode(id, forKey: .id)
        case .snapshot(let rev, let windows, let chats, let extras):
            try c.encode(rev, forKey: .rev)
            try c.encode(windows, forKey: .windows)
            try c.encode(chats, forKey: .chats)
            try c.encodeIfPresent(extras?.mac, forKey: .mac)
            try c.encodeIfPresent(extras?.clis, forKey: .clis)
            try c.encodeIfPresent(extras?.clisHash, forKey: .clisHash)
            try c.encodeIfPresent(extras?.ghSignedIn, forKey: .ghSignedIn)
            try c.encodeIfPresent(extras?.arsenalOff, forKey: .arsenalOff)
            try c.encodeIfPresent(extras?.arsenalSwitchRev, forKey: .arsenalSwitchRev)
            try c.encodeIfPresent(extras?.stateNote, forKey: .stateNote)
            try c.encodeIfPresent(extras?.layout, forKey: .layout)
        case .delta(let rev, let windows, let chats, let removed, let extras, let since):
            try c.encode(rev, forKey: .rev)
            try c.encodeIfPresent(since, forKey: .since)
            try c.encodeIfPresent(windows, forKey: .windows)
            try c.encodeIfPresent(chats, forKey: .chats)
            try c.encodeIfPresent(removed, forKey: .removed)
            try c.encodeIfPresent(extras?.mac, forKey: .mac)
            try c.encodeIfPresent(extras?.clis, forKey: .clis)
            try c.encodeIfPresent(extras?.clisHash, forKey: .clisHash)
            try c.encodeIfPresent(extras?.ghSignedIn, forKey: .ghSignedIn)
            try c.encodeIfPresent(extras?.arsenalOff, forKey: .arsenalOff)
            try c.encodeIfPresent(extras?.arsenalSwitchRev, forKey: .arsenalSwitchRev)
            try c.encodeIfPresent(extras?.stateNote, forKey: .stateNote)
            try c.encodeIfPresent(extras?.layout, forKey: .layout)
        case .policy(let control): try c.encode(control, forKey: .control)
        case .txEarlier(let chatId): try c.encode(chatId, forKey: .chatId)
        case .historyList(let id, let windowId, let query, let archived, let offset):
            try c.encode(id, forKey: .id)
            try c.encode(windowId, forKey: .windowId)
            try c.encodeIfPresent(query, forKey: .query)
            try c.encode(archived, forKey: .archived)
            try c.encode(offset, forKey: .offset)
        case .historyPage(let id, let windowId, let sessions, let more):
            try c.encode(id, forKey: .id)
            try c.encode(windowId, forKey: .windowId)
            try c.encode(sessions, forKey: .sessions)
            try c.encode(more, forKey: .more)
        case .diffGet(let id, let chatId, let turnId, let path):
            try c.encode(id, forKey: .id)
            try c.encode(chatId, forKey: .chatId)
            try c.encode(turnId, forKey: .turnId)
            try c.encode(path, forKey: .path)
        case .diffHunks(let id, let path, let hunks, let more):
            try c.encode(id, forKey: .id)
            try c.encode(path, forKey: .path)
            try c.encode(hunks, forKey: .hunks)
            try c.encode(more, forKey: .more)
        case .txOpen(let chatId, let last):
            try c.encode(chatId, forKey: .chatId)
            try c.encodeIfPresent(last, forKey: .last)
        case .txMore(let chatId, let count):
            try c.encode(chatId, forKey: .chatId)
            try c.encode(count, forKey: .count)
        case .txClose(let chatId), .txReset(let chatId):
            try c.encode(chatId, forKey: .chatId)
        case .txPage(let chatId, let txRev, let entries, let turns, let hasEarlier):
            try c.encode(chatId, forKey: .chatId)
            try c.encode(txRev, forKey: .txRev)
            try c.encode(entries, forKey: .entries)
            try c.encode(turns, forKey: .turns)
            try c.encode(hasEarlier, forKey: .hasEarlier)
        case .txDelta(let x):
            try c.encode(x.chatId, forKey: .chatId)
            try c.encode(x.txRev, forKey: .txRev)
            try c.encode(x.upserts, forKey: .upserts)
            try c.encode(x.removed, forKey: .removed)
            try c.encodeIfPresent(x.order, forKey: .order)
            try c.encodeIfPresent(x.turns, forKey: .turns)
            try c.encodeIfPresent(x.hasEarlier, forKey: .hasEarlier)
        case .entryMore(let id, let chatId, let entryId, let field, let offset):
            try c.encode(id, forKey: .id)
            try c.encode(chatId, forKey: .chatId)
            try c.encode(entryId, forKey: .entryId)
            try c.encode(field, forKey: .field)
            try c.encode(offset, forKey: .offset)
        case .entryChunk(let id, let text, let offset, let total), .cardChunk(let id, let text, let offset, let total):
            try c.encode(id, forKey: .id)
            try c.encode(text, forKey: .text)
            try c.encode(offset, forKey: .offset)
            try c.encode(total, forKey: .total)
        case .cardMore(let id, let chatId, let cardId, let offset):
            try c.encode(id, forKey: .id)
            try c.encode(chatId, forKey: .chatId)
            try c.encode(cardId, forKey: .cardId)
            try c.encode(offset, forKey: .offset)
        case .blobPutBegin(let uploadId, let name, let mime, let size, let sha256):
            try c.encode(uploadId, forKey: .uploadId)
            try c.encode(name, forKey: .name)
            try c.encode(mime, forKey: .mime)
            try c.encode(size, forKey: .size)
            try c.encode(sha256, forKey: .sha256)
        case .blobPutChunk(let uploadId, let index, let data):
            try c.encode(uploadId, forKey: .uploadId)
            try c.encode(index, forKey: .index)
            try c.encode(data, forKey: .data)
        case .blobPutEnd(let uploadId):
            try c.encode(uploadId, forKey: .uploadId)
        case .blobGet(let id, let chatId, let ref, let variant, let offset):
            try c.encode(id, forKey: .id)
            try c.encode(chatId, forKey: .chatId)
            try c.encode(ref, forKey: .ref)
            try c.encode(variant, forKey: .variant)
            try c.encode(offset, forKey: .offset)
        case .blobChunk(let id, let mime, let offset, let total, let data):
            try c.encode(id, forKey: .id)
            try c.encode(mime, forKey: .mime)
            try c.encode(offset, forKey: .offset)
            try c.encode(total, forKey: .total)
            try c.encode(data, forKey: .data)
        case .appGet(let id, let part, let offset):
            try c.encode(id, forKey: .id)
            try c.encode(part, forKey: .part)
            try c.encode(offset, forKey: .offset)
        case .logsGet(let id, let offset):
            try c.encode(id, forKey: .id)
            try c.encode(offset, forKey: .offset)
        case .logsChunk(let id, let offset, let total, let text):
            try c.encode(id, forKey: .id)
            try c.encode(offset, forKey: .offset)
            try c.encode(total, forKey: .total)
            try c.encode(text, forKey: .text)
        case .cmd(let id, let command):
            try c.encode(id, forKey: .id)
            try c.encode(command, forKey: .cmd)
        case .result(let r):
            try c.encode(r.id, forKey: .id)
            try c.encode(r.ok, forKey: .ok)
            try c.encodeIfPresent(r.code, forKey: .code)
            try c.encodeIfPresent(r.message, forKey: .message)
            try c.encodeIfPresent(r.chatId, forKey: .chatId)
            try c.encodeIfPresent(r.windowId, forKey: .windowId)
            try c.encodeIfPresent(r.blobId, forKey: .blobId)
            try c.encodeIfPresent(r.tabId, forKey: .tabId)
            try c.encodeIfPresent(r.folders, forKey: .folders)
            try c.encodeIfPresent(r.url, forKey: .url)
            try c.encodeIfPresent(r.authCode, forKey: .authCode)
            try c.encodeIfPresent(r.signedIn, forKey: .signedIn)
            try c.encodeIfPresent(r.account, forKey: .account)
            try c.encodeIfPresent(r.accounts, forKey: .accounts)
            try c.encodeIfPresent(r.login, forKey: .login)
            try c.encodeIfPresent(r.folderLogin, forKey: .folderLogin)
            try c.encodeIfPresent(r.reading, forKey: .reading)
            try c.encodeIfPresent(r.receipt, forKey: .receipt)
            try c.encodeIfPresent(r.layout, forKey: .layout)
        case .attnState(let aid, let open, let recent):
            try c.encode(aid, forKey: .aid)
            try c.encode(open, forKey: .open)
            try c.encode(recent, forKey: .recent)
        case .attnEvent(let aid, let op, let item, let key, let turn):
            try c.encode(aid, forKey: .aid)
            try c.encode(op, forKey: .op)
            try c.encodeIfPresent(item, forKey: .item)
            try c.encodeIfPresent(key, forKey: .key)
            try c.encodeIfPresent(turn, forKey: .turn)
        case .presence(let onScreen, let chatId):
            try c.encode(onScreen, forKey: .onScreen)
            try c.encodeIfPresent(chatId, forKey: .chatId)
        case .unknown:
            break
        }
    }

    /// The bytes of the message: compact JSON with sorted keys (the same message is always the
    /// same bytes).
    package func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    package static func decode(_ data: Data) throws -> LinkMessage { try JSONDecoder().decode(LinkMessage.self, from: data) }
}

/// Length-prefixed frames: a 4-byte big-endian length, then that many bytes of JSON.
package enum LinkFrame {
    /// The most a client may send in one message.
    package static let inboundMax = 256 * 1024
    /// The most Kore sends in one.
    package static let outboundMax = 1024 * 1024

    package static func frame(_ payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        var out = Data(bytes: &length, count: 4)
        out.append(payload)
        return out
    }

    /// Takes whole frames off the front of `buffer`. Throws when one is over `max`.
    package static func take(_ buffer: inout Data, max: Int) throws -> [Data] {
        var frames: [Data] = []
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let length = Int(buffer[start]) << 24 | Int(buffer[start + 1]) << 16 | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
            guard length <= max else { throw LinkFrameError.tooLarge(length) }
            guard buffer.count >= 4 + length else { break }
            frames.append(Data(buffer[(start + 4)..<(start + 4 + length)]))
            buffer = Data(buffer[(start + 4 + length)...])
        }
        return frames
    }
}

enum LinkFrameError: Error, Equatable { case tooLarge(Int) }

/// The hello's proof: HMAC-SHA256 over "kore-link/1|" and the challenge's nonce as sent, keyed by
/// the secret from the doorbell's reply. The secret itself never travels on the socket.
package enum LinkProof {
    package static func proof(secret: Data, nonce: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data("kore-link/1|\(nonce)".utf8), using: SymmetricKey(data: secret))
        return Data(mac).base64EncodedString()
    }

    /// Compared in constant time.
    package static func check(_ proof: String, secret: Data, nonce: String) -> Bool {
        guard let given = Data(base64Encoded: proof) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(given, authenticating: Data("kore-link/1|\(nonce)".utf8), using: SymmetricKey(data: secret))
    }

    /// A re-ring's proof within a run: HMAC-SHA256 over "kore-ring/1|" + epoch + "|" + ts, keyed
    /// by the run's secret, base64.
    package static func ringProof(runSecret: Data, epoch: String, ts: Int) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data("kore-ring/1|\(epoch)|\(ts)".utf8), using: SymmetricKey(data: runSecret))
        return Data(mac).base64EncodedString()
    }

    /// Compared in constant time.
    package static func checkRing(_ proof: String, runSecret: Data, epoch: String, ts: Int) -> Bool {
        guard let given = Data(base64Encoded: proof) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(given, authenticating: Data("kore-ring/1|\(epoch)|\(ts)".utf8), using: SymmetricKey(data: runSecret))
    }

    /// Random bytes, base64.
    package static func random(_ count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
    }
}

/// One of a box's Claude accounts (`account.list`): the default (`~/.claude`, id "main") or a
/// folder of `~/.config/claude-accounts`, by its folder's name. Who it is and whether it's
/// signed in, as `claude auth status` says it there; never a token, never a path.
package struct LinkAccount: Codable, Sendable, Equatable, Identifiable {
    package var id: String
    package var email: String?
    package var organization: String?
    package var plan: String?
    /// Nil: its status couldn't be read.
    package var signedIn: Bool?
    /// 1.14: moved here from that device and not used here yet ("from MacBook").
    package var from: String?

    package init(id: String, email: String? = nil, organization: String? = nil, plan: String? = nil, signedIn: Bool? = nil, from: String? = nil) {
        self.from = from
        self.id = id
        self.email = email
        self.organization = organization
        self.plan = plan
        self.signedIn = signedIn
    }

    /// The default account's id on the wire.
    package static let main = "main"
}

/// Who a box's CLI is signed in as (1.7): `AccountIdentity` on the wire, never a token.
package struct LinkIdentity: Codable, Sendable, Equatable {
    package var email: String?
    package var plan: String?
    package var organization: String?
    package var method: String
    package var changeable: Bool
    package var methodID: String?
    package var platform: String?

    package init(_ identity: AccountIdentity) {
        email = identity.email
        plan = identity.plan
        organization = identity.organization
        method = identity.method
        changeable = identity.changeable
        methodID = identity.methodID
        platform = identity.platform
    }

    package var identity: AccountIdentity {
        AccountIdentity(
            email: email, plan: plan, organization: organization, method: method, changeable: changeable, methodID: methodID, platform: platform)
    }
}
