import Foundation
import KoreCore
import KoreNet
import KoreTrust
import LinkProtocol
import Observation
import src

/// A chat on the box that follows its events and state: the link's chat backend.
@MainActor
package protocol HostFollower: AnyObject {
    var chatId: String? { get }
    /// Where its copy stands: what `chat.follow` asks for.
    var following: ChatFollow? { get }
    /// Its chat's events (1.5 `chat.events`).
    func streamed(_ events: ChatEvents)
    /// The box can't send them: the chat is gone, or the grant or the box can't stream them.
    func refused(_ message: String)
    /// Its chat's state from a snapshot or delta; nil once the box closed it.
    func meta(_ meta: ChatMeta?)
    /// The link came up (true) or went (false).
    func linked(_ up: Bool)
}

/// One box over the link: the handshake, the box's state, the chats followed, commands and their
/// results, and the box's local copy. Asleep until a window on the box opens (`retain`), and
/// asleep again once the last one closes: no process, timer or socket.
///
/// While the box can't be reached, commands wait in order and go once it's back. A link that
/// died quietly is noticed by a command's watchdog (10 s, then a probe's 5 s), and while a window
/// shows the box by a probe every 15 s (`onScreen`); off screen and idle, nothing runs. A dead
/// tailnet link goes to SSH at once; otherwise it dials again, waiting longer each time.
@MainActor @Observable
package final class HostConnection {
    package enum Phase: Equatable, Sendable {
        case idle, connecting, online, offline
        /// The box turned the client away: no dialling again until asked.
        case refused(Refused)
    }

    /// Why the box turned this Mac away, as its `bye` said.
    package enum Refused: Equatable, Sendable {
        /// It doesn't know this Mac (`bye auth`).
        case auth
        /// It and this Kore don't speak the same link (`bye version`).
        case version
        /// Another Kore with this Mac's grant took over (`bye replaced`).
        case replaced
        /// Taken offline here (Devices ⋯ Take offline): not dialled until brought online.
        case paused
        /// A box reached only over KoreNet turned this Mac's proof away (`bye unknown`): it holds
        /// this Mac's old key (Kore 0.3.7 made a new one) and there's no SSH to give it the new
        /// one. The line says what to run there.
        case oldKey(String)

        /// The words a box's window and chats say for it.
        package func line(_ alias: String) -> String {
            switch self {
            case .auth: "\(NodeNames.name(alias)) doesn't know this Mac"
            case .version: "\(NodeNames.name(alias)) and this Kore don't match · update one"
            case .replaced: "Another Kore here holds \(NodeNames.name(alias))"
            case .paused: "\(NodeNames.name(alias)) is taken offline on this Mac"
            case .oldKey(let line): line
            }
        }
    }

    /// The box's key in this Mac's stores: its SSH alias, or its KoreNet id once its first
    /// KoreNet welcome rekeyed them (`NodeMigration`).
    package private(set) var alias: String
    /// The name `attach --as` gives; a change takes effect on the next dial.
    package private(set) var grant: String
    @ObservationIgnored private var command: String
    package private(set) var phase = Phase.idle
    /// When the box last said anything, as of the last time it went quiet: what "offline" shows.
    package private(set) var lastHeard: Date?
    package private(set) var windows: [LinkWindow] = []
    package private(set) var folders: [BoxFolder] = []
    /// Why the link last ended, in SSH's or the box's last words ("command not found").
    @ObservationIgnored package private(set) var lastReason: String?
    /// The box closed the last link because this Mac's hello came too late.
    @ObservationIgnored package private(set) var lateHello = false
    /// GitHub's CLI on the box is signed in, as the box last said; nil until it says.
    package private(set) var ghSignedIn: Bool?
    /// The box's kore-host is older than this Kore (`HostWire.older`), as its welcome said.
    package private(set) var hostOlder = false
    /// kore-host's version on the box, as its welcome said.
    @ObservationIgnored package private(set) var hostVersion: String?
    /// The device whose unsigned kore-host build runs on the box, as its welcome said.
    package private(set) var hostUnsigned: String?
    /// The devices waiting at the box for an owner Mac's Allow (`devices.pending`), as it last
    /// said: what the Devices popup lists under Waiting.
    package private(set) var pendingDevices: [PendingDevice] = []
    /// The CLIs' logins on the box, and GitHub's (made on first use).
    @ObservationIgnored package private(set) lazy var accounts = BoxAccounts(connection: self)
    @ObservationIgnored package private(set) var chats: [String: ChatMeta] = [:]
    @ObservationIgnored package private(set) var clis: [CLIState] = []
    /// 0.3.13: the box's hash of `clis` (`LinkExtras.clisHash`), said at each dial so an unchanged
    /// list isn't sent again; nil (from an older box, or none yet) and the box sends it whole.
    @ObservationIgnored package private(set) var clisHash: String?
    /// 0.3.13: the box's "/" lists by their hash (`ChatMeta.commandsHash`): each comes once per
    /// link, and a meta naming one gets it from here.
    @ObservationIgnored package private(set) var commandLists: [String: [LinkSlash]] = [:]
    /// 0.3.14 (S4, §7b): the box run (its welcome's epoch) and the revision this side last applied
    /// in it, said at each dial: a box that kept what changed since sends only that. In memory only:
    /// a Kore started again holds the cache, not a revision, and takes a snapshot.
    @ObservationIgnored package private(set) var boxAt: LinkMessage.Cursor?
    /// The next link names no revision, so it takes a snapshot (as after a Kore start).
    func forgetBoxAt() { boxAt = nil }
    /// The welcome's epoch, until a snapshot or delta gives this side a revision in it.
    @ObservationIgnored private var boxEpoch: String?
    /// A move's held frames being taken (`swap`): the revision the new link's hello named.
    @ObservationIgnored private var catchingUpFrom: LinkMessage.Cursor?
    @ObservationIgnored package private(set) var providers: [ProviderInfo] = []
    /// The welcome's: what the box offers this grant (1.5's "stream" with full control), and the
    /// grant's control.
    @ObservationIgnored package private(set) var caps: [String] = []
    /// The box's own Arsenal switch (F9, cap `arsenal-switch`), as its state last said: off, and
    /// its version (nil: a box without one).
    @ObservationIgnored package private(set) var arsenalOff = false
    @ObservationIgnored package private(set) var arsenalSwitchRev: Int?
    /// 1.10: the last move command's bytes on the link, both ways (a move's cost).
    @ObservationIgnored var lastMoveBytes = 0
    @ObservationIgnored package private(set) var control: LinkControlLevel?
    /// The welcome's caps and control as the link would take them (tests).
    package func welcomed(caps: [String], control: LinkControlLevel?) {
        self.caps = caps
        self.control = control
    }
    @ObservationIgnored package private(set) var cache: HostCache
    /// The CLIs whose login its chats' usage asked for (`LinkChatBackend`): once each.
    @ObservationIgnored var loginsAsked: Set<String> = []

    /// A link up this long counts as stable: the next drop dials again from the shortest wait.
    @ObservationIgnored package var stableAfter: Duration = .seconds(30)
    /// Waits before each dial after the link went, the last repeating.
    @ObservationIgnored package var backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(10), .seconds(30), .seconds(60)]
    /// A dial that hasn't had its welcome by then is given up.
    @ObservationIgnored var handshakeLimit: Duration = .seconds(20)

    /// The route the link is on (or dialling) now; nil while down.
    package private(set) var route: HostRoute?
    /// The link up now: its id and since when, for its `link` line.
    @ObservationIgnored private var linkId: String?
    @ObservationIgnored private var linkUp: Date?
    /// The box's link minor, as its welcome said (1.12 has `usage.since`, `net.node`).
    @ObservationIgnored package private(set) var boxMinor = 0
    /// KoreNet's way to boxes while it's on (`KoreNetSwitch`); nil: SSH only, as before KoreNet.
    package static var net: (any NetRouter)?
    /// This connection's own router (tests); a connection with a test transport uses no other.
    @ObservationIgnored package var router: (any NetRouter)?
    private var activeRouter: (any NetRouter)? { router ?? (makeTransport == nil ? Self.net : nil) }
    /// A pipe's own session to the box, while its link is on the tailnet (`BoxPipe`).
    package var pipeDial: (@Sendable () throws -> NetTransport.Opened)? { activeRouter?.pipeDial(for: self) }
    /// The SSH route's chooser, KoreNet on or off (an enrolled box is reached with this Mac's
    /// identity); nil: today's `attach` with the grant.
    package static var sshNet: (any NetRouter)?
    private var sshRouter: (any NetRouter)? { router ?? (makeTransport == nil ? Self.sshNet : nil) }
    /// Waits (the backoff, the handshake, probes, the unanswered check): a test's virtual clock.
    /// Run where it's called (no hop first), so a test's clock has the wait as soon as the task
    /// that waits has run.
    @ObservationIgnored package var sleep: nonisolated(nonsending) @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// How long a probe waits for any word from the box before the link counts as dead.
    @ObservationIgnored package var probeWait: Duration = .seconds(5)
    /// 0.3.14 (S4, §7b "Patience that follows the network"): the link's round trip, from its checks'
    /// own answers, smoothed; a check waits at least `roundTrips` of them, so a slow link (a phone's
    /// hotspot, a congested uplink) isn't dropped for being slow. Nil until a check is answered.
    @ObservationIgnored package private(set) var roundTrip: Duration?
    package static let roundTrips = 4
    /// The clock a check's round trip is read on (a test's own).
    @ObservationIgnored package var now: @Sendable () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored private var probeSentAt: ContinuousClock.Instant?
    /// A command unanswered this long probes the link.
    @ObservationIgnored package var unansweredAfter: Duration = .seconds(10)
    /// Each box usage ledger line pulled on link-up (`usage.since`), as forwarded usage.
    package static var usageSink: @Sendable (ForwardedRequest) async -> Void = { await KoreUsage.shared.forwarded($0) }
    /// Each plan reading a box heard, pulled with its ledger: evidence for that login's windows.
    package static var planSink: @Sendable (PlanSnapshot) -> Void = { PlanSnapshotLog.shared.append($0) }
    /// Brings every device's usage up to date before the usage card splits a limit: each linked
    /// box's ledger now, and (set by the link at launch) each paired Mac's.
    package static var usageCatchUp: @MainActor @Sendable () async -> Void = { await HostConnection.catchUpBoxUsage() }
    @ObservationIgnored private var skipNet = false
    /// KoreNet was wanted while this Mac's tailnet couldn't dial the box (`preferNet`).
    @ObservationIgnored private var netWhenDialable = false
    /// KoreNet dials that failed in a row: the first falls back to SSH and the next `net.node`
    /// tries again; from the second, SSH holds and one more try comes after `netRetryAfter` (a
    /// tailnet that refuses never flaps the link between routes). A KoreNet link up, a relink or
    /// a stop clears it.
    @ObservationIgnored private var netFailures = 0
    /// The box's nodes heard online (`peerOnline`), counted; and the count when the KoreNet dial
    /// under way began. A dial that fails after a node came online meanwhile (the box moved to
    /// it while this one dialled the old) isn't a KoreNet failure: KoreNet is dialled again now,
    /// with no hold (Arsenal's c07: held 30 s, and nothing cleared it).
    @ObservationIgnored private var nodeOnlines = 0
    @ObservationIgnored private var netDialFrom = 0
    @ObservationIgnored private var netRetry: Task<Void, Never>?
    @ObservationIgnored private var netHeldOff = false
    /// The box turned this Mac's proof away over KoreNet (`bye unknown`: it holds an older key)
    /// while SSH reaches it: the link stays on SSH, where its key is taken (`rekey`), and only a
    /// session that proves the key it has now (`attach --proto 2`) lets KoreNet be tried again.
    @ObservationIgnored private var refusedOnNet = false
    /// The order this link last came up on KoreNet in (every link's ups counted): an upgrade
    /// that gave up before it ("Can't reach Tailscale") has nothing left to say.
    @ObservationIgnored private(set) var netUpAt: Int?
    private(set) static var netUps = 0
    @ObservationIgnored var netRetryAfter: Duration = .seconds(30)
    @ObservationIgnored private var redialNow = false
    /// Done backing off (`triesAtLongest` at the longest wait): an event dials again at once, and
    /// with none it's tried again every `parkedRetry` (0.3.10b, the owner: never waiting for ever;
    /// mybox sat 1.5 h after a timed-out hello at its reboot until Check again).
    @ObservationIgnored package private(set) var parked = false
    @ObservationIgnored package var parkedRetry: Duration = .seconds(120)
    package static let triesAtLongest = 3
    /// The route being dialled while the link is down (the reconnect card says which).
    package private(set) var trying: HostRoute?
    /// The routes tried since the link was last up, in order (`net`, `ssh`).
    package private(set) var tried: [String] = []
    /// Given up: past its backoff, or `giveUpDials` dials failed since it was last up (events that
    /// start the backoff again can't keep it trying for ever). Only an event or Try again dials.
    package private(set) var gaveUp = false
    package static let giveUpDials = 16
    /// After a network change: this many dials, `quickWait` apart at most (about a minute), before
    /// the backoff's longer waits and parking.
    static let quickTriesAfterNetwork = 12
    package static let quickWait: Duration = .seconds(5)
    @ObservationIgnored private var quickTries = 0
    /// After the box came online (`peerOnline`): a dial refused tries again after each of these.
    static let onlineWaits: [Duration] = [.seconds(2), .seconds(5), .seconds(10)]
    @ObservationIgnored private var onlineTries: [Duration] = []
    /// The pace (backoff step, quick tries) starts afresh on an event (a network change, the box's
    /// node online) at most this often: flapping Wi-Fi never keeps a box that's down dialled every 5 s.
    static let freshAtMostEvery: Duration = .seconds(120)
    /// Quick dials (a network change's own, and its quick tries) at most this many per `quickSpan`.
    static let quickDialsMax = 24
    static let quickSpan: Duration = .seconds(600)
    @ObservationIgnored private var freshAt: ContinuousClock.Instant?
    @ObservationIgnored private var quickDials: [ContinuousClock.Instant] = []
    @ObservationIgnored private var failedDials = 0
    @ObservationIgnored private var wantsNet = false
    @ObservationIgnored private var switching = false
    @ObservationIgnored private var dials = 0
    @ObservationIgnored private var transportDial = 0
    /// The dial whose link last carried the box's `net.node`.
    @ObservationIgnored private var nodeDial: Int?
    @ObservationIgnored private var ownUp = 0
    /// Frames heard on any link so far (a probe's answer is any of them).
    @ObservationIgnored package private(set) var heardCount = 0
    @ObservationIgnored private var probing: Task<Void, Never>?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    @ObservationIgnored private var usageWaits: [String: CheckedContinuation<UsageWire.Page?, Never>] = [:]
    @ObservationIgnored private var netSwitchWaits: [String: CheckedContinuation<NetSwitchWire.Result?, Never>] = [:]
    @ObservationIgnored private var rekeyWaits: [String: (wait: CheckedContinuation<RekeyWire.Result?, Never>, taken: @MainActor () -> Void)] = [:]
    /// Moving this Mac's key to its enclave one at this box (RC1) isn't done, and why, in one line:
    /// its kore-host is too old to take it, or it refused (this Mac's clock off). Nil otherwise.
    package private(set) var keyNote: String?
    /// The box found state of its own unreadable this run and rebuilt it (F24), in one line.
    package private(set) var stateNote: String?
    /// Who lays out this box's windows (S6): `active`, the box; absent, a box from before.
    package private(set) var layout: LayoutState?
    /// The box's windows or its layout state came in (a snapshot or a delta that names them).
    @ObservationIgnored package var onLayout: (() -> Void)?
    @ObservationIgnored private var jobWaits: [String: CheckedContinuation<JobWire.Result?, Never>] = [:]
    @ObservationIgnored private var usageCursor: Int?
    @ObservationIgnored private var usagePull: Task<Void, Never>?
    /// Writes to the copy wait while its folder moves (a rekey).
    @ObservationIgnored private var cacheHeld = false
    @ObservationIgnored private var heldWrites = false
    /// Probes sent (tests).
    @ObservationIgnored package private(set) var probes = 0
    /// When a copy with the box last moved bytes (its pipes are sessions of their own).
    @ObservationIgnored private var bulkAt: ContinuousClock.Instant?
    /// Unanswered probes asked again since bytes were last heard moving.
    @ObservationIgnored private var bulkAsks = 0
    /// Bytes moved within this long: the box is alive, however slow its answer.
    @ObservationIgnored package var bulkAlive: Duration = .seconds(20)
    /// How many times an unanswered probe is asked again while bytes move, each wait twice the last.
    static let bulkAsksMax = 3
    /// Probes that ask again before the link counts as dead, each wait twice the last: a network
    /// change's (a roam or a dip). With no window showing the box, `patientAsksMax` more times
    /// (5 + 10 + 20 s); with one, `patientAsksShown` (5 + 10 s), so a dead link on screen falls
    /// back to SSH within 20 s even after a network change (the on-screen beat waits while a
    /// probe is out). The beat itself, a wake, a command or the app coming forward end a dead link
    /// on their first wait.
    static let patientProbes: Set<String> = ["network"]
    static let patientAsksMax = 2
    static let patientAsksShown = 1

    /// A copy with the box moved bytes (its meter): the box is alive. On a slow uplink a copy's
    /// bytes queue ahead of the link's own frames, and a probe's answer comes late; that's no
    /// reason to drop the link (2026-12-05: "probe unanswered" mid-copy, then every copy lost).
    package func bulkMoved() {
        bulkAt = .now
        bulkAsks = 0
    }
    /// The windows showing the box now (on screen, not hidden or covered), by key: only while one
    /// does, an idle link is checked every `onScreenCheck`. Off screen, nothing runs.
    @ObservationIgnored private var shownBy: Set<String> = []
    @ObservationIgnored private var looker: Task<Void, Never>?
    /// How often a link a window shows is checked while it's up (a probe: any word back).
    @ObservationIgnored package var onScreenCheck: Duration = .seconds(15)
    /// 0.3.14 (the owner: few bytes): frames from the box other than a check's own answer. A beat
    /// that comes after some is skipped: the box is talking, the link is alive.
    @ObservationIgnored private var talked = 0
    @ObservationIgnored private var probeAsked: String?
    /// How long its probe waits for any word: shorter than `probeWait`, so a dead tailnet is left
    /// within 20 s of going quiet (the beat, this wait, SSH's dial).
    @ObservationIgnored package var onScreenWait: Duration = .seconds(2)
    /// A probe went unanswered on KoreNet: the tailnet to the box is dead, so the next dial is
    /// SSH at once and KoreNet is held off (a box node coming online lifts it).
    @ObservationIgnored private var netDead = false
    /// After a box's `restart` while on KoreNet: the waits (from the restart) before each dial
    /// of every node it's known on at once, whatever the tailnet says of them (its control
    /// server is seconds late with a node coming online). SSH only after the last.
    static let restartDials: [Duration] = [.zero, .seconds(1), .seconds(2), .seconds(5)]
    /// The waits left, each from the dial before.
    @ObservationIgnored private var restartWaits: [Duration] = []
    @ObservationIgnored private var everyNodeNext = false
    /// The dial under way tries every known node of the box at once (`restartDials`).
    @ObservationIgnored private(set) var everyNode = false

    /// Bytes on the link by frame type, each way, as sent and as they went (`LinkZip`), over every
    /// dial of this connection.
    @ObservationIgnored package let linkBytes = LinkBytes()
    /// This dial's sending lane: in order, the large frames deflated once the box said it reads
    /// them; urgent ones (a Stop, a lower) never wait behind it.
    @ObservationIgnored private var lane = LinkZipLane()
    /// Says it reads deflated frames to a box that does (a test makes this Mac one from before).
    @ObservationIgnored var takesDeflate = true

    /// Every frame this Mac sends, through this dial's lane.
    private func put(_ payload: Data, urgent: Bool = false) {
        guard let transport else { return }
        lane.send(payload, urgent: urgent) { transport.send($0, urgent: urgent) }
    }

    /// A test's transport; nil dials SSH with the grant and command as they are then.
    @ObservationIgnored private let makeTransport: (@MainActor () -> any HostTransport)?
    @ObservationIgnored private var transport: (any HostTransport)?
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private var pinger: Task<Void, Never>?
    @ObservationIgnored private var redial: Task<Void, Never>?
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var users = 0
    /// What holds the link, by kind (owner 2026-12-05: "the existence of a window should be the
    /// actuator for the connection request if it ever fails").
    @ObservationIgnored private var holds: [Hold: Int] = [:]
    /// The box's snapshot came on this link: commands go straight out.
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var heard = false
    @ObservationIgnored private var heardAt: Date?
    @ObservationIgnored private var serial = 0
    /// Commands' ids end with this run's own tag: a box keeps recent `chat.call` ids, so ids
    /// never repeat across runs.
    @ObservationIgnored private let tag = String(UUID().uuidString.prefix(8)).lowercased()
    /// Commands a dropped link sends again (forwarded calls: the box answers a repeat once).
    @ObservationIgnored private var resend: [String: Data] = [:]
    /// Of those, the messages kept on disk across a quit (only sends: a Stop, a compaction or a
    /// rollback from before a quit never runs after it), with when and for which chat.
    @ObservationIgnored private var kept: [String: (at: Date, chatId: String)] = [:]
    /// Messages dropped for waiting too long, by chat: said in the chat when it follows.
    @ObservationIgnored private var expired: [String: Int] = [:]
    @ObservationIgnored private var outbox: [(id: String, payload: Data)] = []
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var waiting: [String: CheckedContinuation<LinkMessage.Result, Never>] = [:]
    @ObservationIgnored private var folderAsks: [String: CheckedContinuation<[BoxFolder], Never>] = [:]
    @ObservationIgnored private var historyAsks: [String: CheckedContinuation<[HistorySession], Never>] = [:]
    @ObservationIgnored private var followers: [String: Weak] = [:]
    @ObservationIgnored private var wantRaw: Set<String> = []
    /// Forwarded calls waiting, and their answers as the box gave them (`ChatCallResult`).
    @ObservationIgnored private var calls: Set<String> = []
    @ObservationIgnored private var answers: [String: ChatCallResult] = [:]
    @ObservationIgnored private var uploadWaits: [String: CheckedContinuation<LinkMessage.Result, Never>] = [:]
    /// `blob.get`s waiting for their piece (nil: refused, or the link went).
    @ObservationIgnored private var pieceWaits: [String: CheckedContinuation<(offset: Int, total: Int, data: String)?, Never>] = [:]
    @ObservationIgnored private var raws: [String: Data] = [:]
    @ObservationIgnored private var early: [String: LinkMessage.Result] = [:]
    @ObservationIgnored private var saveQueued = false
    @ObservationIgnored private var snapshotWatchers: [String: @MainActor () -> Void] = [:]
    @ObservationIgnored private var linkWatchers: [String: @MainActor (Bool) -> Void] = [:]
    /// Told the ids of chats whose meta came (a snapshot's every chat, a delta's), by key.
    @ObservationIgnored private var metaWatchers: [String: @MainActor ([String]) -> Void] = [:]
    /// Told when the box's windows or chats changed (a snapshot, a delta that names either), by key.
    @ObservationIgnored private var tabWatchers: [String: @MainActor () -> Void] = [:]
    @ObservationIgnored private var attentionWatchers: [String: @MainActor (_ chatId: String, _ ended: AttnTurn?) -> Void] = [:]
    /// What in the box's chats needs the user, from its `attn.*` (F30).
    package private(set) var attention = BoxAttention()
    /// F30 (S6c): each box chat's last attention id for a turn end this Mac hasn't said it saw.
    @ObservationIgnored private var unacked: [String: Int] = [:]
    @ObservationIgnored private var acking: [String: Int] = [:]
    /// Box windows' open explorer folders (1.8 `fs.watch`), by window, and who hears their changes.
    @ObservationIgnored var fileWatchers: [String: (folders: Set<String>, changed: (@MainActor (BoxChange) -> Void)?)] = [:]
    /// Running box copies' progress (1.11 `fs.progress`), by command id.
    @ObservationIgnored var fileCopies: [String: BoxCopyRun] = [:]
    /// Running folder Info counts' totals (`fs.usage`), by command id.
    @ObservationIgnored var fileUsages: [String: BoxUsageRun] = [:]
    /// Running searches' pages (1.8 `fs.hits`), by command id.
    @ObservationIgnored var fileHits: [String: @MainActor ([FileHit]) -> Void] = [:]
    /// `sync.changed`'s readers, by the box folder they sync.
    @ObservationIgnored private var syncReaders: [String: @MainActor (Data) -> Void] = [:]
    /// 1.8's pushes' readers (`BoxStreams.key`): a terminal's, a git root's.
    @ObservationIgnored var boxReaders: [String: @MainActor (Data) -> Void] = [:]
    /// D1: the box chat this Mac shows in each of the box's windows, by window id ("" for a tab
    /// that isn't one), said to the box (`window.shown`) as it changes and again at each link.
    @ObservationIgnored private var shownTabs: [String: String] = [:]

    private struct Weak {
        weak var follower: (any HostFollower)?
    }

    /// The Mac's grant name on the box (`kore-host allow <name>`), unless set otherwise.
    package static let defaultGrant = "laptop"

    package init(
        alias: String, grant: String = defaultGrant, command: String = SSHTransport.defaultCommand, cache: HostCache? = nil,
        transport: (@MainActor () -> any HostTransport)? = nil
    ) {
        self.alias = alias
        self.grant = grant
        self.command = command
        self.cache = cache ?? HostCache(alias: alias)
        makeTransport = transport
        if let state = self.cache.state() {
            windows = state.windows
            chats = Dictionary(state.chats.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
            for meta in state.chats { if let hash = meta.commandsHash, let commands = meta.commands { commandLists[hash] = commands } }
            clis = state.clis
            providers = state.providers
            folders = state.folders
            lastHeard = state.updated.map(Date.init(timeIntervalSince1970:))
            heardAt = lastHeard
            usageCursor = state.usageCursor
            attention = BoxAttention(heardAt: state.attnAt)
        }
        // Sends a quit Kore didn't get to: they go once the box is back; their answers aren't
        // waited on (the chat shows them when the box does).
        let now = Date()
        for pending in self.cache.outbox() {
            guard let at = pending.at, now.timeIntervalSince(at) < HostCache.sendLifetime else {
                if let chat = pending.chatId { expired[chat, default: 0] += 1 }
                HostLog.note(alias, "send expired", pending.id)
                continue
            }
            outbox.append((pending.id, pending.payload))
            resend[pending.id] = pending.payload
            if let chat = pending.chatId { kept[pending.id] = (at, chat) }
        }
        if !expired.isEmpty { keepOutbox() }
    }

    // MARK: Shared, per alias

    /// Held now: what `existing` and `live` give. Kept in an observed board, so whatever reads a
    /// box's link (a Devices row, a dot, a window's title icon) draws again when a link comes or
    /// goes, in every window, whichever one held it.
    static var open: [String: HostConnection] {
        get { HeldLinks.shared.open }
        set { HeldLinks.shared.open = newValue }
    }
    /// Every alias's one connection, held or asleep. Kept after the last release, so a holder that
    /// took it before then (a window made while the Welcome held the box) and retains it after
    /// links the same one everyone else gets: one `attach` per alias, never a second Kore here
    /// replacing the first (`bye replaced`).
    private static var made: [String: HostConnection] = [:]

    /// The box's link while something holds it, else nil: nothing is made or dialed.
    package static func existing(_ alias: String) -> HostConnection? { open[alias] }

    /// The alias's connection, made on first ask; the same one ever after, held or not. A grant
    /// or command given is the next dial's.
    package static func named(_ alias: String, grant: String? = nil, command: String? = nil) -> HostConnection {
        // An alias whose stores moved to the box's KoreNet id is that id's connection.
        let alias = current(alias)
        if let connection = open[alias] ?? made[alias] {
            if let grant, grant != connection.grant { connection.grant = grant }
            if let command, command != connection.command { connection.command = command }
            return connection
        }
        let connection = HostConnection(alias: alias, grant: grant ?? defaultGrant, command: command ?? SSHTransport.defaultCommand)
        open[alias] = connection
        made[alias] = connection
        return connection
    }

    /// The box was forgotten on this Mac: its link ends for good and leaves, so the next ask
    /// makes a new one (a re-add starts as a first add). Whatever still holds this one holds a
    /// link that never dials again.
    package static func forget(_ key: String) {
        var seen = Set<ObjectIdentifier>()
        for connection in [open[key], made[key]].compactMap({ $0 }) where seen.insert(ObjectIdentifier(connection)).inserted {
            connection.forgotten = true
            connection.stop()
            connection.pendingDevices = []
        }
        open[key] = nil
        made[key] = nil
    }

    /// Forgotten on this Mac (`forget`): it never dials, and writes nothing back.
    @ObservationIgnored package private(set) var forgotten = false

    /// The key a box is kept under now: an alias rekeyed to its KoreNet id gives the id.
    package static func current(_ key: String) -> String {
        guard !NodeDirectory.isNodeKey(key), made[key] == nil else { return key }
        return NodeDirectory.shared.all.values.first { $0.ssh == key && $0.rekeyed }?.id.raw ?? key
    }

    /// Kore is quitting: each linked box is told goodbye (its shells end with it, as a Mac's do)
    /// and the words are written before Kore goes. SSH carries them on after.
    package static func quitAll() {
        for connection in open.values { connection.quit() }
    }

    /// Kore is quitting: this box is told goodbye, the words written before Kore goes.
    func quit() {
        guard ready, let transport else { return }
        // What waits to be deflated goes first.
        lane.flush()
        transport.send(HostWire.bye())
        transport.drain(timeout: 0.5)
    }

    /// The alias's connection while a window holds it; nil otherwise (nothing is made).
    package static func live(_ alias: String) -> HostConnection? { open[alias] }

    /// Makes `connection` its alias's, as `named` would have made it: a test's, over a transport
    /// and a copy of its own.
    package static func adopt(_ connection: HostConnection) {
        open[connection.alias] = connection
        made[connection.alias] = connection
    }

    /// What holds a link, and so what a drop does.
    package enum Hold: Sendable {
        /// A window showing the box (its box window, the Welcome on it, its History or logins):
        /// opened, it dials at once, skipping any wait; while it's open a drop dials again on
        /// the backoff.
        case window
        /// Something that needs the box now (a command's carry, a move, an Arsenal call, a
        /// phone's ask): dials at once, and keeps trying while it holds.
        case need
        /// Something that keeps a link it has (a kept sync, the Devices popup): no idle cost, and
        /// a drop isn't dialled again on a timer; the next window or need dials it.
        case keep
    }

    /// A window or a need holds it: a drop dials again on the backoff. Held only by keepers, a
    /// drop waits for one (`waitsForNeed`).
    package var wanted: Bool { (holds[.window] ?? 0) + (holds[.need] ?? 0) > 0 }
    /// A window on the box holds it now.
    package var windowOpen: Bool { (holds[.window] ?? 0) > 0 }
    /// Down with no window or need holding it: nothing dials until one comes ("offline ·
    /// reconnects when opened").
    package private(set) var waitsForNeed = false
    /// A window on a box opened (KoreNet's helper, waiting to restart, starts now).
    package static var windowOpened: (@MainActor (HostConnection) -> Void)?

    /// Held once more. The first hold starts the link; a window or a need dials a link that's
    /// down at once, skipping any wait. A keeper's hold never dials a link that waits for a need.
    package func retain(_ hold: Hold = .need) {
        if !forgotten, Self.open[alias] == nil { Self.open[alias] = self }
        users += 1
        holds[hold, default: 0] += 1
        if users == 1 { activeRouter?.using(self, true) }
        if hold == .window { Self.windowOpened?(self) }
        if users == 1 {
            waitsForNeed = false
            dial()
        } else if hold != .keep {
            dialNow()
        }
    }

    /// Held once less: the link ends with the last hold, and nothing of it runs. With only
    /// keepers left, a link that's down stops trying (no timer dials it for nobody).
    package func release(_ hold: Hold = .need) {
        users = max(0, users - 1)
        holds[hold] = max(0, (holds[hold] ?? 0) - 1)
        guard users == 0 else {
            if !wanted, transport == nil, !waitsForNeed, redial != nil || parked { waitForNeed() }
            return
        }
        stop()
        activeRouter?.using(self, false)
        if Self.open[alias] === self { Self.open[alias] = nil }
    }

    /// Something needs the box now (a command, a sync's run, a phone's ask): a link waiting for a
    /// need dials at once.
    package func need() {
        guard users > 0, waitsForNeed else { return }
        dialNow()
    }

    /// Down: dials now, its backoff from the start (a window opened, a need came). A link that
    /// isn't waiting to dial again (refused, taken offline) stays as it is.
    private func dialNow() {
        guard users > 0, transport == nil, !forgotten, redial != nil || parked || waitsForNeed else { return }
        redial?.cancel()
        redial = nil
        attempts = 0
        failedDials = 0
        // A link that waited for a window connects afresh: "Connecting…" from the first frame,
        // not a reconnect card.
        if waitsForNeed, case .offline = phase { phase = .connecting }
        waitsForNeed = false
        dial()
    }

    /// Nothing that holds it wants it now: no dial until a window or a need.
    private func waitForNeed() {
        redial?.cancel()
        redial = nil
        restartWaits = []
        parked = false
        if trying != nil { trying = nil }
        guard !waitsForNeed else { return }
        waitsForNeed = true
        HostLog.note(alias, "waiting", "no window · dials when opened or needed")
    }

    /// Whether a window (or a carry) holds it now.
    package var inUse: Bool { users > 0 }

    /// The connections held now.
    package static var held: [HostConnection] { Array(open.values) }

    /// kore-host's path on the box, as the next SSH dial runs it.
    package var sshCommand: String { command }

    /// The alias SSH reaches the box by.
    package var sshAlias: String { NodeDirectory.shared.sshAlias(forKey: alias) ?? alias }

    /// What the box is called in words.
    package var name: String { NodeNames.name(alias) }

    package var isOnline: Bool { phase == .online && ready }
    /// A command sent and never answered, the link gone: the box may or may not have run it.
    var lostLine: String { "Lost \(NodeNames.name(alias)) before it answered" }
    /// A dial is under way (a KoreNet dial that failed falls back to SSH at once, its phase still
    /// `.offline`): what waits for the link waits on, rather than taking it for an end.
    package var dialing: Bool { transport != nil && !ready }

    /// The box as this link's KoreNet session proved it (tailnet, or SSH `attach --proto 2`): its
    /// record and its book's rev; nil on a plain SSH grant link or while down.
    package var netPeer: NetPeer? { (transport as? NetTransport)?.peer }
    /// Which dial the link is on now: a link that dropped and came back is another.
    package var dialNumber: Int { transportDial }
    /// The box said who it is (`net.node`) on the link up now.
    var nodeHeardOnLink: Bool { transport != nil && nodeDial == transportDial }

    /// A link that takes a merging `devices.set` is ready (every route, every time): an owner Mac
    /// catches the box up on what it issued (KoreLink's `MacNet`).
    package static var devicesCatchUp: (@MainActor (HostConnection) -> Void)?
    /// A box answered a `devices.set` on this link.
    package static var devicesResult: (@MainActor (HostConnection, DevicesWire.Result) -> Void)?
    /// A box's service asking for the owner's Allow, and that ask over (KoreLink shows the card).
    package static var serviceAsked: (@MainActor (HostConnection, ServiceWire.Ask) -> Void)?
    package static var serviceAskOver: (@MainActor (HostConnection, String) -> Void)?

    /// The box's device id, as KoreNet proved it or the directory keeps it.
    package var boxDevice: UUID? { netPeer?.record.id ?? NodeDirectory.shared.entry(forKey: alias)?.device }

    /// The owner's answer to a service's card.
    package func serviceAnswer(_ answer: ServiceWire.Answer) { put(BoxTools.encode(answer)) }

    /// Dials again now (a refused link, after the user fixed the grant).
    package func retry() {
        guard users > 0, transport == nil else { return }
        redial?.cancel()
        attempts = 0
        dial()
    }

    /// Runs `action` after each snapshot (each time the link comes up); nil stops it.
    func onSnapshot(_ key: String, _ action: (@MainActor () -> Void)?) { snapshotWatchers[key] = action }

    /// Told, by key, when the link comes up (true, the box's state in) or goes (false): what a
    /// transfer waiting on the box resumes on, with no polling of its own.
    package func onLink(_ key: String, _ action: (@MainActor (Bool) -> Void)?) { linkWatchers[key] = action }

    /// Hands each `sync.changed` for a box folder to `read` (its frame's bytes); nil stops it.
    /// Watches chats' metas as they come (1.10: a moved chat's replica, followed or not).
    package func onChatMeta(_ key: String, _ action: (@MainActor ([String]) -> Void)?) { metaWatchers[key] = action }

    /// Runs `action` each time the box's windows or chats change: a snapshot, or a delta naming
    /// either (a chat opened on the box, the phone, another Mac). Nil stops it.
    package func onTabs(_ key: String, _ action: (@MainActor () -> Void)?) { tabWatchers[key] = action }

    /// A chat's attention changed (F30): its cards, or a turn end that's news (one this Mac
    /// doesn't follow).
    package func onAttention(_ key: String, _ action: (@MainActor (_ chatId: String, _ ended: AttnTurn?) -> Void)?) {
        attentionWatchers[key] = action
    }

    private func attentionChanged(_ chatId: String, _ ended: AttnTurn?) {
        for watcher in attentionWatchers.values { watcher(chatId, ended) }
    }

    /// The chat showed here: the box hears this Mac saw its turn ends so far (`attn.ack`), and every
    /// viewer drops them (F30). Only to a box that keeps them (0.3.14); once for each.
    package func sawAttention(_ chatId: String) {
        guard let seen = unacked[chatId], acking[chatId] != seen, isOnline, caps.contains(LayoutExport.authorityCap) else { return }
        acking[chatId] = seen
        Task { @MainActor [weak self] in
            guard let result = await self?.command({ HostWire.command(id: $0, .control(.attnAck, ControlArgs(chatId: chatId, seen: seen))) }) else { return }
            if self?.acking[chatId] == seen { self?.acking[chatId] = nil }
            if result.ok, self?.unacked[chatId] == seen { self?.unacked[chatId] = nil }
        }
    }

    func onSync(_ folder: String, _ read: (@MainActor (Data) -> Void)?) { syncReaders[folder] = read }

    // MARK: Following chats

    package func follow(_ follower: any HostFollower) {
        guard let id = follower.chatId else { return }
        followers[id] = Weak(follower: follower)
        attention.seen(id)
        if let count = expired.removeValue(forKey: id) {
            follower.refused(count == 1 ? "A message from before Kore quit waited over a day and wasn't sent" : "\(count) messages from before Kore quit waited over a day and weren't sent")
        }
        if ready { askEvents(follower) }
    }

    /// Something follows the chat now (its tab is open): its copy here keeps up live.
    package func isFollowed(_ chatId: String) -> Bool { followers[chatId]?.follower != nil }

    package func unfollow(_ follower: any HostFollower) {
        guard let id = follower.chatId, followers[id]?.follower === follower else { return }
        followers[id] = nil
        if ready, streams { put(StreamWire.encode(ChatUnfollow(chatId: id))) }
    }

    /// The box streams chats to this grant (1.5, full control).
    package var streams: Bool { caps.contains("stream") }

    /// Sends a message that gets no answer (a key, a size) while linked; false, and nothing
    /// sent, while not: it isn't kept for later.
    @discardableResult
    package func post(_ payload: Data) -> Bool {
        guard ready, transport != nil else { return false }
        put(payload)
        return true
    }

    private func askEvents(_ follower: any HostFollower) {
        guard streams else {
            return follower.refused(control == .full ? "\(NodeNames.name(alias)) needs an update to open its chats" : "\(NodeNames.name(alias)) lets this Mac only watch: set it up again")
        }
        if let ask = follower.following { put(StreamWire.encode(ask)) }
    }

    // MARK: Commands

    /// Sends a command (`payload` gets its id) and waits for its result: at once while linked,
    /// else when the link is back.
    package func command(_ payload: (String) -> Data, urgent: Bool = false) async -> LinkMessage.Result {
        await command(payload, resending: false, urgent: urgent)
    }

    /// Commands that go ahead of what was sent before them (`HostTransport.send(_:urgent:)`).
    private var urgentIds: Set<String> = []
    /// 0.3.14 (S4, F14): commands waiting on their answer, as sent; one answered `unknown.ref` (the
    /// box didn't know what it named: this side may be ahead of it) is asked once more after the
    /// box's next state, and its second answer stands.
    private var sentNow: [String: Data] = [:]
    private var askAgain: [String] = []
    private var askedAgain: Set<String> = []

    /// `resending`: a link that drops before the answer sends it again once it's back (a forwarded
    /// call, which the box runs once per id).
    private func command(_ payload: (String) -> Data, resending: Bool, keeping chatId: String? = nil, urgent: Bool = false) async -> LinkMessage.Result {
        serial += 1
        let id = "c\(serial).\(tag)"
        let data = payload(id)
        if urgent { urgentIds.insert(id) }
        sentNow[id] = data
        defer {
            urgentIds.remove(id)
            sentNow[id] = nil
            askedAgain.remove(id)
        }
        if case .refused(let why) = phase { return LinkMessage.Result(id: id, ok: false, code: .unknown, message: why.line(name)) }
        if resending {
            resend[id] = data
            if let chatId { kept[id] = (Date(), chatId) }
            keepOutbox()
        }
        defer { answered(id) }
        return await withCheckedContinuation { continuation in
            waiting[id] = continuation
            if ready, transport != nil {
                inFlight.insert(id)
                put(data, urgent: urgent)
                armWatchdog()
            } else {
                outbox.append((id, data))
                need()
            }
        }
    }

    /// A command whose result's own bytes are wanted too (fields 1.4's types don't read).
    func commandRaw(_ payload: (String) -> Data, resend: Bool = false) async -> (LinkMessage.Result, Data?) {
        await commandRaw(payload, resending: resend)
    }

    private func commandRaw(_ payload: (String) -> Data, resending: Bool) async -> (LinkMessage.Result, Data?) {
        var asked = ""
        let result = await command({ id in
            asked = id
            wantRaw.insert(id)
            return payload(id)
        }, resending: resending)
        wantRaw.remove(asked)
        return (result, raws.removeValue(forKey: result.id))
    }

    /// One forwarded backend call on a chat (1.5 `chat.call`): its answer, typed, sent again after
    /// a drop. A message carries the chat's Arsenal tier and any note owed (1.6).
    package func call(_ chatId: String, _ command: ChatCommand, arsenal: String? = nil, arsenalUntil: Int64? = nil, note: String? = nil, urgent: Bool = false) async -> ChatCallResult {
        var asked = ""
        let result = await self.command({ id in
            asked = id
            calls.insert(id)
            return StreamWire.encode(ChatCall(id: id, chatId: chatId, command: command, arsenal: arsenal, arsenalUntil: arsenalUntil, note: note))
        }, resending: true, keeping: Self.keeps(command) ? chatId : nil, urgent: urgent)
        calls.remove(asked)
        return answers.removeValue(forKey: result.id) ?? ChatCallResult(id: result.id, ok: result.ok, code: result.code, message: result.message)
    }

    /// Uploads a file to the box (1.1's `blob.put.*`): its blob id, or why not.
    package func upload(_ data: Data, name: String, mime: String) async -> Result<String, HostRefusal> {
        guard ready, transport != nil else { return .failure(HostRefusal(message: "\(NodeNames.name(alias)) can't be reached")) }
        serial += 1
        let uploadId = "u\(serial).\(tag)"
        put(HostWire.encode(.blobPutBegin(uploadId: uploadId, name: name, mime: mime, size: data.count, sha256: HostWire.sha256(data))))
        var index = 0
        var offset = 0
        while offset < data.count {
            let piece = data[offset..<min(offset + LinkUploads.chunkMax, data.count)]
            put(HostWire.encode(.blobPutChunk(uploadId: uploadId, index: index, data: piece.base64EncodedString())))
            index += 1
            offset += piece.count
        }
        put(HostWire.encode(.blobPutEnd(uploadId: uploadId)))
        let result = await withCheckedContinuation { uploadWaits["blob.put:" + uploadId] = $0 }
        guard result.ok, let blob = result.blobId else { return .failure(HostRefusal(result, alias: alias)) }
        return .success(blob)
    }

    /// 0.3.14 (D5): a file the box serves by `blob.get` (a draft's picture by its `draft:` ref),
    /// read whole a piece at a time (512 KB each); nil when it's refused, past `most`, or the
    /// link goes meanwhile.
    package func download(chatId: String, ref: String, most: Int) async -> Data? {
        var data = Data()
        var total: Int?
        while total.map({ data.count < $0 }) ?? true {
            guard ready, transport != nil else { return nil }
            serial += 1
            let id = "g\(serial).\(tag)"
            put(HostWire.encode(.blobGet(id: id, chatId: chatId, ref: ref, variant: .full, offset: data.count)))
            guard let piece = await withCheckedContinuation({ pieceWaits[id] = $0 }), piece.offset == data.count, piece.total <= most,
                let bytes = Data(base64Encoded: piece.data), !bytes.isEmpty || piece.total == data.count
            else { return nil }
            total = piece.total
            data.append(bytes)
            if bytes.isEmpty { break }
        }
        return data.count == total ? data : nil
    }

    /// A later result for a command already answered (`<id>:done`, a sign-in's end): at once when
    /// it came already, else when it comes.
    package func later(_ id: String) async -> LinkMessage.Result {
        if let result = early.removeValue(forKey: id) { return result }
        return await withCheckedContinuation { waiting[id] = $0 }
    }

    /// Adds a folder already on the box (a path typed on the Mac): the folder, or why not. A path
    /// starting with `~` takes the box's home, as its windows show it.
    package func addFolder(_ typed: String) async -> Result<BoxFolder, HostRefusal> {
        let path = absolute(typed.trimmingCharacters(in: .whitespacesAndNewlines))
        let (result, raw) = await commandRaw { HostWire.addFolder(id: $0, path: path) }
        guard result.ok, let list = HostWire.folders(raw) else {
            return .failure(HostRefusal(message: result.code == .goneFolder ? "Not found on \(NodeNames.name(alias))" : result.message ?? "\(NodeNames.name(alias)) refused it"))
        }
        folders = list
        saveSoon()
        let wanted = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let folder = list.first(where: { $0.path == wanted }) ?? list.last else { return .failure(HostRefusal(message: "Not found on \(NodeNames.name(alias))")) }
        return .success(folder)
    }

    /// Tells the box a folder's trust (`folder.trust`): sent once the link is up; a box from before
    /// trust doesn't know the command, and keeps launching as it did.
    package func setFolderTrust(_ path: String, trusted: Bool) async {
        _ = await command { HostWire.folderTrust(id: $0, path: path, trusted: trusted) }
    }

    /// `~/x` as the box's absolute path, from a folder whose window shows it under `~`; `path`
    /// as it was when none does.
    package func absolute(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        for folder in folders {
            guard let window = windows.first(where: { $0.id == folder.windowId }), window.path.hasPrefix("~"),
                folder.path.hasSuffix(String(window.path.dropFirst()))
            else { continue }
            let home = String(folder.path.dropLast(window.path.count - 1))
            return home + path.dropFirst()
        }
        return path
    }

    /// The folders the box serves: asked again while linked, else as last known.
    package func listFolders() async -> [BoxFolder] {
        guard ready, transport != nil else { return folders }
        serial += 1
        let id = "f\(serial)"
        put(HostWire.foldersList(id: id))
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            self?.answerFolders(id, nil)
        }
        let listed = await withCheckedContinuation { folderAsks[id] = $0 }
        timeout.cancel()
        return listed
    }

    /// A folder's closed chats on the box, newest closed first, to reopen; from 1.9 also the past
    /// sessions its CLIs keep for the folder, and with `archived` the archived ones only. Empty
    /// while it can't be reached. (Its first page: 50, which a History popup shows.)
    package func closedChats(windowId: String, archived: Bool = false) async -> [HistorySession] {
        guard ready, transport != nil else { return [] }
        serial += 1
        let id = "h\(serial).\(tag)"
        put(HostWire.encode(.historyList(id: id, windowId: windowId, query: nil, archived: archived, offset: 0)))
        let timeout = Task { [weak self] in
            // Codex lists its sessions through its app-server on the box: a moment longer.
            try? await Task.sleep(for: .seconds(20))
            self?.historyAsks.removeValue(forKey: id)?.resume(returning: [])
        }
        let listed = await withCheckedContinuation { historyAsks[id] = $0 }
        timeout.cancel()
        return listed
    }

    /// The box marks where a follow's catch-up ends (`ChatEvents.live`): the chat takes it as history.
    package var marksLive: Bool { caps.contains("live") }

    /// The box keeps a folder's history itself (1.9): opened, renamed and archived from here.
    package var keepsHistory: Bool { caps.contains("history") }

    /// `history.open`, `history.rename` or `history.archive` on the box: the result, or why not.
    package func history(_ kind: ControlKind, _ args: ControlArgs) async -> Result<LinkMessage.Result, HostRefusal> {
        let result = await command { HostWire.command(id: $0, .control(kind, args)) }
        return result.ok ? .success(result) : .failure(HostRefusal(result, alias: alias))
    }

    /// A closed chat back among the box's chats: its id, or why not.
    package func reopen(_ chatId: String) async -> Result<String, HostRefusal> {
        let result = await command { HostWire.command(id: $0, .control(.tabReopen, ControlArgs(sourceId: chatId))) }
        guard result.ok, let id = result.chatId else { return .failure(HostRefusal(result, alias: alias)) }
        return .success(id)
    }

    private func answerFolders(_ id: String, _ list: [BoxFolder]?) {
        guard let ask = folderAsks.removeValue(forKey: id) else { return }
        if let list {
            folders = list
            saveSoon()
        }
        ask.resume(returning: list ?? folders)
    }

    // MARK: The link

    /// `quietly`: a parked link's own try (`parkedRetry`), with no event behind it: the card keeps
    /// "Can't reach" through it (it said "Reconnecting" for each, every 2 min, once).
    private func dial(quietly: Bool = false) {
        guard users > 0, transport == nil, !forgotten else { return }
        redial = nil
        parked = false
        waitsForNeed = false
        if isPaused(alias) { return refuse(.paused) }
        if phase != .offline { phase = .connecting }
        let useNet = !skipNet
        skipNet = false
        // Every known node at once only for a dial of the restart's.
        everyNode = useNet && everyNodeNext
        everyNodeNext = false
        let transport: any HostTransport
        if useNet, let net = activeRouter?.transport(for: self) {
            transport = net
            route = .net
            netDialFrom = nodeOnlines
        } else if makeTransport == nil, NodeDirectory.isNodeKey(alias), NodeDirectory.shared.sshAlias(forKey: alias) == nil {
            // A box claimed over the tailnet (New box…) has no SSH route: never `ssh <its id>`.
            // The link waits for the tailnet (a peer coming online, a wake, a network change).
            transport = ClosedTransport("no SSH route: \(name) is reached over KoreNet only")
            route = .ssh(alias: sshAlias, grant: grant)
        } else {
            transport = sshRouter?.sshTransport(for: self) ?? makeTransport?() ?? SSHTransport(alias: alias, grant: grant, command: command)
            route = .ssh(alias: sshAlias, grant: grant)
        }
        if !ready, phase != .online, !quietly {
            let word = route == .net ? "net" : "ssh"
            if trying != route { trying = route }
            if tried.last != word, !tried.contains(word) { tried.append(word) }
            if gaveUp { gaveUp = false }
        }
        dials += 1
        transportDial = dials
        self.transport = transport
        lane = LinkZipLane(bytes: linkBytes)
        ready = false
        do {
            try transport.start()
        } catch {
            self.transport = nil
            dropped("couldn't start: \(error.localizedDescription)")
            return
        }
        pump = Task { [weak self] in
            for await event in transport.events {
                guard let self else { return }
                if self.transport === transport {
                    switch event {
                    case .frame(let data): self.take(data)
                    case .closed(let reason): self.dropped(reason)
                    }
                } else if let retiring = self.retiring, retiring.transport === transport {
                    // The link a move left (`swap`): only what it owes.
                    self.retiringTook(event, retiring)
                } else {
                    return
                }
            }
        }
        let limit = handshakeLimit
        let sleep = sleep
        pinger = Task { [weak self] in
            await sleep(limit)
            guard let self, !Task.isCancelled, self.transport === transport, !self.ready else { return }
            self.drop("no answer")
        }
    }

    /// Closes the transport; its end comes back as `dropped`.
    private func drop(_ reason: String) {
        transport?.close()
        if transport != nil { dropped(reason) }
    }

    private func stop() {
        redial?.cancel()
        redial = nil
        paceAgain?.cancel()
        paceAgain = nil
        waitsForNeed = false
        clearNetHold()
        restartWaits = []
        netDead = false
        endSideLinks()
        let transport = transport
        if ready {
            // What waits to be deflated goes first, then the last word, before the close.
            lane.flush()
            transport?.send(HostWire.bye())
        }
        if linkUp != nil { endLink("stopped") }
        teardown()
        transport?.close()
        phase = .idle
        // Whatever waits gets its answer: nothing will carry it now.
        for (id, _) in outbox { finish(id, ok: false, message: "\(NodeNames.name(alias)) closed") }
        outbox = []
        for id in Array(waiting.keys) { finish(id, ok: false, message: "\(NodeNames.name(alias)) closed") }
        endUploads("\(NodeNames.name(alias)) closed")
    }

    private func endUploads(_ why: String) {
        for (id, wait) in uploadWaits { wait.resume(returning: LinkMessage.Result(id: id, ok: false, code: .unknown, message: why)) }
        uploadWaits = [:]
        for wait in pieceWaits.values { wait.resume(returning: nil) }
        pieceWaits = [:]
    }

    private func teardown() {
        // SSH to the box no longer follows this link's node.
        if route == .net { SSHTailnetRoute.linked(sshAlias, node: nil) }
        pump?.cancel()
        pinger?.cancel()
        probing?.cancel()
        watchdog?.cancel()
        looker?.cancel()
        looker = nil
        pump = nil
        pinger = nil
        probing = nil
        watchdog = nil
        transport = nil
        route = nil
        for (_, wait) in usageWaits { wait.resume(returning: nil) }
        usageWaits = [:]
        for (_, wait) in netSwitchWaits { wait.resume(returning: nil) }
        netSwitchWaits = [:]
        for (_, rekey) in rekeyWaits { rekey.wait.resume(returning: nil) }
        rekeyWaits = [:]
        for (_, wait) in jobWaits { wait.resume(returning: nil) }
        jobWaits = [:]
        let was = ready
        ready = false
        if was { for follower in liveFollowers { follower.linked(false) } }
        for id in Array(folderAsks.keys) { answerFolders(id, nil) }
        for (_, ask) in historyAsks { ask.resume(returning: []) }
        historyAsks = [:]
    }

    /// The link's one line as it ends (before `teardown` forgets its route).
    private func endLink(_ reason: String?) {
        HostLog.linkEnded(alias, id: linkId, route: route, up: linkUp, reason: reason)
        (linkId, linkUp) = (nil, nil)
    }

    private func dropped(_ reason: String?) {
        guard transport != nil || pump != nil else { return }
        // A link that was up and dropped (not a move this Mac made): flaky for a while (`LinkPace`).
        if ready, !switching { droppedAt = now() }
        paceSaid = nil
        // The box forgot this Mac (removed it, or set up again): this Mac's proof over SSH is
        // turned away with `bye unknown`. Not a blip to back off from forever: it isn't enrolled
        // there now, the row says "hasn't allowed this Mac", and its upgrade runs again (G31).
        let forgot: Bool
        if reason == "bye unknown", case .ssh? = route, let router = sshRouter { forgot = router.forgotten(self) } else { forgot = false }
        // Over KoreNet to a box with no SSH: no way round it from here (the row says what to run there).
        let oldKey = reason == "bye unknown" && route == .net ? sshRouter?.oldKeyOnNet(self) : nil
        if reason == "bye unknown", route == .net, oldKey == nil, !refusedOnNet {
            refusedOnNet = true
            HostLog.note(alias, "korenet", "refused this Mac's key · staying on SSH to re-key")
        }
        // KoreNet that never came up: SSH at once (`NetPaths`: tailnet, then SSH). A switch of
        // route, or a stale route's `replaced`, dials again at once too. A tailnet dial this Mac
        // ended itself (a relink, a switch) didn't fail: it isn't held off.
        // A tailnet link that went quiet (a probe unanswered) failed as a dial would: SSH now,
        // KoreNet held off. A dial of a box's restart isn't a failure while its waits last.
        let quietNet = netDead && route == .net
        netDead = false
        // Another node of the box is up (it moved there): that one, with the rest, before SSH.
        let moved = quietNet && activeRouter?.otherNodeOnline(self) == true
        let dead = quietNet && !moved
        let restarting = route == .net && !restartWaits.isEmpty && !ready
        // A node of the box came online while this KoreNet dial (to another) was failing: no
        // failure, KoreNet again now.
        let nodeCame = route == .net && !ready && nodeOnlines > netDialFrom && takeQuickDial()
        if nodeCame { HostLog.note(alias, "korenet", "a node came online meanwhile · dialling KoreNet again") }
        let netFailed = route == .net && (!ready || dead) && !redialNow && !switching && !restarting && !nodeCame
        let now = redialNow || netFailed || switching || moved || nodeCame
        if moved { everyNodeNext = true }
        let quiet = switching
        redialNow = false
        switching = false
        if netFailed { skipNet = true }
        // Longer for each KoreNet failure since it last stayed up: 30, 30, 60, 120, 240 s.
        if netFailed, netFailures >= 1 || dead { holdNet(netFailures) }
        if netFailed { netFailures += 1 }
        // A KoreNet link dialled beside this one, and one a move left, go with it.
        endSideLinks()
        endLink(reason)
        teardown()
        // Sent, never answered: the box may or may not have it. A forwarded call goes again (the box
        // runs it once); anything else says so.
        for id in inFlight.sorted() {
            if let data = resend[id] { outbox.append((id, data)) } else { finish(id, ok: false, message: lostLine) }
        }
        inFlight = []
        endUploads("Lost \(NodeNames.name(alias))")
        // A sign-in's end won't come over a link that's gone.
        for id in waiting.keys where id.hasSuffix(HostWire.doneSuffix) { finish(id, ok: false, message: lostLine) }
        if case .refused = phase { return }
        if let oldKey {
            phase = .refused(.oldKey(oldKey))
            lastReason = reason
            HostLog.note(alias, "refused", oldKey)
            for watcher in Array(linkWatchers.values) { watcher(false) }
            return
        }
        if forgot {
            phase = .refused(.auth)
            lastReason = reason
            HostLog.note(alias, "refused", Refused.auth.line(alias))
            for watcher in Array(linkWatchers.values) { watcher(false) }
            return
        }
        if quiet {
            phase = .connecting
        } else {
            if phase == .online || lastHeard == nil { lastHeard = heardAt ?? lastHeard }
            phase = .offline
            lastReason = reason
            for watcher in Array(linkWatchers.values) { watcher(false) }
        }
        if !quiet, !restarting, restartWaits.isEmpty { failedDials += 1 }
        guard users > 0 else { return }
        // Held by keepers only (no window, no need): an immediate step of a dial under way still
        // goes (KoreNet to SSH, a route switch); no timer dials it again for nobody.
        if !wanted, !now || failedDials >= Self.giveUpDials { return waitForNeed() }
        // A box restarting while on KoreNet: every node it's known on, at 0, 1, 2 and 5 s after.
        if !restartWaits.isEmpty, !skipNet {
            let wait = restartWaits.removeFirst()
            if wait == .zero {
                everyNodeNext = true
                return dial()
            }
            let sleep = sleep
            redial = Task { [weak self] in
                await sleep(wait)
                guard !Task.isCancelled, let self else { return }
                self.everyNodeNext = true
                self.dial()
            }
            return
        }
        if now, failedDials < Self.giveUpDials { return dial() }
        // Just after a network change (Wi-Fi back, its tailnet node still coming up): tried every
        // few seconds for about a minute, never parked meanwhile.
        // The box just came online: its short tries first, within the quick dials' cap.
        if let wait = onlineTries.first, takeQuickDial() {
            onlineTries.removeFirst()
            let sleep = sleep
            redial = Task { [weak self] in
                await sleep(wait)
                guard !Task.isCancelled else { return }
                self?.dial()
            }
            return
        }
        if quickTries > 0, takeQuickDial() {
            quickTries -= 1
            let wait = min(backoff[min(attempts, backoff.count - 1)], Self.quickWait)
            attempts += 1
            let sleep = sleep
            redial = Task { [weak self] in
                await sleep(wait)
                guard !Task.isCancelled else { return }
                self?.dial()
            }
            return
        }
        // Tried at the longest wait a few times: a wake, a network change or the box coming online
        // on the tailnet (`probe`, `peerOnline`) dials it again at once; with none, one dial every
        // `parkedRetry` while something holds the link.
        if attempts >= backoff.count - 1 + Self.triesAtLongest || failedDials >= Self.giveUpDials {
            parked = true
            failedDials = 0
            if trying != nil { trying = nil }
            if !gaveUp { gaveUp = true }
            HostLog.note(alias, "waiting", "for a wake, a network change or the box online · tried again in \(parkedRetry.components.seconds) s")
            let (sleep, wait) = (sleep, parkedRetry)
            redial = Task { [weak self] in
                await sleep(wait)
                guard !Task.isCancelled else { return }
                self?.dial(quietly: true)
            }
            return
        }
        let wait = backoff[min(attempts, backoff.count - 1)]
        attempts += 1
        let sleep = sleep
        redial = Task { [weak self] in
            await sleep(wait)
            guard !Task.isCancelled else { return }
            self?.dial()
        }
    }

    private func take(_ frame: Data) {
        // 0.3.14: a deflated frame read as it was sent (`LinkZip`); one past the limit or broken ends the link.
        guard let data = try? LinkZip.unpack(frame, max: LinkFrame.outboundMax) else { return drop("a frame Kore couldn't read") }
        linkBytes.received(data, wire: frame.count)
        heard = true
        heardAt = Date()
        heardCount += 1
        // Any word from the box answers a probe.
        if let probing {
            probing.cancel()
            self.probing = nil
        }
        let inbound: HostInbound
        do {
            inbound = try HostWire.decode(data)
        } catch {
            talked += 1
            HostLog.note(alias, "unreadable frame", nil)
            return
        }
        if case .folders(let id, _) = inbound, id == probeAsked {
            if let at = probeSentAt { tookRoundTrip(now() - at) }
            probeSentAt = nil
        } else {
            talked += 1
        }
        switch inbound {
        case .events(let events):
            followers[events.chatId]?.follower?.streamed(events)
        case .box(let type, let data):
            if let key = BoxStreams.key(type, data) { boxReaders[key]?(data) }
        case .folders(let id, let list):
            // `folders.list`'s own answer; any other result with folders (`folder.add`) is a result.
            if folderAsks[id] != nil {
                answerFolders(id, list)
            } else if let message = try? LinkMessage.decode(data) {
                handle(message, raw: data)
            }
        case .link(let message):
            handle(message, raw: data)
        }
    }

    /// 0.3.13: the "/" lists a new link starts with, said in its hello: those the chats here
    /// name (the rest are let go first, so a box never names one this side dropped mid-link).
    func listsForHello() -> [String] {
        let named = Set(chats.values.compactMap(\.commandsHash))
        commandLists = commandLists.filter { named.contains($0.key) }
        return commandLists.keys.sorted()
    }

    /// A meta with its "/" list: the one it brought (kept by its hash), or the one kept here under
    /// the hash it names.
    private func resolved(_ meta: ChatMeta) -> ChatMeta {
        guard let hash = meta.commandsHash else { return meta }
        var meta = meta
        if let commands = meta.commands {
            commandLists[hash] = commands
        } else if let kept = commandLists[hash] {
            meta.commands = kept
        } else {
            HostLog.note(alias, "link", "a chat's / list isn't here (\(hash))")
        }
        return meta
    }

    private func handle(_ message: LinkMessage, raw: Data) {
        switch message {
        case .challenge:
            put(HostWire.hello(build: HostLog.build, clisHash: clisHash, commandLists: listsForHello(), deflate: takesDeflate, at: boxAt))
        case .welcome(let welcome):
            boxEpoch = welcome.epoch
            hostOlder = HostWire.older(welcome)
            hostVersion = welcome.host.koreVersion
            hostUnsigned = welcome.host.unsignedBy
            boxMinor = welcome.proto.major == LinkProto.major ? welcome.proto.minor : 0
            providers = welcome.providers
            caps = welcome.caps
            control = welcome.policy.control
            // 0.3.14: a box that reads deflated frames is told this Mac does too (over KoreNet there
            // was no hello to say it in, and its next link starts deflated); from here this Mac's
            // large frames go deflated (`LinkZip`).
            if takesDeflate, welcome.caps.contains(LinkZip.cap), !lane.on {
                put(LinkZip.capsMessage)
                lane.on = true
            }
        case .bye(let reason):
            switch reason {
            case .auth: refuse(.auth)
            case .version: refuse(.version)
            // Replaced by this Mac's own newer session (the KoreNet upgrade's): not another
            // Kore, so it dials again at once.
            case .replaced where transportDial < ownUp:
                redialNow = true
                drop("\(NodeNames.name(alias)) took this Mac's newer link")
            case .replaced: refuse(.replaced)
            // It took this Mac's new key (`device.rekey`): straight back, proving that one.
            case .rekeyed:
                redialNow = true
                drop("\(NodeNames.name(alias)) took this Mac's new key")
            // The box's own wait for this Mac's hello ran out (a Mac that slept mid-handshake): it
            // dials again.
            case .slow:
                lateHello = true
                drop("\(NodeNames.name(alias)) waited too long for this Mac")
            // kore-host restarting (an update, a service restart): back within seconds, so the
            // backoff starts again from its shortest wait.
            case .restart:
                attempts = 0
                // On the tailnet: every node it's known on, at once and again shortly (it may be
                // moving between them), before SSH.
                if route == .net {
                    var at = Duration.zero
                    restartWaits = Self.restartDials.map { mark in
                        defer { at = mark }
                        return mark - at
                    }
                }
                // Moving tailnets too: its first dials can land before it listens again, and
                // aren't failures to hold KoreNet off for.
                netFailures = 0
                drop("\(NodeNames.name(alias)) is restarting")
            // The box couldn't read its device list (LS3-6): it lets nothing through until it can.
            case .unreadable: drop("\(NodeNames.name(alias)) can't read its device list")
            default: drop("\(NodeNames.name(alias)) said \(reason.rawValue)")
            }
        case .snapshot(let rev, let windows, let chats, let extras):
            applied(rev)
            self.windows = windows
            let old = self.chats
            self.chats = Dictionary(chats.map { ($0.id, resolved($0)) }, uniquingKeysWith: { _, b in b })
            // CLIs left out with the hash this side holds are the ones it has (`clisHash`).
            if let clis = extras?.clis {
                self.clis = clis
                clisHash = extras?.clisHash
            }
            arsenalOff = extras?.arsenalOff == true
            arsenalSwitchRev = extras?.arsenalSwitchRev
            stateNote = extras?.stateNote
            layout = extras?.layout
            linkedUp(changed: Set(self.chats.keys).union(old.keys))
            onLayout?()
        case .delta(let rev, let windows, let chats, let removed, let extras, let since):
            // A catch-up for a cursor this side didn't name (a box's mistake, or one from before
            // a restart here): what it holds can't be trusted, so it dials again for a snapshot.
            if let since, since != (catchingUpFrom ?? boxAt)?.rev {
                boxAt = nil
                return drop("\(NodeNames.name(alias)) caught up from a revision this Mac doesn't hold")
            }
            applied(rev)
            if let windows { self.windows = windows }
            if let state = extras?.layout, state != layout { layout = state }
            if extras?.clis != nil { clisHash = extras?.clisHash }
            if let rev = extras?.arsenalSwitchRev {
                arsenalSwitchRev = rev
                arsenalOff = extras?.arsenalOff == true
                stateNote = extras?.stateNote
            }
            if let clis = extras?.clis, clis != self.clis {
                self.clis = clis
                // The box's model lists changed: open chats' pickers take them.
                for (id, entry) in followers where chats?.contains(where: { $0.id == id }) != true {
                    entry.follower?.meta(self.chats[id])
                }
            }
            for chat in chats ?? [] {
                let chat = resolved(chat)
                self.chats[chat.id] = chat
                followers[chat.id]?.follower?.meta(chat)
            }
            for id in removed ?? [] {
                self.chats[id] = nil
                followers[id]?.follower?.meta(nil)
                attention.gone(id)
            }
            if let chats, !chats.isEmpty { for watcher in metaWatchers.values { watcher(chats.map(\.id)) } }
            if chats?.isEmpty == false, BoxUpdates.shared.latest != nil, let box = BoxUpdates.Box(self), !box.working {
                BoxUpdates.shared.consider(box)
            }
            if windows != nil || chats?.isEmpty == false { for watcher in tabWatchers.values { watcher() } }
            if windows != nil || extras?.layout != nil { onLayout?() }
            // A reconnect's catch-up stands in for the snapshot: the link is up from here.
            if since != nil { return linkedUp(changed: []) }
            saveSoon()
        case .attnState(let aid, let open, let recent):
            for turn in recent { unacked[turn.chatId] = aid }
            let before = Set(attention.openChats)
            let news = attention.state(open: open, recent: recent, followed: isFollowed)
            let ended = Dictionary(news.map { ($0.chatId, $0) }, uniquingKeysWith: { _, b in b })
            for id in before.union(attention.openChats).union(ended.keys).sorted() { attentionChanged(id, ended[id]) }
            saveSoon()
        case .attnEvent(let aid, let op, let item, let key, let turn):
            if op == .turn, let turn { unacked[turn.chatId] = aid }
            let chatId = item?.chatId ?? turn?.chatId ?? key.map { key in String(key.prefix { $0 != "/" }) }
            let news = attention.event(op, item: item, key: key, turn: turn, followed: isFollowed)
            if let chatId { attentionChanged(chatId, news) }
            if turn != nil { saveSoon() }
        case .historyPage(let id, _, let sessions, _):
            historyAsks.removeValue(forKey: id)?.resume(returning: sessions)
        case .result(let result):
            if result.id.hasPrefix("chat.follow:") {
                followers[String(result.id.dropFirst("chat.follow:".count))]?.follower?.refused(result.message ?? "This chat isn't on \(NodeNames.name(alias)) any more")
            } else if let wait = uploadWaits.removeValue(forKey: result.id) {
                wait.resume(returning: result)
            } else if let wait = pieceWaits.removeValue(forKey: result.id) {
                wait.resume(returning: nil)
            } else if result.code == .unknownRef, waiting[result.id] != nil, sentNow[result.id] != nil, askedAgain.insert(result.id).inserted {
                inFlight.remove(result.id)
                askAgain.append(result.id)
            } else if resend[result.id] != nil, waiting[result.id] == nil {
                // A send kept from before a quit, answered now: done with.
                inFlight.remove(result.id)
                answered(result.id)
            } else if inFlight.remove(result.id) != nil || waiting[result.id] != nil {
                if wantRaw.remove(result.id) != nil { raws[result.id] = raw }
                if calls.contains(result.id) { answers[result.id] = try? JSONDecoder().decode(ChatCallResult.self, from: raw) }
                waiting.removeValue(forKey: result.id)?.resume(returning: result)
                if wantsNet { preferNet() }
            } else if result.id.hasSuffix(HostWire.doneSuffix) {
                // A sign-in's end, before anyone waits on it.
                early[result.id] = result
            }
        case .unknown(let type) where type == HostWire.syncChanged:
            if let folder = HostWire.syncFolder(raw) { syncReaders[folder]?(raw) }
        case .unknown(let type) where type == BoxToolCall.type:
            toolCall(raw)
        case .unknown(let type) where type == FilesChanged.type:
            filesChanged(raw)
        case .unknown(let type) where type == FilesHits.type:
            filesHits(raw)
        case .unknown(let type) where type == FilesProgress.type:
            filesProgress(raw)
        case .unknown(let type) where type == FilesUsage.type:
            filesUsage(raw)
        case .unknown(let type) where type == UpdateWire.result:
            if let result = try? JSONDecoder().decode(UpdateWire.Result.self, from: raw) { BoxUpdates.shared.answered(alias, result) }
        case .unknown(let type) where type == UpdateWire.get:
            // The box pulls the release this Mac holds for it, a piece at a time.
            // Or this Mac's own build it pushes, got once (it may be built first).
            if let get = try? JSONDecoder().decode(UpdateWire.Get.self, from: raw) {
                if BoxUpdates.shared.isPush(get.id) {
                    Task { [weak self] in
                        let piece = await BoxUpdates.shared.pushPiece(get)
                        self?.post(StreamWire.encode(piece))
                    }
                } else {
                    post(StreamWire.encode(BoxUpdates.shared.piece(get)))
                }
            }
        case .unknown(let type) where type == JobWire.result:
            if let result = try? JSONDecoder().decode(JobWire.Result.self, from: raw) { jobWaits.removeValue(forKey: result.id)?.resume(returning: result) }
        case .unknown(let type) where type == UsageWire.page:
            if let page = try? JSONDecoder().decode(UsageWire.Page.self, from: raw) { usageWaits.removeValue(forKey: page.id)?.resume(returning: page) }
        case .unknown(let type) where type == NetNodeWire.type:
            if let node = NetNodeWire.decode(raw) {
                nodeDial = transportDial
                activeRouter?.said(node, on: self)
            }
        case .unknown(let type) where type == NetSwitchWire.result:
            if let result = DevicesWire.decode(NetSwitchWire.Result.self, raw) {
                netSwitchWaits.removeValue(forKey: result.id)?.resume(returning: result)
                if wantsNet { preferNet() }
            }
        // A Mac's key changed at the box (a handover, its console): every owner device says so.
        case .unknown(let type) where type == RekeyWire.changed:
            if let change = DevicesWire.decode(RekeyWire.Changed.self, raw) { KeyChanges.shared.heard(change) }
        case .unknown(let type) where type == RekeyWire.result:
            // Taken: kept at once, before the box's `bye rekeyed` dials again with the new key.
            if let result = DevicesWire.decode(RekeyWire.Result.self, raw), let rekey = rekeyWaits.removeValue(forKey: result.id) {
                if result.ok { rekey.taken() }
                rekey.wait.resume(returning: result)
            }
        case .unknown(let type) where type == DevicesWire.pending:
            if let list = DevicesWire.decode(DevicesWire.Pending.self, raw) {
                if list.pending != pendingDevices { pendingDevices = list.pending }
                // Kept per box, so the Waiting list shows with no window open.
                NodeDirectory.shared.keepPending(list.pending, forKey: alias)
            }
        case .unknown(let type) where type == DevicesWire.result:
            if let result = DevicesWire.decode(DevicesWire.Result.self, raw) { Self.devicesResult?(self, result) }
        // A service on the box waits for the owner's Allow (`kore-host allow --service`); its
        // answer from elsewhere, or its end, takes the card away.
        case .unknown(let type) where type == ServiceWire.ask:
            if let ask = DevicesWire.decode(ServiceWire.Ask.self, raw) { Self.serviceAsked?(self, ask) }
        case .blobChunk(let id, _, let offset, let total, let data):
            pieceWaits.removeValue(forKey: id)?.resume(returning: (offset, total, data))
        case .unknown(let type) where type == ServiceWire.answer:
            if let over = DevicesWire.decode(ServiceWire.Answer.self, raw) { Self.serviceAskOver?(self, over.id) }
        default:
            break
        }
        if let gh = HostWire.ghSignedIn(message, raw: raw), gh != ghSignedIn { ghSignedIn = gh }
    }

    /// The box's state is in: followed chats catch up, waiting commands go. Liveness is SSH's own
    /// (`ServerAliveInterval`), so nothing wakes the box to ask.
    /// A snapshot or delta of revision `rev` applied: what this side holds of the box run. A
    /// command the box didn't know the reference of goes again now (once).
    private func applied(_ rev: Int) {
        boxAt = boxEpoch.map { LinkMessage.Cursor(epoch: $0, rev: rev) }
        let again = askAgain
        askAgain = []
        for id in again where waiting[id] != nil {
            guard let data = sentNow[id] else { continue }
            inFlight.insert(id)
            put(data, urgent: urgentIds.contains(id))
        }
    }

    /// The box's state is here (a snapshot, or a reconnect's catch-up): ready, and every watcher
    /// told; `changed`, the chats whose meta came or went.
    private func linkedUp(changed: Set<String>) {
        becameReady()
        sayPace()
        // Keep boxes updated: the box hears the setting, and is asked when it's behind and idle.
        if let box = BoxUpdates.Box(self) { BoxUpdates.shared.linkedUp(box) }
        // A Stop all made while it was away reaches it now.
        BoxStops.shared.linkedUp(alias, self)
        for (id, entry) in followers where changed.contains(id) {
            entry.follower?.meta(self.chats[id])
        }
        for watcher in snapshotWatchers.values { watcher() }
        for watcher in metaWatchers.values { watcher(Array(self.chats.keys)) }
        for watcher in tabWatchers.values { watcher() }
        saveSoon()
    }

    private func becameReady() {
        guard !ready else { return }
        ready = true
        failedDials = 0
        quickTries = 0
        onlineTries = []
        restartWaits = []
        everyNode = false
        if trying != nil { trying = nil }
        if !tried.isEmpty { tried = [] }
        if gaveUp { gaveUp = false }
        (linkId, linkUp) = (LogTurns.make(), Date())
        activeRouter?.ready(self)
        if route == .net {
            // The hold goes; its count stays until the link has stayed up (`stableAfter`): a
            // KoreNet link that goes quiet at once holds SSH longer each time, not 30 s on repeat
            // (2026-12-08: SSH → KoreNet → no answer → SSH, 3–4 times after each network change).
            let failures = netFailures
            clearNetHold()
            netFailures = failures
            Self.netUps += 1
            netUpAt = Self.netUps
        }
        // Over SSH with this Mac's identity proof (the box took its key, or re-keyed it): KoreNet
        // may be tried again.
        if refusedOnNet, case .ssh? = route, transport is NetTransport {
            refusedOnNet = false
            HostLog.note(alias, "korenet", "re-keyed over SSH")
            Task { @MainActor [weak self] in self?.preferNet() }
        }
        phase = .online
        lastHeard = nil
        lateHello = false
        for (windowId, chatId) in shownTabs.sorted(by: { $0.key < $1.key }) { sendShown(windowId, chatId.isEmpty ? nil : chatId) }
        for watcher in Array(linkWatchers.values) { watcher(true) }
        for follower in liveFollowers {
            askEvents(follower)
            follower.linked(true)
        }
        // A new link watches nothing yet: the windows' open folders again, and they list them
        // again (what changed meanwhile).
        if !fileWatchers.isEmpty {
            Task { [weak self] in
                await self?.sendWatches()
                for watcher in self?.fileWatchers.values.map({ $0 }) ?? [] { watcher.changed?(BoxChange(folders: watcher.folders)) }
            }
        }
        // Stops and lowers first (INV-16), then the rest in order.
        let queued = outbox.filter { urgentIds.contains($0.0) } + outbox.filter { !urgentIds.contains($0.0) }
        outbox = []
        for (id, payload) in queued {
            inFlight.insert(id)
            put(payload, urgent: urgentIds.contains(id))
        }
        armWatchdog()
        look()
        // Waits reset only once the link has stayed up a while: one that drops at once backs off.
        pinger?.cancel()
        let stable = stableAfter
        let sleep = sleep
        pinger = Task { [weak self] in
            await sleep(stable)
            guard let self, !Task.isCancelled, self.ready else { return }
            self.attempts = 0
            self.quickTries = 0
            // Up on KoreNet a while: the route works, its failures before count for nothing.
            if self.route == .net { self.netFailures = 0 }
        }
        if boxMinor >= 12, control == .full { pullUsage() }
        if caps.contains(DevicesWire.mergeCap) { Self.devicesCatchUp?(self) }
        if caps.contains(LinkLogins.cap) { Self.loginsReady?(self) }
    }

    /// A box that takes logins is linked (1.14): what it's owed goes, and its logins are compared
    /// with this Mac's (one sign-in held on both).
    package static var loginsReady: (@MainActor (HostConnection) -> Void)?

    /// Calls that go again after a drop are kept on disk, so a quit Kore sends them when it's back
    /// (the box runs each id once).
    /// A forwarded call is done with (answered here, or by the box's answer cache): it isn't sent
    /// again, now or after a quit.
    private func answered(_ id: String) {
        guard resend.removeValue(forKey: id) != nil else { return }
        let wasKept = kept.removeValue(forKey: id) != nil
        if wasKept { keepOutbox() }
    }

    /// Only a message is kept across a quit.
    private static func keeps(_ command: ChatCommand) -> Bool {
        if case .send = command { return true }
        return false
    }

    private func keepOutbox() {
        guard !cacheHeld else { return heldWrites = true }
        let kept = self.kept.compactMap { id, entry in
            resend[id].map { HostCache.Pending(id: id, payload: $0, at: entry.at, chatId: entry.chatId) }
        }.sorted { $0.id < $1.id }
        cache.saveOutbox(kept)
    }

    private func refuse(_ reason: Refused) {
        phase = .refused(reason)
        restartWaits = []
        let why = reason.line(name)
        endSideLinks()
        let transport = transport
        if linkUp != nil { endLink("refused") }
        teardown()
        transport?.close()
        for (id, _) in outbox { finish(id, ok: false, message: why) }
        outbox = []
        for id in Array(waiting.keys) { finish(id, ok: false, message: why) }
        inFlight = []
        HostLog.note(alias, "refused", why)
    }

    private func finish(_ id: String, ok: Bool, message: String) {
        waiting.removeValue(forKey: id)?.resume(returning: LinkMessage.Result(id: id, ok: ok, code: .unknown, message: message))
    }

    private var liveFollowers: [any HostFollower] {
        followers = followers.filter { $0.value.follower != nil }
        return followers.values.compactMap(\.follower)
    }

    /// The box's state goes to disk once for a burst of changes.
    private func saveSoon() {
        guard !saveQueued else { return }
        saveQueued = true
        let sleep = sleep
        Task { [weak self] in
            await sleep(.seconds(1))
            guard let self else { return }
            self.saveQueued = false
            self.saveNow()
        }
    }

    /// The box's state to disk now (held while a rekey moves the folder).
    private func saveNow() {
        guard !forgotten else { return }
        guard !cacheHeld else { return heldWrites = true }
        do {
            var state = HostCache.State()
            state.windows = self.windows
            state.chats = self.chats.values.sorted { $0.id < $1.id }
            state.clis = self.clis
            state.providers = self.providers
            state.folders = self.folders
            state.updated = self.heardAt?.timeIntervalSince1970
            state.usageCursor = self.usageCursor
            state.attnAt = self.attention.heardAt
            self.cache.save(state)
        }
    }

    // MARK: KoreNet (phase 18 step 5a)

    /// Over SSH with KoreNet now possible (the upgrade came up, the box's peer came online): the
    /// link moves to KoreNet once nothing is in flight. A failed KoreNet dial falls back to SSH
    /// at once. False only when this Mac's tailnet can't dial the box now (it moves once it can).
    @discardableResult
    package func preferNet() -> Bool {
        guard users > 0, ready, case .ssh? = route, let router = activeRouter, !netHeldOff, !refusedOnNet else { return true }
        // This Mac's tailnet can't dial the box now (Kore's own waiting for its sign-in, the box
        // known on no node): a move would only come back over SSH, hear the box, and move again,
        // over and over. Its next status says when it can (`netDialable`).
        guard router.canDial(self) else {
            netWhenDialable = true
            return false
        }
        netWhenDialable = false
        // 0.3.14, make before break: a box that keeps a link standing by gets the KoreNet link
        // beside this one, and this one goes only once that one has answered (`standBy`). What's
        // in flight is answered on this one meanwhile, or after (`retire`); a `net.set` waits, its
        // answer may change the node to dial.
        if caps.contains(LinkStandby.cap) {
            guard netSwitchWaits.isEmpty else {
                wantsNet = true
                return true
            }
            wantsNet = false
            standBy(router)
            return true
        }
        // A `net.set` waiting on its answer counts as in flight: the box's node key can come just
        // ahead of it (Join), and dropping the link would lose the answer.
        guard inFlight.isEmpty, outbox.isEmpty, uploadWaits.isEmpty, pieceWaits.isEmpty, netSwitchWaits.isEmpty else {
            wantsNet = true
            return true
        }
        wantsNet = false
        switching = true
        HostLog.note(alias, "korenet", "moving the link to KoreNet")
        drop("moving to KoreNet")
        return true
    }

    /// This Mac's tailnet status changed: a link that wanted KoreNet while it couldn't dial moves now
    /// if it can.
    func netDialable() {
        guard netWhenDialable else { return }
        preferNet()
    }

    /// The box's peer came online on the tailnet (the IPN bus): a link waiting to dial again
    /// dials now, from the shortest wait; one up over SSH moves to KoreNet.
    /// `cameOnline`: the box's node went from offline to online (the bus says so). Only that is
    /// news the hold on KoreNet didn't have; a status read listing a node that's still there (dead
    /// or not) lifts nothing, so a link up over SSH tries KoreNet on the hold's steps, never on
    /// every read (Edge Cases 0.3.13c, c07).
    package func peerOnline(cameOnline: Bool = false) {
        guard users > 0 else { return }
        // A node come online is news to a KoreNet dial under way too (`nodeOnlines`).
        if cameOnline { nodeOnlines += 1 }
        // A node of the box come online: it's tried again now, not after `netRetryAfter`.
        if cameOnline, netHeldOff {
            netHeldOff = false
            netRetry?.cancel()
            netRetry = nil
            netFailures = 0
        }
        if transport == nil {
            // Held by keepers only, it waits for a window or a need, not the tailnet.
            guard wanted else { return }
            // Within the quick dials' cap: a node that keeps coming and going never dials it every
            // few seconds; past it, the backoff and parking go on.
            guard takeQuickDial() else { return }
            redial?.cancel()
            redial = nil
            if startAfresh() { attempts = 0 }
            failedDials = 0
            // Online, but its kore-host may not listen yet (a reboot, a node up before its
            // service): a few short tries whatever the 2-minute gate says, never parked on the
            // first refusal (Arsenal 0.3.13: refused, then 120 s on "Can't reach").
            onlineTries = Self.onlineWaits
            dial()
        } else if case .ssh? = route, ready, !netHeldOff, !refusedOnNet, takeQuickDial() {
            // Within the quick dials' cap: a tailnet that keeps listing the box never flips a
            // working SSH link back and forth for as long as it does.
            preferNet()
        }
    }

    /// A session of this Mac's own came up beside the link (the upgrade's `attach --proto 2`):
    /// a `replaced` on the link from before it is that, not another Kore.
    package func ownRouteCameUp() {
        dials += 1
        ownUp = dials
    }

    /// An on-demand check that the link still works (no periodic pings while no window shows the
    /// box): the app came to the front, the user acted, the Mac woke, a command went unanswered,
    /// a window showing the box (its beat, `onScreen`). Waiting to dial again, it
    /// dials now; up, it asks the box something small and drops the link when nothing at all
    /// comes back within `probeWait`.
    package func probe(_ why: String) { probe(why, wait: probeWait) }

    private func probe(_ why: String, wait: Duration, asked: Int = 0) {
        guard users > 0 else { return }
        guard let transport else {
            if redial != nil || parked {
                redial?.cancel()
                redial = nil
                if parked { attempts = 0 }
                dial()
            }
            return
        }
        guard ready, probing == nil else { return }
        serial += 1
        probes += 1
        let heard = heardCount
        probeAsked = "p\(serial)"
        probeSentAt = now()
        put(HostWire.foldersList(id: "p\(serial)"))
        let sleep = sleep
        let wait = max(wait, (roundTrip ?? .zero) * Self.roundTrips)
        probing = Task { [weak self] in
            await sleep(wait)
            guard let self, !Task.isCancelled, self.transport === transport else { return }
            self.probing = nil
            guard self.heardCount == heard else { return }
            // Bytes are moving with the box: it's alive, its answer queued behind them. Asked again,
            // with a longer wait.
            if let at = self.bulkAt, ContinuousClock.now - at < self.bulkAlive, self.bulkAsks < Self.bulkAsksMax {
                self.bulkAsks += 1
                HostLog.note(self.alias, "probe late", "bytes moving · asked again")
                return self.probe(why, wait: wait * 2)
            }
            // A network change: a Wi-Fi roam or a dip in bandwidth holds an
            // answer up for seconds while the session lives (2026-12-08: links dropped on
            // `reason=network` the box never cut). Asked again, each wait twice the last.
            if Self.patientProbes.contains(why), asked < (self.shownBy.isEmpty ? Self.patientAsksMax : Self.patientAsksShown) {
                HostLog.note(self.alias, "probe late", "\(why) · asked again")
                return self.probe(why, wait: wait * 2, asked: asked + 1)
            }
            HostLog.note(self.alias, "probe unanswered", why)
            // Quiet on the tailnet (cut, or the node it's on gone while its control server still
            // lists it): SSH next, not the same dead node again.
            if self.route == .net { self.netDead = true }
            self.drop("no answer to a check (\(why))")
        }
    }

    /// A check's answer took `sample`: the round trip, three parts the last and one this.
    private func tookRoundTrip(_ sample: Duration) {
        roundTrip = roundTrip.map { ($0 * 3 + sample) / 4 } ?? sample
        sayPace()
    }

    // MARK: Pace (0.3.14, §7b)

    /// When an up link last dropped: for `flakyFor` after, the link counts as flaky (`LinkPace`).
    @ObservationIgnored private var droppedAt: ContinuousClock.Instant?
    @ObservationIgnored package var flakyFor: Duration = .seconds(60)
    /// The pace this link's box was last told, by the round trip said with it (nil: none yet).
    @ObservationIgnored package private(set) var paceSaid: LinkPace?
    @ObservationIgnored private var paceAgain: Task<Void, Never>?

    /// The link dropped within `flakyFor`.
    package var flaky: Bool { droppedAt.map { now() - $0 < flakyFor } ?? false }

    /// Tells a box that takes it (`LinkPace.cap`) this link's round trip and whether it's flaky,
    /// when the pace they make changes: a chat it streams goes at full rate on a quick link, a few
    /// frames a second on a slow or flaky one. A flaky link is looked at again once it's been up
    /// `flakyFor`.
    private func sayPace() {
        guard ready, transport != nil, caps.contains(LinkPace.cap), let roundTrip else { return }
        let flaky = self.flaky
        let pace = LinkPace.of(roundTrip: roundTrip, flaky: flaky, backlog: 0)
        if flaky, paceAgain == nil, let droppedAt {
            let sleep = sleep, wait = droppedAt + flakyFor - now()
            paceAgain = Task { [weak self] in
                await sleep(max(wait, .zero))
                guard !Task.isCancelled, let self else { return }
                self.paceAgain = nil
                self.sayPace()
            }
        }
        guard pace != paceSaid else { return }
        paceSaid = pace
        put(LinkPace.message(roundTrip: roundTrip, flaky: flaky))
    }

    /// A window showing the box came on screen (true) or left it (hidden, minimised, covered, or
    /// closed): while any shows it, the link is checked every `onScreenCheck` while up, so a link
    /// that died quietly is noticed within that and a probe's wait, with no command needed.
    package func onScreen(_ key: String, _ shown: Bool) {
        let before = !shownBy.isEmpty
        if shown { shownBy.insert(key) } else { shownBy.remove(key) }
        guard before != !shownBy.isEmpty else { return }
        if shownBy.isEmpty {
            looker?.cancel()
            looker = nil
        } else {
            // Back on screen: looked at now, then on the beat.
            probe("on screen")
            look()
        }
    }

    /// Whether a window shows the box now.
    package var shown: Bool { !shownBy.isEmpty }

    /// The on-screen beat: one timer while the link is up and shown, none otherwise.
    private func look() {
        guard looker == nil, ready, !shownBy.isEmpty, let transport else { return }
        let (sleep, every) = (sleep, onScreenCheck)
        let start = talked
        looker = Task { [weak self] in
            var last = start
            while !Task.isCancelled {
                await sleep(every)
                guard !Task.isCancelled, let self, self.transport === transport, self.ready, !self.shownBy.isEmpty else { return }
                // The box said something since the last beat: alive, nothing to ask.
                if self.talked != last {
                    last = self.talked
                    continue
                }
                self.probe("on screen", wait: self.onScreenWait)
            }
        }
    }

    // MARK: Box windows shown here (D1)

    /// The tab this Mac shows in a box window now: a box chat's id, or none. Said to a box that
    /// takes it (`WindowShown.cap`); a box's window then lists it as its active tab, and a phone's
    /// "Show on the Mac" there comes back as `window.select` (`onSelect`).
    package func sayShown(_ windowId: String, chatId: String?) {
        guard shownTabs[windowId] != chatId ?? "" else { return }
        shownTabs[windowId] = chatId ?? ""
        sendShown(windowId, chatId)
    }

    /// The window closed here: the box hears it shows nothing of it.
    package func forgetShown(_ windowId: String) {
        guard let was = shownTabs.removeValue(forKey: windowId), !was.isEmpty else { return }
        sendShown(windowId, nil)
    }

    private func sendShown(_ windowId: String, _ chatId: String?) {
        guard ready, transport != nil, caps.contains(WindowShown.cap) else { return }
        serial += 1
        var fields: [String: Any] = ["windowId": windowId]
        if let chatId { fields["chatId"] = chatId }
        put(HostWire.command(id: "shown\(serial).\(tag)", type: ControlKind.windowShown.rawValue, fields))
    }

    /// A box window's `window.select` (D1): the chat whose tab comes forward.
    package func onSelect(_ windowId: String, _ read: (@MainActor (String) -> Void)?) {
        let key = BoxStreams.select(windowId)
        guard let read else {
            boxReaders[key] = nil
            return
        }
        boxReaders[key] = { data in
            if let select = try? JSONDecoder().decode(WindowShown.Select.self, from: data) { read(select.chatId) }
        }
    }

    /// Probes every held link (the Mac woke, the app came to the front).
    package static func probeAll(_ why: String) {
        for connection in open.values { connection.probe(why) }
    }

    /// The Mac's network changed (`NWPathMonitor`): links waiting to dial again dial now, their
    /// trying from the start (failures on the network before count for nothing: Wi-Fi back after
    /// a flapping IPv6-only spell bought one dial, then 120 s parked, 2026-12-08); links up are
    /// checked.
    package static func networkChanged() {
        for connection in open.values { connection.networkChanged() }
    }

    /// This link's part of a network change (`networkChanged()`). Its pace (the backoff's step, the
    /// quick tries) starts afresh at most once per `freshAtMostEvery`, and a link that's down dials
    /// at once only within the quick dials' cap: past it, the backoff and parking go on (Edge
    /// Cases 0.3.13b). Its failed dials count afresh at each change: dials that failed while the
    /// network was changing never park the dial that comes when it settles.
    package func networkChanged() {
        let fresh = startAfresh()
        if transport == nil {
            failedDials = 0
            if fresh { attempts = 0 }
        }
        if fresh { quickTries = Self.quickTriesAfterNetwork }
        if transport == nil, users > 0, redial != nil || parked, !takeQuickDial() { return }
        probe("network")
    }

    /// Whether an event may start the counters afresh now (and, if so, it does from now).
    private func startAfresh() -> Bool {
        let now = ContinuousClock.now
        if let freshAt, now - freshAt < Self.freshAtMostEvery { return false }
        freshAt = now
        return true
    }

    /// Takes one of the quick dials, when the cap allows.
    private func takeQuickDial() -> Bool {
        let now = ContinuousClock.now
        quickDials.removeAll { now - $0 >= Self.quickSpan }
        guard quickDials.count < Self.quickDialsMax else { return false }
        quickDials.append(now)
        return true
    }

    /// While commands wait for answers: one that waited `unansweredAfter` probes the link. No
    /// timer runs while nothing is in flight.
    private func armWatchdog() {
        guard watchdog == nil, !inFlight.isEmpty else { return }
        let watched = inFlight
        let (sleep, wait) = (sleep, unansweredAfter)
        watchdog = Task { [weak self] in
            await sleep(wait)
            guard let self, !Task.isCancelled else { return }
            self.watchdog = nil
            if !self.inFlight.isDisjoint(with: watched) { self.probe("unanswered") }
            self.armWatchdog()
        }
    }

    /// The box's usage ledger since the cursor kept, a page at a time: requests into forwarded
    /// usage, plan readings into the snapshot log. One pull at a time.
    private func pullUsage() {
        guard usagePull == nil else { return }
        usagePull = Task { [weak self] in
            await self?.pullUsagePages()
            self?.usagePull = nil
        }
    }

    /// The same, awaited (the usage card opening): a pull under way is waited for.
    package func catchUpUsage() async {
        guard boxMinor >= 12, control == .full else { return }
        pullUsage()
        await usagePull?.value
    }

    private func pullUsagePages() async {
        for _ in 0..<100 {
            guard let page = await usagePage(after: usageCursor) else { return }
            for line in page.lines {
                if line.isPlan {
                    if let snapshot = Self.planSnapshot(line, key: alias, source: "box") { Self.planSink(snapshot) }
                } else {
                    await Self.usageSink(Self.forwarded(line, key: alias, title: chats[line.chat]?.title))
                }
            }
            usageCursor = page.cursor
            saveSoon()
            guard page.more, !page.lines.isEmpty else { return }
        }
    }

    /// Every linked box's usage, brought up to date at once.
    package static func catchUpBoxUsage() async {
        await withTaskGroup(of: Void.self) { group in
            for connection in linked where !connection.forgotten { group.addTask { await connection.catchUpUsage() } }
        }
    }

    /// A setup job on the box over this link (`host.job`): its end, or nil when the link isn't
    /// up, went down meanwhile, or the box never answered within the job's own bound.
    package func job(_ ask: JobWire.Ask) async -> JobWire.Result? {
        guard ready, transport != nil, caps.contains(JobWire.cap) else { return nil }
        serial += 1
        let id = "j\(serial).\(tag)"
        var ask = ask
        ask.id = id
        put(StreamWire.encode(ask))
        let (sleep, wait) = (sleep, JobWire.limit(ask.job) + .seconds(30))
        let timeout = Task { [weak self] in
            await sleep(wait)
            guard !Task.isCancelled else { return }
            self?.jobWaits.removeValue(forKey: id)?.resume(returning: nil)
        }
        let result = await withCheckedContinuation { jobWaits[id] = $0 }
        timeout.cancel()
        return result
    }

    private func usagePage(after cursor: Int?) async -> UsageWire.Page? {
        guard ready, transport != nil else { return nil }
        serial += 1
        let id = "u\(serial).\(tag)"
        put(StreamWire.encode(UsageWire.Since(id: id, cursor: cursor, plan: true)))
        let (sleep, wait) = (sleep, handshakeLimit)
        let timeout = Task { [weak self] in
            await sleep(wait)
            guard !Task.isCancelled else { return }
            self?.usageWaits.removeValue(forKey: id)?.resume(returning: nil)
        }
        let page = await withCheckedContinuation { usageWaits[id] = $0 }
        timeout.cancel()
        return page
    }

    // MARK: Taken offline

    /// Whether a box is taken offline on this Mac (Kore: `NetPauses`; tests set their own).
    package static var isPaused: @MainActor (String) -> Bool = { NetPauses.shared.contains($0) }
    /// This link's own look (a test's, without touching every other link in the process).
    @ObservationIgnored package var isPaused: @MainActor (String) -> Bool = { HostConnection.isPaused($0) }

    /// Taken offline: the link ends and isn't dialled again until `bringOnline`.
    package func takeOffline() {
        guard phase != .refused(.paused) else { return }
        refuse(.paused)
        HostLog.note(alias, "taken offline", nil)
    }

    /// Brought online again: dials now when something holds it.
    package func bringOnline() {
        guard phase == .refused(.paused) else { return }
        phase = .idle
        attempts = 0
        if users > 0 { dial() }
    }

    // MARK: KoreNet on the box

    /// `device.rekey` to the box (RC1): its answer, or nil when the link isn't up or goes first.
    /// `taken` runs as an ok answer is read, before the box's `bye rekeyed` can dial again.
    package func rekey(_ ask: RekeyWire.Ask, taken: @escaping @MainActor () -> Void) async -> RekeyWire.Result? {
        guard ready, transport != nil else { return nil }
        put(DevicesWire.encode(ask))
        return await withCheckedContinuation { rekeyWaits[ask.id] = ($0, taken) }
    }

    package func noteKey(_ line: String?) {
        if keyNote != line { keyNote = line }
    }

    /// `net.set{on}` to the box, as its owner Mac (turning it on takes the SSH route): its answer,
    /// or nil when the link isn't up or goes before it comes.
    func setBoxNet(_ on: Bool) async -> NetSwitchWire.Result? {
        guard ready, transport != nil else { return nil }
        serial += 1
        let id = "n\(serial).\(tag)"
        put(DevicesWire.encode(NetSwitchWire.Set(id: id, on: on)))
        return await withCheckedContinuation { netSwitchWaits[id] = $0 }
    }

    /// Dials again at once, so the box's `net.node` is heard anew (its KoreNet just came on, or
    /// its Tailscale started).
    package func relink(_ why: String) {
        // Asked to look anew (Join, the box's Tailscale came on): a KoreNet hold-off goes.
        clearNetHold()
        guard transport != nil else { return }
        // A KoreNet dial under way hears `net.node` anew on its welcome (on SSH too, should it fail).
        if route == .net, !ready { return }
        // Up over SSH: it moves the way a tailnet coming back moves it, once nothing is in
        // flight and without showing offline in between (`preferNet`). This Mac's tailnet can't
        // dial it now: it dials again over SSH below, so the box is heard anew all the same.
        if case .ssh? = route, ready, activeRouter != nil {
            HostLog.note(alias, "relink", why)
            if preferNet() { return }
        }
        redialNow = true
        drop(why)
    }

    /// The box took this Mac's key (an enroll over `attach --proto 2`): KoreNet may be tried again.
    func keyTaken() {
        guard refusedOnNet else { return }
        refusedOnNet = false
        HostLog.note(alias, "korenet", "re-keyed over SSH")
    }

    private func clearNetHold() {
        netRetry?.cancel()
        netRetry = nil
        netHeldOff = false
        netFailures = 0
    }

    /// KoreNet held off after a failure (`failures` before it): tried again after `netRetryAfter`,
    /// twice as long for each failure since it last stayed up (30, 60, 120, 240 s).
    private func holdNet(_ failures: Int) {
        netHeldOff = true
        netRetry?.cancel()
        let sleep = sleep, after = netRetryAfter * (1 << min(max(failures - 1, 0), 3))
        netRetry = Task { [weak self] in
            await sleep(after)
            guard !Task.isCancelled, let self else { return }
            self.netHeldOff = false
            self.preferNet()
        }
    }

    // MARK: Make before break (0.3.14)

    /// A KoreNet link dialled beside the live SSH one (`LinkStandby`): what it brings is held
    /// until its first probe is answered, then the link moves over to it (`swap`).
    private final class Standby {
        let transport: any HostTransport
        let dial: Int
        /// `nodeOnlines` when it was dialled.
        var onlines = 0
        /// The revision its hello named: its catch-up (`delta` since it) stands in for a snapshot.
        var at: LinkMessage.Cursor?
        var frames: [Data] = []
        var held = 0
        var probe: String?
        var pump: Task<Void, Never>?
        var timer: Task<Void, Never>?

        init(_ transport: any HostTransport, dial: Int) {
            self.transport = transport
            self.dial = dial
        }
    }

    /// The link a move left: open only for the answers it owes, then closed.
    private final class Retiring {
        let transport: any HostTransport
        var owed: Set<String>
        var timer: Task<Void, Never>?

        init(_ transport: any HostTransport, owed: Set<String>) {
            self.transport = transport
            self.owed = owed
        }
    }

    @ObservationIgnored private var standby: Standby?
    @ObservationIgnored private var retiring: Retiring?
    /// Read by the router as it makes a KoreNet transport: this one stands by beside the live link
    /// (its hello says `beside`).
    @ObservationIgnored private(set) var dialsBeside = false
    /// How long a move's old link may take to answer what it owes; what's left after goes again
    /// on the new link (a forwarded call: the box runs each id once) or says it was lost.
    @ObservationIgnored var retireAfter: Duration = .seconds(30)
    /// What a standby link may bring before its probe is answered; past it, it gives up.
    static let standbyHeldMax = 8 << 20
    /// Moves made over to KoreNet with no drop (tests and the log).
    @ObservationIgnored private(set) var netMoves = 0
    /// A KoreNet link is standing by beside this one (tests).
    var standingBy: Bool { standby != nil }
    /// A move's old link is still open for what it owes (tests).
    var retiringOpen: Bool { retiring != nil }

    /// Dials KoreNet beside the live SSH link. The live link is left as it is: if the new one
    /// never answers, nothing on screen changed.
    private func standBy(_ router: any NetRouter) {
        guard standby == nil, retiring == nil else { return }
        dialsBeside = true
        let made = router.transport(for: self)
        dialsBeside = false
        guard let made else { return }
        dials += 1
        let next = Standby(made, dial: dials)
        next.onlines = nodeOnlines
        // What its hello named (`KoreNetSwitch` read it as it made the transport, just now).
        next.at = boxAt
        standby = next
        HostLog.note(alias, "korenet", "dialling KoreNet beside the SSH link")
        do {
            try made.start()
        } catch {
            return standbyFailed("couldn't start: \(error.localizedDescription)")
        }
        next.pump = Task { [weak self] in
            for await event in made.events {
                guard let self else { return }
                if self.transport === made {
                    // Moved over: the link's own frames from here.
                    switch event {
                    case .frame(let data): self.take(data)
                    case .closed(let reason): self.dropped(reason)
                    }
                } else if self.standby === next {
                    switch event {
                    case .frame(let data): self.standbyTook(data, next)
                    case .closed(let reason): self.standbyFailed(reason ?? "closed")
                    }
                } else {
                    return
                }
            }
        }
        // Its handshake and its probe's answer, in the time the link's own would take.
        let sleep = sleep, limit = handshakeLimit + probeWait
        next.timer = Task { [weak self] in
            await sleep(limit)
            guard !Task.isCancelled, let self, self.standby === next else { return }
            self.standbyFailed("no answer")
        }
    }

    /// A frame on the standby link: held, in order, for the move; once its state is in (its
    /// snapshot or catch-up), a probe; its answer moves the link over.
    private func standbyTook(_ frame: Data, _ next: Standby) {
        guard let data = try? LinkZip.unpack(frame, max: LinkFrame.outboundMax) else { return standbyFailed("a frame Kore couldn't read") }
        if let probe = next.probe, case .folders(let id, _)? = try? HostWire.decode(data), id == probe {
            return swap(next)
        }
        switch LinkBytes.type(data) {
        case "bye": return standbyFailed("the box said bye")
        // Nothing was asked on it; its chats aren't followed yet.
        case "result", "chat.events": return
        default: break
        }
        next.frames.append(frame)
        next.held += frame.count
        guard next.held <= Self.standbyHeldMax else { return standbyFailed("too much before it answered") }
        // Its state: a snapshot, or (S4a) the catch-up from the revision its hello named.
        if next.probe == nil, ["snapshot", "delta"].contains(LinkBytes.type(data)) {
            serial += 1
            let id = "m\(serial)"
            next.probe = id
            next.transport.send(HostWire.foldersList(id: id))
        }
    }

    /// The standby link didn't answer, or ended: closed, the SSH link as it was. It counts as a
    /// KoreNet failure, so the next try waits longer each time (no flipping between routes).
    private func standbyFailed(_ reason: String) {
        guard let next = standby else { return }
        standby = nil
        next.timer?.cancel()
        next.pump?.cancel()
        next.transport.close()
        // A node of the box came online while it failed (it dialled the one the box left): no
        // failure; the node that's up is dialled now.
        if nodeOnlines > next.onlines {
            HostLog.note(alias, "korenet", "KoreNet beside SSH didn't come up (\(reason)) · a node came online meanwhile, dialling it")
            preferNet()
            return
        }
        HostLog.note(alias, "korenet", "KoreNet beside SSH didn't come up (\(reason)) · SSH stays")
        netFailures += 1
        holdNet(netFailures)
    }

    /// The move: the standby link is the link now, its state applied in order (the link staying
    /// up, nothing shown as a relink); each chat followed goes on from where its copy stands, the
    /// box's catch-up bringing what came meanwhile, each item once (by its sequence); the windows'
    /// tabs, watches and the box's sync watch go over to it. The old link answers what it owes.
    private func swap(_ next: Standby) {
        standby = nil
        next.timer?.cancel()
        guard let old = transport, ready else {
            next.transport.close()
            return
        }
        netMoves += 1
        HostLog.note(alias, "korenet", "moved the link to KoreNet")
        // What waits to be deflated goes on the old link first; what it carried is owed there.
        lane.flush()
        retire(old, owed: inFlight.union(uploadWaits.keys))
        inFlight = []
        endLink("moved to KoreNet")
        pinger?.cancel()
        probing?.cancel()
        probing = nil
        looker?.cancel()
        looker = nil
        transport = next.transport
        transportDial = next.dial
        route = .net
        pump = next.pump
        lane = LinkZipLane(bytes: linkBytes)
        // The box routes to this link from here, and to the old one no more.
        next.transport.send(LinkStandby.take)
        // Its welcome (caps, its deflate), then its snapshot or its catch-up and what changed
        // since: the box's state as of now, each once, in order. Its catch-up is from the revision
        // this Mac named as it dialled, which the SSH link may have gone past meanwhile: what it
        // carries is each thing's state now, so taking it again changes nothing.
        catchingUpFrom = next.at
        for frame in next.frames { take(frame) }
        catchingUpFrom = nil
        // This link's box hasn't heard the pace.
        paceSaid = nil
        sayPace()
        (linkId, linkUp) = (LogTurns.make(), Date())
        activeRouter?.ready(self)
        let failures = netFailures
        clearNetHold()
        netFailures = failures
        Self.netUps += 1
        netUpAt = Self.netUps
        for (windowId, chatId) in shownTabs.sorted(by: { $0.key < $1.key }) { sendShown(windowId, chatId.isEmpty ? nil : chatId) }
        // Up, on KoreNet now (Join waits for it); it never went down, so nothing said it did.
        for watcher in Array(linkWatchers.values) { watcher(true) }
        // Each chat goes on live: no `linked`, so nothing is shown as caught up again.
        for follower in liveFollowers { askEvents(follower) }
        if !fileWatchers.isEmpty {
            Task { [weak self] in
                await self?.sendWatches()
                for watcher in self?.fileWatchers.values.map({ $0 }) ?? [] { watcher.changed?(BoxChange(folders: watcher.folders)) }
            }
        }
        armWatchdog()
        look()
        // Up on KoreNet a while: its failures before count for nothing.
        let stable = stableAfter, sleep = sleep
        pinger = Task { [weak self] in
            await sleep(stable)
            guard let self, !Task.isCancelled, self.ready, self.route == .net else { return }
            self.attempts = 0
            self.quickTries = 0
            self.netFailures = 0
        }
    }

    /// The old link after a move: open for the answers it owes, then `bye` and closed.
    private func retire(_ old: any HostTransport, owed: Set<String>) {
        let left = Retiring(old, owed: owed)
        retiring = left
        guard !owed.isEmpty else { return closeRetiring(left, closed: false) }
        let sleep = sleep, wait = retireAfter
        left.timer = Task { [weak self] in
            await sleep(wait)
            guard !Task.isCancelled, let self, self.retiring === left else { return }
            self.closeRetiring(left, closed: false)
        }
    }

    /// The old link's frames: only answers to what was asked on it; the rest is the new link's.
    private func retiringTook(_ event: TransportEvent, _ left: Retiring) {
        switch event {
        case .closed:
            closeRetiring(left, closed: true)
        case .frame(let frame):
            guard let data = try? LinkZip.unpack(frame, max: LinkFrame.outboundMax), let inbound = try? HostWire.decode(data) else { return }
            switch inbound {
            case .folders(let id, let list):
                if folderAsks[id] != nil { answerFolders(id, list) }
                left.owed.remove(id)
            case .link(let message):
                switch message {
                case .result(let result):
                    left.owed.remove(result.id)
                    handle(message, raw: data)
                case .historyPage:
                    handle(message, raw: data)
                case .unknown(let type) where Self.answers.contains(type):
                    handle(message, raw: data)
                default:
                    return
                }
            case .events, .box:
                return
            }
            if left.owed.isEmpty { closeRetiring(left, closed: false) }
        }
    }

    /// Answers a link carries to what was asked on it (beside `result`).
    private static let answers: Set<String> = [UsageWire.page, JobWire.result, NetSwitchWire.result, RekeyWire.result, UpdateWire.result]

    /// Done with the old link: what it still owed goes again on the link now (a forwarded call,
    /// which the box runs once), or says it was lost.
    private func closeRetiring(_ left: Retiring, closed: Bool) {
        guard retiring === left else { return }
        retiring = nil
        left.timer?.cancel()
        if !closed {
            left.transport.send(HostWire.bye())
            left.transport.close()
        }
        for id in left.owed.sorted() {
            if let wait = uploadWaits.removeValue(forKey: id) {
                wait.resume(returning: LinkMessage.Result(id: id, ok: false, code: .unknown, message: lostLine))
            } else if let data = resend[id] {
                if ready, transport != nil {
                    inFlight.insert(id)
                    put(data)
                } else {
                    outbox.append((id, data))
                }
            } else {
                finish(id, ok: false, message: lostLine)
            }
        }
    }

    /// A standby link and a move's old link end (the link ended, stopped or was refused).
    private func endSideLinks() {
        if let next = standby {
            standby = nil
            next.timer?.cancel()
            next.pump?.cancel()
            next.transport.close()
        }
        if let left = retiring { closeRetiring(left, closed: false) }
    }

    // MARK: Rekey (`NodeMigration`)

    /// Its copy's writes wait while the folder moves.
    package func holdCache() { cacheHeld = true }

    /// The move didn't happen: what waited goes to the copy where it was.
    func releaseCache() {
        cacheHeld = false
        flushHeld()
    }

    /// The box's stores moved to `key` (its KoreNet id): it's that key's connection from now on,
    /// its copy the one there, and what waited is written there.
    package func rekey(to key: String) {
        let old = alias
        guard key != old else { return releaseCache() }
        if Self.open[old] === self {
            Self.open[old] = nil
            Self.open[key] = self
        }
        if Self.made[old] === self {
            Self.made[old] = nil
            Self.made[key] = self
        }
        alias = key
        cache = HostCache(alias: key, root: cache.root)
        if case .ssh = route { route = .ssh(alias: sshAlias, grant: grant) }
        HostLog.note(key, "rekeyed", old)
        cacheHeld = false
        // Whatever waited, and the state as it is, go under the new key.
        heldWrites = false
        saveNow()
        keepOutbox()
    }

    private func flushHeld() {
        guard heldWrites else { return }
        heldWrites = false
        saveNow()
        keepOutbox()
    }

    // MARK: Arsenal on the box (1.6)

    /// Answers a box chat's tool calls (`agent.call`): Kore's agent channel, which decides each by
    /// that chat's tier here. Unset, every call is refused.
    package static var toolCalls: (@MainActor (HostConnection, BoxToolCall) async -> BoxToolResult)?

    /// Only a full grant's link carries calls; each is answered on the link it came on, if that
    /// link is still up.
    private func toolCall(_ raw: Data) {
        guard control == .full, let call = try? JSONDecoder().decode(BoxToolCall.self, from: raw) else { return }
        let link = transport
        Task { [weak self] in
            guard let self else { return }
            var result = await Self.toolCalls?(self, call) ?? BoxToolResult(id: call.id, ok: false, code: "denied", text: "Kore's agent control is off.")
            result.id = call.id
            guard let link, self.transport === link, self.ready else { return }
            link.send(BoxTools.encode(result))
        }
    }

    // MARK: Reading the state

    /// A served folder's window on the box: as `folders.list` named it, else by its path (a window
    /// opened before the box listed its folders here, or with this Mac's copy gone).
    package func windowId(of folder: String) -> String { Self.windowId(of: folder, folders) }

    /// The box's window of one of its folders, as this Mac names the folder.
    package func window(of folder: String) -> LinkWindow? {
        let id = windowId(of: folder)
        return windows.first { $0.id == id }
    }

    package nonisolated static func windowId(of folder: String, _ folders: [BoxFolder]) -> String {
        folders.first { $0.path == folder }?.windowId ?? BoxFolder.windowId(folder)
    }

    /// The chats the box has in a folder, in its tab order: its window's tabs.
    package func chats(in folder: String) -> [ChatMeta] { Self.chats(in: folder, windows: windows, folders: folders) { chats[$0] } }

    /// A folder's window's chats, in its tab order (a board's at its place), from a box's windows
    /// and its chats by id.
    package nonisolated static func chats(in folder: String, windows: [LinkWindow], folders: [BoxFolder], _ chat: (String) -> ChatMeta?) -> [ChatMeta] {
        let window = windowId(of: folder, folders)
        return windows.filter { $0.id == window || $0.path == folder }
            .flatMap { $0.tabs.flatMap { tab in tab.chatId.map { [$0] } ?? tab.board?.sections.flatMap(\.chatIds) ?? [] } }.compactMap(chat)
    }

    /// A CLI's models, as its pickers list them.
    package func models(_ provider: String) -> [ModelOption] {
        (clis.first { $0.provider == provider }?.models ?? []).map {
            ModelOption(id: $0.id, name: $0.name, resolved: $0.name, efforts: $0.efforts, supportsAutoMode: $0.auto, supportsFastMode: $0.fast)
        }
    }
}

/// HostClient's lines in `~/Library/Logs/Kore/hosts.log`: the alias and what the link did, and
/// SSH's own last line when it ended; never a message.
package enum HostLog {
    private static let log = KoreLog.named("hosts")

    package static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// Each note as it's written (the KoreNet system tests trace them).
    nonisolated(unsafe) package static var tap: (@Sendable (String) -> Void)?

    package static func note(_ alias: String, _ what: String, _ detail: String?) {
        tap?([alias, what, detail].compactMap { $0 }.joined(separator: " "))
        log.write(what, ["host": alias, "reason": detail.flatMap(word)])
    }

    /// Phase 18: an audit line (`audit <event>`): ids and kinds, never content.
    package static func audit(_ event: String, _ fields: KeyValuePairs<String, String?>) {
        log.write("audit " + event, fields)
    }
}

/// The links held now, by alias (`HostConnection.open`): observed, unlike a static, so a view
/// that found no link for a box draws again when one is held.
@MainActor @Observable
final class HeldLinks {
    static let shared = HeldLinks()
    var open: [String: HostConnection] = [:]
}
