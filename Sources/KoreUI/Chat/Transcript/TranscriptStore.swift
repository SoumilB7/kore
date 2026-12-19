import AppKit
import Foundation
import KoreCore
import Observation
import src

@MainActor @Observable
package final class TranscriptStore {
    package let log = TranscriptLog()

    init() {
        log.view = self
        log.agentShapes = AgentShape.allCases.count
    }

    package typealias Entry = TranscriptLog.Entry
    package typealias AgentInfo = TranscriptLog.AgentInfo
    package typealias Outcome = TranscriptLog.Outcome
    package typealias Turn = TranscriptLog.Turn
    private(set) var sentAt: Date? {
        get { log.sentAt }
        _modify { yield &log.sentAt }
    }
    package private(set) var pendingSendSince: Date? {
        get { log.pendingSendSince }
        _modify { yield &log.pendingSendSince }
    }
    private var parkedAgents: [String: AgentInfo] {
        get { log.parkedAgents }
        _modify { yield &log.parkedAgents }
    }
    private var keptLanes: Set<String> {
        get { log.keptLanes }
        _modify { yield &log.keptLanes }
    }
    private var touchesDirty: Bool {
        get { log.touchesDirty }
        _modify { yield &log.touchesDirty }
    }
    private var lastAnswerTurn: String? {
        get { log.lastAnswerTurn }
        _modify { yield &log.lastAnswerTurn }
    }
    private var turnFirst: [String: UUID] {
        get { log.turnFirst }
        _modify { yield &log.turnFirst }
    }
    private var refusedTurns: [String] {
        get { log.refusedTurns }
        _modify { yield &log.refusedTurns }
    }
    private var pendingApprovals: [String: Bool] {
        get { log.pendingApprovals }
        _modify { yield &log.pendingApprovals }
    }
    private var compactingSince: Date? {
        get { log.compactingSince }
        _modify { yield &log.compactingSince }
    }
    private var connection: Connection {
        get { log.connection }
        _modify { yield &log.connection }
    }
    private var compactingAt: Int? {
        get { log.compactingAt }
        _modify { yield &log.compactingAt }
    }
    private var latestTurn: String? {
        get { log.latestTurn }
        _modify { yield &log.latestTurn }
    }
    private var retryDismissed: String? {
        get { log.retryDismissed }
        _modify { yield &log.retryDismissed }
    }
    package private(set) var entries: [Entry] {
        get { log.entries }
        _modify { yield &log.entries }
    }
    private var position: [UUID: Int] {
        get { log.position }
        _modify { yield &log.position }
    }
    func index(of id: UUID) -> Int? { log.index(of: id) }
    private var turns: [String: Turn] {
        get { log.turns }
        _modify { yield &log.turns }
    }
    private var current: String? {
        get { log.current }
        _modify { yield &log.current }
    }
    private var liveTurn: String? {
        get { log.liveTurn }
        _modify { yield &log.liveTurn }
    }
    private var liveSendSince: Date? {
        get { log.liveSendSince }
        _modify { yield &log.liveSendSince }
    }
    private var blocks: [String: UUID] {
        get { log.blocks }
        _modify { yield &log.blocks }
    }
    private var tools: [String: UUID] {
        get { log.tools }
        _modify { yield &log.tools }
    }
    private var lanes: [String: [Entry]] {
        get { log.lanes }
        _modify { yield &log.lanes }
    }
    private var laneTools: [String: (agent: String, index: Int)] {
        get { log.laneTools }
        _modify { yield &log.laneTools }
    }
    private var agentCards: [String: UUID] {
        get { log.agentCards }
        _modify { yield &log.agentCards }
    }
    private var batching: Bool {
        get { log.batching }
        _modify { yield &log.batching }
    }
    package var providerName: String {
        get { log.providerName }
        _modify { yield &log.providerName }
    }
    private var laneAgents: [String: (parent: String, entry: UUID)] {
        get { log.laneAgents }
        _modify { yield &log.laneAgents }
    }
    private var agentOrder: [String] {
        get { log.agentOrder }
        _modify { yield &log.agentOrder }
    }
    private var loadedAgents: Set<String> {
        get { log.loadedAgents }
        _modify { yield &log.loadedAgents }
    }
    private var loadingHistory: Bool {
        get { log.loadingHistory }
        _modify { yield &log.loadingHistory }
    }
    private var workedBefore: TimeInterval {
        get { log.workedBefore }
        _modify { yield &log.workedBefore }
    }
    var turnIsOpen: Bool { log.turnIsOpen }
    package var storyTurnOpen: Bool { turnIsOpen }
    private func endUnfinishedAgents(from first: Int = 0) { log.endUnfinishedAgents(from: first) }
    package func compacting(_ on: Bool, at point: Int? = nil) { log.compacting(on, at: point) }
    var connectionWord: String? { log.connectionWord }
    package var workRunning: Bool { log.workRunning }
    package func connected(_ state: Connection) { log.connected(state) }
    private var turnShowsSpinner: Bool { log.turnShowsSpinner }
    func compacted(at date: Date, auto: Bool? = nil) { log.compacted(at: date, auto: auto) }
    func compactionFailed(_ reason: String) { log.compactionFailed(reason) }
    package func compactionSummary(_ text: String, title: String? = nil) { log.compactionSummary(text, title: title) }
    package func forkedFrom(_ title: String) { log.forkedFrom(title) }
    package func continued(_ text: String, help: String) { log.continued(text, help: help) }
    package func carriedFrom(_ text: String, help: String) { log.carriedFrom(text, help: help) }
    static let forkSource = TranscriptLog.forkSource
    static let compactionRow = TranscriptLog.compactionRow
    private static let time = TranscriptLog.time
    func turnStarted(_ id: String, at date: Date = Date()) { log.turnStarted(id, at: date) }
    func finalAnswer(block: String) { log.finalAnswer(block: block) }
    func turnFinished(_ id: String?, _ outcome: Outcome, duration: TimeInterval? = nil, at date: Date = Date(), preserving observed: Set<String> = []) { log.turnFinished(id, outcome, duration: duration, at: date, preserving: observed) }
    func turnChanges(_ id: String, _ changes: [FileChange]) { log.turnChanges(id, changes) }
    func changes(ofTurn id: String) -> [FileChange] { log.changes(ofTurn: id) }
    var latestTurnSlept: Bool { log.latestTurnSlept }
    func agentAsked(_ approval: String, agent: String) { log.agentAsked(approval, agent: agent) }
    func approvalAsked(_ approval: String, question: Bool) { log.approvalAsked(approval, question: question) }
    package func approvalSettled(_ approval: String) { log.approvalSettled(approval) }
    var workedFor: TimeInterval { log.workedFor }
    func agentID(forCard key: String) -> String? { log.agentID(forCard: key) }
    package func keepLane(of id: String) { log.keepLane(of: id) }
    package func needsHistory(_ id: String) -> Bool { log.needsHistory(id) }
    func lane(_ id: String) -> [Entry] { log.lane(id) }
    package func agent(_ id: String) -> AgentInfo? { log.agent(id) }
    func user(_ text: String, attachments: [SentAttachment], source: String? = nil) { log.user(text, attachments: attachments, source: source) }
    func peer(from: String, text: String, turn: String?, source: String? = nil) { log.peer(from: from, text: text, turn: turn, source: source) }
    typealias TextKind = TranscriptLog.TextKind
    func text(_ block: String, _ kind: TextKind, _ text: String, agent: String? = nil) { log.text(block, kind, text, agent: agent) }
    func toolStarted( id: String, name: String, detail: String, input: String? = nil, summary: String? = nil, path: String? = nil, readOnly: Bool = false, agent: String? = nil ) { log.toolStarted(id: id, name: name, detail: detail, input: input, summary: summary, path: path, readOnly: readOnly, agent: agent) }
    func toolOutput(id: String, _ text: String) { log.toolOutput(id: id, text) }
    func toolFinished(id: String, output: String?, isError: Bool) { log.toolFinished(id: id, output: output, isError: isError) }
    func toolStopped(id: String) { log.toolStopped(id: id) }
    func fileChanged(tool id: String, _ changes: [FileChange]) { log.fileChanged(tool: id, changes) }
    private var queued: [(id: String, entry: Entry)] {
        get { log.queued }
        _modify { yield &log.queued }
    }
    func messageQueued(id: String, text: String, attachments: [SentAttachment]) { log.messageQueued(id: id, text: text, attachments: attachments) }
    func queuedMessage(id: String, _ delivery: QueuedDelivery) { log.queuedMessage(id: id, delivery) }
    package var provider: ProviderDescriptor? {
        get { log.provider }
        _modify { yield &log.provider }
    }
    private var permissionsMode: String? {
        get { log.permissionsMode }
        _modify { yield &log.permissionsMode }
    }
    private var planOn: Bool {
        get { log.planOn }
        _modify { yield &log.planOn }
    }
    private func option(_ id: String) -> ModeOption? { log.option(id) }
    func modeChanged(_ change: ModeChange) { log.modeChanged(change) }
    func planModeChanged(_ change: PlanModeChange) { log.planModeChanged(change) }
    private func refused(asked: String, kept: String) { log.refused(asked: asked, kept: kept) }
    func notice(_ text: String, isError: Bool) { log.notice(text, isError: isError) }
    func freeAgentIndex() -> Int { log.freeAgentIndex() }
    func agentSpawned( id: String, name: String, type: String?, model: String? = nil, prompt: String? = nil, background: Bool = false, tool: String?, parent: String? = nil, at date: Date = Date() ) { log.agentSpawned(id: id, name: name, type: type, model: model, prompt: prompt, background: background, tool: tool, parent: parent, at: date) }
    func agentProgress( id: String, tokens: Int?, tools count: Int?, lastTool: String?, duration: TimeInterval?, approximate: Bool = false ) { log.agentProgress(id: id, tokens: tokens, tools: count, lastTool: lastTool, duration: duration, approximate: approximate) }
    func agentFinished(id: String, status: AgentInfo.Status, result: String?, at date: Date = Date()) { log.agentFinished(id: id, status: status, result: result, at: date) }
    func agentResumed(id: String, at date: Date = Date()) { log.agentResumed(id: id, at: date) }
    func agentBackgrounded(id: String) { log.agentBackgrounded(id: id) }
    package func actionDenied() { log.actionDenied() }
    func refused(_ id: String, _ refusal: Refusal) { log.refused(id, refusal) }
    package func prompt(of turn: String) -> String? { log.prompt(of: turn) }
    package var retryableTurn: String? { log.retryableTurn }
    private func changed(turn id: String?) { log.changed(turn: id) }
    private func turnIndex(_ id: String?) -> Int? { log.turnIndex(id) }
    private func cardIndex(_ agent: String) -> Int? { log.cardIndex(agent) }
    private func update(tool id: String, files: Bool = true, _ change: (inout Entry) -> Void) { log.update(tool: id, files: files, change) }

    package func apply(_ event: ChatEvent) { log.apply(event) }
    package func apply(_ event: ChatEvent, preserving observed: Set<String>) { log.apply(event, preserving: observed) }

    @ObservationIgnored private var chipsByEntry: [UUID: [Attachment]] = [:]

    package func chips(_ entry: Entry) -> [Attachment] { chipsByEntry[entry.id] ?? [] }

    package func chips(_ files: [SentAttachment], for entry: UUID, from earlier: UUID?) {
        if let earlier, let made = chipsByEntry.removeValue(forKey: earlier) {
            chipsByEntry[entry] = made
        } else {
            chipsByEntry[entry] = files.map(Self.chip)
        }
    }

    package func dropChips(_ entry: UUID) { chipsByEntry[entry] = nil }

    package func agentsChanged() { agentsVersion &+= 1 }

    static func chip(_ a: SentAttachment) -> Attachment {
        if let url = a.url, FileManager.default.fileExists(atPath: url.path) { return Attachment(url: url) }
        return Attachment(name: a.name, kind: a.kind, imageData: a.image)
    }

    enum Row: Identifiable, Equatable {
        case entry(Entry)
        case tool(Entry, open: Bool)
        case thinking(Entry, open: Bool)
        case file(Entry, open: Bool, openFiles: Set<String>)
        case agent(Entry, lane: [Row], open: Bool)
        case fold(Fold)
        case rule(turn: String)
        case outcome(turn: String, text: String, continues: Date? = nil, sends: String? = nil, retry: Bool = false, refusal: Refusal? = nil)
        case signIn(turn: String, said: String)
        case slept(turn: String, said: String)
        case changes(turn: String, files: Int, added: Int, removed: Int)
        case explored([Entry], open: Bool)
        case message(Entry, open: Bool, expanded: Bool)
        case summary(Entry, expanded: Bool)
        case queued(Entry)
        case spinner(turn: String, since: Date, claude: Bool, word: String?, connection: Connection = .ok)

        var id: String {
            switch self {
            case .entry(let e), .tool(let e, _), .thinking(let e, _), .file(let e, _, _), .agent(let e, _, _),
                .message(let e, _, _), .summary(let e, _):
                e.id.uuidString
            case .queued(let e): "queued-\(e.id.uuidString)"
            case .fold(let f): "fold-\(f.turn)"
            case .rule(let t): "rule-\(t)"
            case .outcome(let t, _, _, _, _, _), .signIn(let t, _), .slept(let t, _): "outcome-\(t)"
            case .changes(let t, _, _, _): "changes-\(t)"
            case .explored(let entries, _): entries.first?.id.uuidString ?? "explored"
            case .spinner(let t, _, _, _, _): "spinner-\(t)"
            }
        }
    }

    struct Fold: Equatable {
        let turn: String
        let label: String
        let outcome: WorkedFor.Outcome?
        let denied: Int
        let open: Bool
        var live = false
        var count: String?
        var failed = false
        var now: ModeMark?
    }

    struct FileTouch: Equatable {
        let path: String
        var added: Int
        var removed: Int
        let turn: String
        var agentIndex: Int?
        var agentName: String?
        var writing: Bool
    }

    struct Item: Identifiable, Equatable {
        let row: Row
        let dot: TimelineDot?
        let above: Bool
        let below: Bool
        let id: String
        var actions: MessageActions?
    }

    private var firstMessage: UUID? { hasUnloaded ? nil : entries.first { ($0.kind == .user || $0.kind == .peer) && $0.isTurnMessage }?.id }

    struct MessageActions: Equatable {
        let always: Bool
        let canFork: Bool
        let canRollBack: Bool
    }

    struct Section: Identifiable, Equatable {
        let id: String
        let header: Entry?
        let headerOpen: Bool
        let items: [Item]
        var turn: UUID? = nil
    }

    @MainActor @Observable
    final class SectionModel: Identifiable {
        let id: String
        private(set) var header: Entry?
        private(set) var headerOpen: Bool
        private(set) var items: [Item]

        init(_ section: Section) {
            id = section.id
            header = section.header
            headerOpen = section.headerOpen
            items = section.items
        }

        func update(_ section: Section) -> Bool {
            var changed = false
            if header != section.header {
                header = section.header
                changed = true
            }
            if headerOpen != section.headerOpen {
                headerOpen = section.headerOpen
                changed = true
            }
            if items != section.items {
                items = section.items
                changed = true
            }
            return changed
        }
    }

    private(set) var sections: [SectionModel] = []

    private(set) var tail = 0

    private(set) var agentsVersion = 0

    var agentSummary: AgentSummary {
        access(keyPath: \.agentSummary)
        return storedSummary
    }

    @ObservationIgnored private var storedSummary = AgentSummary()

    // Store before announcing: SwiftUI can draw during the observer callback and read the old value.
    private func publish(_ summary: AgentSummary) {
        guard summary != storedSummary else { return }
        storedSummary = summary
        withMutation(keyPath: \.agentSummary) {}
    }

    struct AgentSummary: Equatable {
        var count = 0
        var stopped = 0
        var total: Int { count + stopped }
        var running: [AgentRef] = []
        var waiting = false
        var first: [AgentRef] = []
        var failed: [String] = []
    }

    static func distinctShapes(_ refs: [AgentRef], limit: Int = 3) -> [AgentRef] {
        var seen = Set<Int>(), picked: [AgentRef] = []
        for ref in refs where picked.count < limit && seen.insert(ref.index % AgentShape.allCases.count).inserted {
            picked.append(ref)
        }
        return picked
    }

    struct AgentRef: Equatable, Identifiable {
        let id: String
        let index: Int
        let name: String
        let status: AgentInfo.Status
        var background = false
    }

    struct AgentNode: Identifiable, Equatable {
        let info: AgentInfo
        let depth: Int
        let isLast: Bool
        let rails: [Bool]
        var background = false
        var id: String { info.id }
    }

    private(set) var folded: (turn: String, answer: String, seq: Int)?

    private(set) var hiddenTurns = 0

    private(set) var messageMarks: [MessageMark] = []
    package var messageCount: Int { messageMarks.count }

    private(set) var earlierMarks: [EarlierMessage] = []

    var pendingMessage: (query: String, until: Date)?

    @ObservationIgnored package var storyRail: (
        jump: (Int) -> Void, hover: (Int?) -> Void, current: () -> Int?, ticks: () -> [(index: Int, y: CGFloat)], room: () -> CGFloat,
        click: (CGFloat) -> Void
    )?

    package private(set) var earlierAvailable = false

    package private(set) var loadingEarlier = false

    private(set) var fileTouches: [String: FileTouch] = [:]

    package func sending(_ on: Bool, at date: Date = Date()) {
        guard !batching, on != (pendingSendSince != nil) else { return }
        pendingSendSince = on ? date : nil
        changed(at: turnIndex(current) ?? entries.count - 1)
    }

    @ObservationIgnored var savedScroll: SavedScroll?

    struct SavedScroll {
        var row: String?
        var inRow: CGFloat
        var offset: CGFloat
        var atEnd: Bool
    }

    @ObservationIgnored private var windowStart: UUID?

    @ObservationIgnored private var windowPlaced = false

    static let openTurns = 10

    static let keptTurns = 15

    @ObservationIgnored private var hasUnloaded = false

    package var mayHaveLeft: Bool { hasUnloaded }

    @ObservationIgnored var readerAtEnd: (() -> Bool)?
    @ObservationIgnored var storyEndWhy: (() -> String)?

    @ObservationIgnored var readerView: ObjectIdentifier?

    @ObservationIgnored var viewsOnScreen = 0 {
        didSet {
            guard viewsOnScreen > oldValue else { return }
            viewed = true
            catchUp()
        }
    }

    @ObservationIgnored private var viewed = false

    @ObservationIgnored var covered = false {
        didSet { if oldValue, !covered { catchUp() } }
    }

    var isOnScreen: Bool { viewsOnScreen > 0 && !covered }

    @ObservationIgnored var backAtEnd: (() -> Void)?

    @ObservationIgnored private var leftUnseen = false

    private(set) var unloads = 0

    func seenAgain() {
        guard leftUnseen else { return }
        leftUnseen = false
        DispatchQueue.main.async { [weak self] in self?.backAtEnd?() }
    }

    @ObservationIgnored private var staysUntil = Date.distantPast

    private static let readInStays: TimeInterval = 2

    @ObservationIgnored private var leftTurns: [String: LeftTurn] = [:]

    @ObservationIgnored private var leftWork: TimeInterval = 0

    private struct LeftTurn {
        let duration: TimeInterval?
        let outcome: Outcome
        let denied: Int
        let open: Bool
        let touched: Bool
        let startMode: String?
        let endMode: String?
    }

    @ObservationIgnored private var dirtyFrom: Int?

    @ObservationIgnored private var sectionStarts: [Int] = []

    @ObservationIgnored private var answerActions: [String: MessageActions] = [:]

    @ObservationIgnored private(set) var drawScheduled = false

    static let drawInterval: TimeInterval = 1.0 / 30

    static let hiddenDrawInterval: TimeInterval = 0.5

    @ObservationIgnored var hidden = false {
        didSet { if oldValue, !hidden { catchUp() } }
    }

    var unseen: Bool { (hidden || viewed) && !isOnScreen || windowsCovered }

    // Off-screen windows run no SwiftUI updates, so a view's own hidden/covered flags can be stale.
    @ObservationIgnored private(set) var seenIn: [ObjectIdentifier: SeenWindow] = [:]

    struct SeenWindow {
        weak var window: NSWindow?
        let watch: NSObjectProtocol
    }

    func seen(_ seen: Bool, in window: NSWindow?) {
        guard let window else { return }
        let key = ObjectIdentifier(window)
        if !seen {
            if let gone = seenIn.removeValue(forKey: key) { NotificationCenter.default.removeObserver(gone.watch) }
            return
        }
        guard seenIn[key] == nil else { return }
        let watch = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.unseen else { return }
                self.catchUp()
            }
        }
        seenIn[key] = SeenWindow(window: window, watch: watch)
    }

    var windowsCovered: Bool {
        !seenIn.isEmpty && !seenIn.values.contains { $0.window.map(WindowSight.shows) == true }
    }

    isolated deinit {
        for seen in seenIn.values { NotificationCenter.default.removeObserver(seen.watch) }
    }

    func catchUp() {
        drawScheduled = false
        rebuild()
    }

    var composerGrowth: CGFloat = 0

    @ObservationIgnored lazy var selection: TranscriptSelection = {
        let made = TranscriptSelection(store: self)
        made.textLaidOut = { [weak self] entry in self?.findIfMade?.laidOut(entry) }
        made.find = find
        return made
    }()
    @ObservationIgnored lazy var find: TranscriptFind = {
        let made = TranscriptFind(store: self)
        findIfMade = made
        return made
    }()
    @ObservationIgnored private(set) var findIfMade: TranscriptFind?
    @ObservationIgnored var findScroll: ((String, CGFloat) -> Void)?
    @ObservationIgnored var findScrollView: (() -> NSScrollView?)?

    @ObservationIgnored var storyScroll: ((String) -> Void)?

    @ObservationIgnored var storyRebuild: (() -> Void)?

    @ObservationIgnored var storyScrollView: (() -> NSScrollView?)?

    @ObservationIgnored private var openKeys: Set<String> = []

    @ObservationIgnored private var foldSeq = 0

    @ObservationIgnored package var chatID: (() -> String?)?

    func batch(_ changes: () -> Void) {
        batching = true
        changes()
        batching = false
        for i in entries.indices where entries[i].startedAt == nil && (entries[i].kind == .thinking || entries[i].kind == .answer) {
            entries[i].done = true
        }
        invalidateAll()
        rebuild()
    }

    package func replay(_ events: [ChatEvent]) {
        batch {
            events.forEach(apply)
            compactingSince = nil
            compactingAt = nil
            endUnfinishedAgents()
            placeWindow()
        }
    }

    private func placeWindow() {
        guard !windowPlaced else { return }
        windowPlaced = true
        var users = 0
        for i in entries.indices.reversed() where entries[i].kind == .user {
            users += 1
            if users == Self.openTurns {
                windowStart = entries[i].id
                break
            }
        }
        countHidden()
    }

    private var windowStartIndex: Int { windowStart.flatMap { position[$0] } ?? 0 }

    package var userTurns: Int { entries.count { $0.kind == .user } }

    package func countHidden() {
        let hidden = entries[..<windowStartIndex].count { $0.kind == .user }
        if hidden != hiddenTurns { hiddenTurns = hidden }
    }

    package func startLoadingEarlier() {
        loadingEarlier = true
    }

    package func prepend(_ events: [ChatEvent], more: Bool) {
        let came = insertPage(events, at: 0)
        if findSection != nil {
            earlierAvailable = more
            loadingEarlier = false
            invalidateAll()
            rebuild()
            updateMarks()
            return
        }
        hasUnloaded = hasUnloaded && more
        if hiddenTurns == 0 { windowStart = nil }
        countHidden()
        earlierAvailable = more
        loadingEarlier = false
        let users = came.count { entries[$0].kind == .user }
        earlierMarks.removeLast(min(max(users, 0), earlierMarks.count))
        invalidateAll()
        rebuild()
        updateMarks()
    }

    @discardableResult
    private func insertPage(_ events: [ChatEvent], at cut: Int) -> Range<Int> {
        let later = Array(entries[cut...])
        staysUntil = Date().addingTimeInterval(Self.readInStays)
        let (running, latest, answered, dismissed) = (current, latestTurn, lastAnswerTurn, retryDismissed)
        let (mode, plan) = (permissionsMode, planOn)
        let worked = workedBefore
        let known = agentOrder.count
        entries.removeLast(later.count)
        position = Dictionary(uniqueKeysWithValues: entries.indices.map { (entries[$0].id, $0) })
        batching = true
        events.forEach(apply)
        restoreParked()
        endUnfinishedAgents(from: known)
        restoreLeftTurns()
        let came = cut..<entries.count
        for entry in later {
            position[entry.id] = entries.count
            entries.append(entry)
        }
        batching = false
        (current, latestTurn, lastAnswerTurn, retryDismissed) = (running, latest, answered, dismissed)
        (permissionsMode, planOn) = (mode, plan)
        let back = min(workedBefore - worked, leftWork)
        workedBefore -= back
        leftWork -= back
        for i in entries.indices where entries[i].startedAt == nil && (entries[i].kind == .thinking || entries[i].kind == .answer) {
            entries[i].done = true
        }
        return came
    }

    static func startsTurn(_ entry: Entry) -> Bool {
        entry.kind == .user && !entry.inTurn && !entry.text.hasPrefix("<")
    }

    package func unloadPoint(opening: Bool = false) -> Entry? {
        guard !isOnScreen || opening else { return nil }
        guard !turnIsOpen, queued.isEmpty, pendingSendSince == nil, compactingSince == nil, !loadingEarlier, pendingMessage == nil,
            Date() >= staysUntil,
            pendingApprovals.isEmpty, continuation == nil, !selection.hasSelection, readerAtEnd?() ?? savedScroll?.atEnd ?? true
        else { return nil }
        if findSection != nil { dropSection() }
        var start = entries.count
        var kept = 0
        while start > 0, kept < Self.keptTurns {
            start -= 1
            if Self.startsTurn(entries[start]) { kept += 1 }
        }
        guard kept == Self.keptTurns, start > 0 else { return nil }
        let limit = min(start, firstUnreadable(before: start), isOnScreen ? windowStartIndex : start)
        var cut = limit
        while cut > 0 {
            if Self.startsTurn(entries[cut]), entries[cut].source != nil,
                entries[cut - 1].turn == nil || cut + 1 == entries.count || entries[cut - 1].turn != entries[cut + 1].turn
            {
                break
            }
            cut -= 1
        }
        guard cut > 0, entries[..<cut].contains(where: Self.startsTurn) else { return nil }
        return entries[cut]
    }

    private func firstUnreadable(before end: Int) -> Int {
        var first = end
        for id in agentOrder where agent(id)?.status == .running || (agent(id)?.waiting ?? 0) > 0 {
            if let card = cardIndex(id) { first = min(first, card) }
        }
        for id in refusedTurns where turnFirst[id] == nil {
            first = min(first, turns[id]?.after.flatMap { position[$0] } ?? 0)
        }
        for i in 0..<first {
            let entry = entries[i]
            if entry.local || (entry.kind == .user && entry.source == nil) || (entry.kind == .tool && !entry.done) { return i }
            guard let turn = entry.turn.flatMap({ turns[$0] }) else { continue }
            switch turn.outcome {
            case .completed, .interrupted: break
            case .failed, .authFailed, .slept: return i
            }
        }
        return first
    }

    package func unload(before id: UUID, earlier marks: [EarlierMessage]) {
        guard let cut = position[id], cut > 0 else { return }
        removeHead(cut)
        hasUnloaded = true
        earlierAvailable = true
        earlierMarks = marks
        countHidden()
        invalidateAll()
        rebuild()
        updateMarks()
        savedScroll?.atEnd = true
        if !isOnScreen { leftUnseen = true }
        unloads &+= 1
    }

    private func removeHead(_ cut: Int) {
        let gone = entries[..<cut]
        let goneIDs = Set(gone.map(\.id))
        var message: String?
        var left: Set<String> = []
        var goneAgents: Set<String> = []
        for entry in gone {
            if entry.kind == .peer || Self.startsTurn(entry) { message = entry.source }
            if let agent = entry.agent { park(agent, gone: &goneAgents) }
            guard let id = entry.turn, left.insert(id).inserted, let turn = turns[id] else { continue }
            let facts = LeftTurn(
                duration: turn.duration, outcome: turn.outcome, denied: turn.denied, open: turn.open, touched: turn.touched,
                startMode: turn.startMode, endMode: turn.endMode)
            leftTurns[id] = facts
            if let message { leftTurns[message] = facts }
            leftWork += turn.duration ?? 0
        }
        for id in left {
            turns[id] = nil
            turnFirst[id] = nil
        }
        entries.removeFirst(cut)
        for id in goneIDs { chipsByEntry[id] = nil }
        position = Dictionary(uniqueKeysWithValues: entries.indices.map { (entries[$0].id, $0) })
        tools = tools.filter { !goneIDs.contains($0.value) }
        blocks = blocks.filter { block in
            !goneIDs.contains(block.value) && !goneAgents.contains { block.key.hasPrefix($0 + "/") }
        }
        laneTools = laneTools.filter { !goneAgents.contains($0.value.agent) }
        openKeys = openKeys.filter { key in
            let id = key.hasPrefix("explored-") ? key.dropFirst("explored-".count) : Substring(key)
            return UUID(uuidString: String(id.prefix(36))).map { !goneIDs.contains($0) } ?? true
        }
        if let start = windowStart, position[start] == nil { windowStart = nil }
    }

    private func park(_ info: AgentInfo, gone: inout Set<String>) {
        parkedAgents[info.id] = info
        agentCards[info.id] = nil
        guard !keptLanes.contains(info.id) else { return }
        for child in lanes[info.id] ?? [] {
            if let agent = child.agent {
                park(agent, gone: &gone)
                laneAgents[agent.id] = nil
            }
        }
        lanes[info.id] = nil
        loadedAgents.remove(info.id)
        gone.insert(info.id)
    }

    private func restoreParked() {
        guard !parkedAgents.isEmpty else { return }
        for i in entries.indices {
            if let id = entries[i].agent?.id, let info = parkedAgents.removeValue(forKey: id) { entries[i].agent = info }
        }
    }

    private func restoreLeftTurns() {
        guard !leftTurns.isEmpty else { return }
        var message: String?
        var seen: Set<String> = []
        for entry in entries {
            if entry.kind == .peer || Self.startsTurn(entry) { message = entry.source }
            guard let id = entry.turn, seen.insert(id).inserted, turns[id] != nil else { continue }
            guard let facts = leftTurns.removeValue(forKey: id) ?? message.flatMap({ leftTurns[$0] }) else { continue }
            if let message { leftTurns[message] = nil }
            if let duration = facts.duration { turns[id]?.duration = duration }
            turns[id]?.outcome = facts.outcome
            turns[id]?.denied = facts.denied
            turns[id]?.open = facts.open
            turns[id]?.touched = facts.touched
            turns[id]?.startMode = facts.startMode
            turns[id]?.endMode = facts.endMode
        }
    }

    struct MessageMark: Equatable {
        enum Place: Equatable {
            case built(section: String)
            case held(UUID)
            case earlier(Int)
        }
        let place: Place
    }

    private func updateMarks() {
        let earlier = earlierMarks.indices.filter { !KoreReportWords.isKore(earlierMarks[$0].text) }.map { MessageMark(place: .earlier($0)) }
        let held = entries[..<windowStartIndex].filter { $0.kind == .user && !$0.text.hasPrefix("<") && $0.isTurnMessage }.map { MessageMark(place: .held($0.id)) }
        let built = sections.compactMap { section in
            section.header.map { $0.kind == .user && !$0.text.hasPrefix("<") && $0.isTurnMessage } == true ? MessageMark(place: .built(section: section.id)) : nil
        }
        var marks = earlier + held + built
        if let section = findSection, let gapAt = position[section.gap] {
            let own = entries[..<gapAt].count(where: Self.startsTurn)
            let shown = earlierMarks.indices.filter { !KoreReportWords.isKore(earlierMarks[$0].text) }
            let above = shown.filter { earlierMarks[$0].turns > section.turns + own }.map { MessageMark(place: .earlier($0)) }
            let gap = shown.filter { earlierMarks[$0].turns <= section.turns }.map { MessageMark(place: .earlier($0)) }
            let split = sections.firstIndex { ($0.header.flatMap { position[$0.id] } ?? 0) > gapAt } ?? sections.count
            let mine = built.filter { mark in
                guard case .built(section: let id) = mark.place, let at = sections.firstIndex(where: { $0.id == id }) else { return false }
                return at < split
            }
            marks = above + mine + gap + built.dropFirst(mine.count)
        }
        if marks != messageMarks { messageMarks = marks }
    }

    package func earlierMessages(_ messages: [EarlierMessage]) {
        guard messages != earlierMarks else { return }
        earlierMarks = messages
        updateMarks()
    }

    func goToMessage(saying query: String, until: Date = Date().addingTimeInterval(8)) {
        pendingMessage = (query, until)
        staysUntil = until
    }

    func message(saying query: String) -> UUID? {
        guard let hit = entries.lastIndex(where: {
            ($0.kind == .user || $0.kind == .answer) && $0.isTurnMessage && $0.text.range(of: query, options: .caseInsensitive) != nil
        }) else { return nil }
        return entries[...hit].last { ($0.kind == .user || $0.kind == .peer) && $0.isTurnMessage }?.id
    }

    func show(from entry: UUID) {
        guard let at = position[entry], at < windowStartIndex else { return }
        windowStart = entry
        countHidden()
        invalidateAll()
        rebuild()
    }

    func showAll() {
        guard windowStart != nil else { return }
        windowStart = nil
        countHidden()
        invalidateAll()
        rebuild()
    }

    var firstUserMessage: UUID? { entries.first { $0.kind == .user }?.id }

    func messagePreview(_ section: String) -> (message: String, answer: String?, sender: MessageSender?)? {
        guard let id = UUID(uuidString: String(section.dropFirst(2))), let at = position[id] else { return nil }
        var answer: String?
        for entry in entries[(at + 1)...] {
            if entry.kind == .user && !entry.inTurn && entry.isTurnMessage { break }
            if entry.kind == .answer, !entry.text.isEmpty { answer = entry.text }
        }
        let message = entries[at]
        let sender = message.sentBy == .chat ? message.sender : nil
        return (MessageSender.shownText(message.text, sender: sender), answer, sender)
    }

    package func earlierHistory(_ available: Bool) {
        earlierAvailable = available
    }

    struct FindSection: Equatable {
        let page: String
        var top: String?
        let gap: UUID
        var turns: Int
        var pages: Set<String>
    }

    private(set) var findSection: FindSection?

    func findSectionGap(_ turns: Int) {
        guard let section = findSection, section.turns != turns else { return }
        findSection?.turns = turns
        setGapText()
    }

    static let gapSource = "kore-find-gap"

    @ObservationIgnored var findHistory: ((_ before: String?, _ turns: Int) async -> HistoryPage?)?
    @ObservationIgnored var findHeldFrom: ((String) -> Void)?
    @ObservationIgnored var findHold: (() -> Void)?
    @ObservationIgnored var findReaderInputs: (() -> Int)?

    var findHistoryBase: String? {
        guard earlierAvailable || hasUnloaded || findSection != nil else { return nil }
        let held = findSection.flatMap { position[$0.gap] }.map { $0 + 1 } ?? 0
        return "\(held < entries.count ? entries[held].id.uuidString : "end")-\(unloads)"
    }

    var findGapIndex: Int? { findSection.flatMap { position[$0.gap] } }

    func loadFindPage(_ place: HistoryPlace) async -> Set<UUID>? {
        guard let read = findHistory, !loadingEarlier else { return nil }
        let base = findHistoryBase
        loadingEarlier = true
        let page = await read(place.before, FindHistory.pageTurns)
        loadingEarlier = false
        guard let page, findHistoryBase == base else { return nil }
        findHold?()
        if place.before == nil { return fillGap(page) }
        guard let before = place.before else { return nil }
        return showSection(page, before: before, gap: place.gap)
    }

    @discardableResult
    func fillGap(_ page: HistoryPage) -> Set<UUID> {
        guard let section = findSection, let at = position[section.gap] else {
            let came = insertPage(page.events, at: 0)
            let ids = Set(entries[came].map(\.id))
            if let earlier = page.earlier { findHeldFrom?(earlier) }
            hasUnloaded = hasUnloaded && page.earlier != nil
            if hiddenTurns == 0 { windowStart = nil }
            countHidden()
            earlierAvailable = page.earlier != nil
            let users = came.count { entries[$0].kind == .user }
            earlierMarks.removeLast(min(users, earlierMarks.count))
            invalidateAll()
            rebuild()
            updateMarks()
            return ids
        }
        let came = insertPage(page.events, at: at + 1)
        let ids = Set(entries[came].map(\.id))
        let turns = came.count { Self.startsTurn(entries[$0]) }
        if page.earlier == nil || page.earlier == section.page {
            let gap = position[section.gap] ?? at
            entries.remove(at: gap)
            position = Dictionary(uniqueKeysWithValues: entries.indices.map { (entries[$0].id, $0) })
            findSection = nil
            if let top = section.top { findHeldFrom?(top) }
            hasUnloaded = section.top != nil
            earlierAvailable = section.top != nil
        } else {
            if let earlier = page.earlier { findHeldFrom?(earlier) }
            findSection?.turns = max(section.turns - turns, 0)
            earlierMarks = earlierMarks.compactMap { $0.turns > turns ? EarlierMessage(text: $0.text, turns: $0.turns - turns) : nil }
            setGapText()
        }
        countHidden()
        invalidateAll()
        rebuild()
        updateMarks()
        return ids
    }

    private func showSection(_ page: HistoryPage, before: String, gap turns: Int) -> Set<UUID> {
        dropSection()
        let came = insertPage(page.events, at: 0)
        let ids = Set(entries[came].map(\.id))
        var row = Entry(kind: .divider, text: "", done: true)
        row.source = Self.gapSource
        row.local = true
        log.insert(row, at: came.upperBound)
        findSection = FindSection(page: before, top: page.earlier, gap: row.id, turns: turns, pages: [before])
        setGapText()
        earlierAvailable = page.earlier != nil
        windowStart = nil
        countHidden()
        invalidateAll()
        rebuild()
        updateMarks()
        return ids
    }

    private func setGapText() {
        guard let section = findSection, let at = position[section.gap] else { return }
        entries[at].text = section.turns == 1 ? "1 turn not loaded" : "\(section.turns) turns not loaded"
        changed(at: at)
    }

    func dropSection() {
        guard let section = findSection, let at = position[section.gap] else { return }
        removeHead(at + 1)
        findSection = nil
        hasUnloaded = true
        earlierAvailable = true
        countHidden()
        invalidateAll()
        rebuild()
        updateMarks()
    }

    func loadGap() async {
        guard findSection != nil, let read = findHistory, !loadingEarlier else { return }
        let base = findHistoryBase
        loadingEarlier = true
        let page = await read(nil, FindHistory.pageTurns)
        loadingEarlier = false
        guard let page, findHistoryBase == base else { return }
        fillGap(page)
    }

    func loadAboveSection() async {
        guard let section = findSection, let top = section.top, let read = findHistory, !loadingEarlier else { return }
        startLoadingEarlier()
        let page = await read(top, FindHistory.pageTurns)
        guard findSection?.page == section.page else {
            loadingEarlier = false
            return
        }
        findSection?.top = page?.earlier
        findSection?.pages.insert(top)
        prepend(page?.events ?? [], more: page?.earlier != nil)
    }

    func loadEarlier() {
        var users = 0
        var start: UUID?
        for i in entries[..<windowStartIndex].indices.reversed() where entries[i].kind == .user {
            users += 1
            start = entries[i].id
            if users == 20 { break }
        }
        windowStart = users == 20 ? start : nil
        countHidden()
        invalidateAll()
        rebuild()
    }

    private(set) var continuation: (turn: String, at: Date, sends: String?)?

    package func continues(turn: String?, at: Date?, sends: String? = nil) {
        let old = continuation?.turn
        continuation = turn.flatMap { turn in at.map { (turn, $0, sends) } }
        if let old { changed(turn: old) }
        if let turn, turn != old { changed(turn: turn) }
    }

    var lastTurnFailed: String? {
        _ = tail
        if let last = entries.last, last.kind == .notice, last.isError { return last.text }
        guard let id = latestTurn, let turn = turns[id], turn.finished else { return nil }
        switch turn.outcome {
        case .failed(let message), .authFailed(let message): return message
        default: return nil
        }
    }

    func turnChanges() -> [String: FileTouch] { fileTouches }

    private static let writeTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]

    private func touchedFiles() -> [String: FileTouch] {
        guard let id = latestTurn, let turn = turns[id] else { return [:] }
        var touches: [String: FileTouch] = [:]
        func touch(_ path: String, added: Int, removed: Int, writing: Bool, agent: AgentInfo?) {
            let path = Self.resolved(path)
            var t = touches[path] ?? FileTouch(
                path: path, added: 0, removed: 0, turn: id, agentIndex: agent?.index, agentName: agent?.name,
                writing: false)
            t.added += added
            t.removed += removed
            t.writing = t.writing || writing
            touches[path] = t
        }
        func add(_ e: Entry, agent: AgentInfo?) {
            guard e.kind == .tool else { return }
            if e.changes.isEmpty {
                if !e.done, Self.writeTools.contains(e.toolName ?? ""), let path = e.path {
                    touch(path, added: 0, removed: 0, writing: true, agent: agent)
                }
            } else {
                for c in e.changes { touch(c.path, added: c.added, removed: c.removed, writing: !e.done, agent: agent) }
            }
        }
        var i = entries.count - 1
        while i >= 0, entries[i].turn != id { i -= 1 }
        var first = i
        while first >= 0, entries[first].turn == id { first -= 1 }
        for e in entries[(first + 1)..<(i + 1)] where e.turn == id {
            add(e, agent: nil)
            if let info = e.agent { (lanes[info.id] ?? []).forEach { add($0, agent: info) } }
        }
        for c in turn.changes {
            let path = Self.resolved(c.path)
            var t = touches[path] ?? FileTouch(
                path: path, added: 0, removed: 0, turn: id, agentIndex: nil, agentName: nil, writing: false)
            t.added = c.added
            t.removed = c.removed
            touches[path] = t
        }
        return touches
    }

    // FSEvents reports paths with symlinks resolved (/tmp -> /private/tmp); match it.
    private static func resolved(_ path: String) -> String {
        if let known = realPaths[path] { return known }
        let resolved: String
        if let real = realpath(path, nil) {
            resolved = String(cString: real)
            free(real)
        } else {
            return (path as NSString).standardizingPath
        }
        realPaths[path] = resolved
        return resolved
    }

    private static var realPaths: [String: String] = [:]

    func agentTree() -> (running: [AgentNode], done: [AgentNode], stopped: [AgentNode]) {
        var seen: Set<String> = []
        let infos = agentOrder.compactMap(agent).filter { seen.insert($0.id).inserted }
        let byId = Dictionary(infos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        enum Group { case running, done, stopped }
        func group(_ info: AgentInfo) -> Group {
            switch info.status {
            case .running, .failed: .running
            case .stopped: .stopped
            case .finished: .done
            }
        }
        var behind: Set<String> = []
        var up: [String: String] = [:]
        for info in infos {
            let own = group(info)
            var parent = info.parent.flatMap { byId[$0] == nil ? nil : $0 }
            if info.background || parent.map(behind.contains) == true { behind.insert(info.id) }
            var steps = 0
            while let p = parent, let above = byId[p], group(above) != own, steps < infos.count {
                parent = above.parent.flatMap { byId[$0] == nil ? nil : $0 }
                steps += 1
            }
            up[info.id] = parent.flatMap { byId[$0].map(group) == own ? $0 : nil } ?? ""
        }
        func walk(_ own: Group, newestFirst: Bool) -> [AgentNode] {
            Self.walk(infos.filter { group($0) == own }, newestFirst: newestFirst, behind: behind) { up[$0.id] ?? "" }
        }
        return (walk(.running, newestFirst: false), walk(.done, newestFirst: true), walk(.stopped, newestFirst: true))
    }

    private static func walk(
        _ infos: [AgentInfo], newestFirst: Bool, behind: Set<String>, parent: (AgentInfo) -> String
    ) -> [AgentNode] {
        let children = Dictionary(grouping: infos, by: parent)
        var nodes: [AgentNode] = []
        nodes.reserveCapacity(infos.count)
        func walk(_ parent: String, depth: Int, rails: [Bool]) {
            var kids = children[parent] ?? []
            if parent.isEmpty, newestFirst { kids.reverse() }
            for (i, info) in kids.enumerated() {
                let last = i == kids.count - 1
                nodes.append(AgentNode(info: info, depth: depth, isLast: last, rails: rails, background: behind.contains(info.id)))
                walk(info.id, depth: depth + 1, rails: rails + [!last])
            }
        }
        walk("", depth: 0, rails: [])
        return nodes
    }

    func agentItems(_ id: String) -> [Item] {
        let rows = (lanes[id] ?? []).map(row)
        let dots = rows.map { Self.dot($0) ?? .plain }
        return rows.indices.map { i in
            Item(row: rows[i], dot: dots[i], above: i > 0, below: i + 1 < rows.count, id: rows[i].id)
        }
    }

    private func summarizeAgents() -> AgentSummary {
        guard !agentOrder.isEmpty else { return AgentSummary() }
        let infos = agentOrder.compactMap(agent)
        let refs = infos.map {
            AgentRef(id: $0.id, index: $0.index, name: $0.name, status: $0.status, background: $0.background)
        }
        let working = refs.filter { $0.status != .stopped }
        return AgentSummary(
            count: working.count, stopped: refs.count - working.count, running: refs.filter { $0.status == .running },
            waiting: infos.contains { $0.waiting > 0 }, first: Self.distinctShapes(working.isEmpty ? refs : working),
            failed: infos.filter { $0.status == .failed }.map(\.id))
    }

    package func replaceLane(of id: String, with events: [ChatEvent]) {
        loadedAgents.insert(id)
        lanes[id] = []
        for (tool, ref) in laneTools where ref.agent == id { laneTools[tool] = nil }
        loadingHistory = true
        batch { events.forEach(apply) }
        loadingHistory = false
        guard !parkedAgents.isEmpty, var lane = lanes[id] else { return }
        for i in lane.indices {
            if let child = lane[i].agent?.id, let info = parkedAgents.removeValue(forKey: child) { lane[i].agent = info }
        }
        lanes[id] = lane
    }

    func toggle(agent id: String) {
        if let card = agentCards[id] ?? laneAgents[id]?.entry { toggle(card.uuidString) }
    }

    static func distinctResult(_ info: AgentInfo, lane: [Entry]) -> String? {
        guard let result = info.result?.trimmingCharacters(in: .whitespacesAndNewlines), !result.isEmpty else { return nil }
        let last = lane.last { $0.kind == .answer }?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return last == result ? nil : result
    }

    var sentMessages: [String] {
        ((hasUnloaded ? earlierMarks.map(\.text).filter { !KoreReportWords.isKore($0) } : [])
            + entries.lazy.filter { $0.kind == .user && $0.isOwners }.map(\.text) + queued.filter { $0.entry.isOwners }.map(\.entry.text))
            .filter { !$0.allSatisfy(\.isWhitespace) }
    }

    func toggle(turn id: String) {
        guard var turn = turns[id] else { return }
        turn.open = !Self.isOpen(turn)
        turn.touched = true
        turns[id] = turn
        mark(turnIndex(id))
        rebuild()
    }

    func toggle(_ key: String) {
        if openKeys.remove(key) == nil { openKeys.insert(key) }
        let id = key.hasPrefix("explored-") ? key.dropFirst("explored-".count) : Substring(key)
        mark(UUID(uuidString: String(id.prefix(36))).flatMap { position[$0] })
        rebuild()
    }

    private static func isOpen(_ turn: Turn) -> Bool {
        turn.touched ? turn.open : !turn.finished && turn.answerFrom == nil
    }

    package func rebuild() {
        let signpost = RebuildStats.signposter.beginInterval("TranscriptRebuild")
        let began = DispatchTime.now().uptimeNanoseconds
        var built = false
        defer {
            RebuildStats.signposter.endInterval("TranscriptRebuild", signpost)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
            RebuildStats.shared.record(ms)
            if built, RebuildCount.on { RebuildCount.add(hidden: hidden, ms: ms) }
            if built, let find = findIfMade, find.isOpen { find.contentChanged() }
        }
        let start = windowStartIndex
        let whole = sectionStarts.first != start
        guard whole || dirtyFrom != nil else { return }
        built = true
        let from = whole ? start : max(dirtyFrom ?? entries.count, start)
        dirtyFrom = nil
        let last = sectionStarts.lastIndex { $0 <= from } ?? 0
        let kept = whole || sectionStarts.isEmpty ? 0 : (sectionStarts.firstIndex(of: sectionStarts[last]) ?? last)
        let begin = whole ? start : sectionStarts[kept]

        let rows = rows(from: begin)
        publish(summarizeAgents())
        if touchesDirty {
            touchesDirty = false
            let touches = touchedFiles()
            if touches != fileTouches { fileTouches = touches }
        }
        let old = Dictionary(sections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var models = Array(sections.prefix(kept))
        var starts = Array(sectionStarts.prefix(kept))
        var changed = false
        for section in Self.sections(rows, open: openKeys, actions: answerActions, running: runningMessage, first: firstMessage) {
            if let model = old[section.id] {
                if model.update(section) { changed = true }
                models.append(model)
            } else {
                models.append(SectionModel(section))
            }
            starts.append(section.turn.flatMap { position[$0] } ?? begin)
        }
        sectionStarts = starts
        if models.count != sections.count || zip(models, sections).contains(where: { $0 !== $1 }) {
            sections = models
            changed = true
            updateMarks()
        }
        if changed { tail &+= 1 }
        if whole { prepareAnswers() }
    }

    private func prepareAnswers() {
        var replies: [(key: String, text: String)] = []
        for section in sections.reversed() {
            for item in section.items.reversed() {
                if case .entry(let e) = item.row, e.kind == .answer, e.done { replies.append((e.id.uuidString, e.text)) }
            }
        }
        MarkdownCache.shared.prepare(replies)
    }

    private func rows(from begin: Int) -> [Row] {
        var rows: [Row] = []
        answerActions = [:]
        var refused: [UUID?: [Turn]] = [:]
        for id in refusedTurns { if let turn = turns[id], turnFirst[id] == nil { refused[turn.after, default: []].append(turn) } }
        func refusedAfter(_ entry: UUID?) {
            for turn in refused[entry] ?? [] { finish(turn, folded: false, into: &rows) }
        }
        if begin == 0 { refusedAfter(nil) }
        var i = begin
        while i < entries.count {
            guard let turnID = entries[i].turn, let turn = turns[turnID] else {
                if let row = visibleRow(entries[i]) { rows.append(row) }
                if !refused.isEmpty { refusedAfter(entries[i].id) }
                i += 1
                continue
            }
            var end = i
            while end < entries.count, entries[end].turn == turnID { end += 1 }
            layout(turn, entries[i..<end], into: &rows)
            if !refused.isEmpty { refusedAfter(entries[end - 1].id) }
            i = end
        }
        if let since = compactingSince, !turnShowsSpinner {
            rows.append(.spinner(turn: Self.compactionRow, since: since, claude: providerName == "Claude", word: "Compacting"))
        }
        if let since = pendingSendSince, compactingSince == nil, (!turnIsOpen || current != liveTurn), pendingApprovals.isEmpty {
            rows.append(.spinner(turn: "pending-send", since: since, claude: providerName == "Claude",
                                 word: connection.word ?? "Sending", connection: connection))
        }
        if compactingSince == nil, !turnShowsSpinner, turnIsOpen, (connection.stuck || current == liveTurn),
            pendingSendSince == nil, pendingApprovals.isEmpty,
            let current, let turn = turns[current]
        {
            rows.append(
                .spinner(turn: current, since: liveSendSince ?? turn.startedAt, claude: providerName == "Claude", word: connection.word, connection: connection))
        }
        rows.append(contentsOf: queued.map { .queued($0.entry) })
        return rows
    }

    private var runningMessage: UUID? {
        turnIsOpen ? entries.last(where: { (($0.kind == .user && !$0.inTurn) || $0.kind == .peer) && $0.isTurnMessage })?.id : nil
    }

    func sectionsFromScratch() -> [Section] {
        let kept = answerActions
        defer { answerActions = kept }
        let rows = rows(from: windowStartIndex)
        return Self.sections(rows, open: openKeys, actions: answerActions, running: runningMessage, first: firstMessage)
    }

    package func drawNow() { rebuild() }

    package func invalidateAll() {
        sectionStarts = []
        if LinkTaps.on {
            linkDirtyFrom = 0
            LinkTaps.dirty?()
        }
        touchesDirty = true
    }

    private static func sections(
        _ rows: [Row], open: Set<String>, actions: [String: MessageActions] = [:], running: UUID? = nil, first: UUID? = nil
    ) -> [Section] {
        var sections: [Section] = []
        var header: Entry?
        var id = "start"
        var run: [Row] = []
        func flush() {
            guard header != nil || !run.isEmpty else { return }
            let dots = run.map(dot)
            var seen: [String: Int] = [:]
            let items = run.indices.map { i in
                let id = run[i].id
                let rowActions: MessageActions? =
                    if case .message(let e, _, _) = run[i] {
                        MessageActions(always: false, canFork: e.id != running && e.isTurnMessage, canRollBack: e.id != first && !e.inTurn && e.isTurnMessage)
                    }
                    else { actions[id] }
                return Item(
                    row: run[i], dot: dots[i],
                    above: dots[i] != nil && i > 0 && dots[i - 1] != nil,
                    below: dots[i] != nil && i + 1 < dots.count && dots[i + 1] != nil,
                    id: Self.unique(id, &seen), actions: rowActions)
            }
            let headerOpen = header.map { $0.kind == .user || open.contains($0.id.uuidString) } ?? false
            var (partID, partHeader, partOpen, from) = (id, header, headerOpen, 0)
            for (i, item) in items.enumerated() {
                guard case .entry(let e) = item.row, e.kind == .user, e.inTurn, i > from else { continue }
                sections.append(Section(id: partID, header: partHeader, headerOpen: partOpen, items: Array(items[from..<i]), turn: header?.id))
                (partID, partHeader, partOpen, from) = ("s-" + e.id.uuidString, e, true, i)
            }
            sections.append(Section(id: partID, header: partHeader, headerOpen: partOpen, items: Array(items[from...]), turn: header?.id))
        }
        for row in rows {
            if case .entry(let e) = row, (e.kind == .user && !e.inTurn) || e.kind == .peer, e.isTurnMessage {
                flush()
                header = e
                id = "s-" + e.id.uuidString
                let opened = e.kind == .user || open.contains(e.id.uuidString)
                run = [.message(e, open: opened, expanded: open.contains(MessageHeader.expandKey(e)))]
            } else {
                run.append(row)
            }
        }
        flush()
        return sections
    }

    private static func unique(_ id: String, _ seen: inout [String: Int]) -> String {
        let n = seen[id, default: 0] + 1
        seen[id] = n
        return n == 1 ? id : "\(id)/\(n)"
    }

    static func dot(_ row: Row) -> TimelineDot? {
        func state(_ e: Entry) -> TimelineDot { !e.done ? .running : e.stopped ? .plain : e.isError ? .failure : .success }
        switch row {
        case .entry(let e):
            switch e.kind {
            case .answer, .plan: return .plain
            case .notice: return e.isReportRow ? .sender("") : e.isError ? .failure : e.warning ? .warning : .plain
            case .mode: return e.modeLead == nil ? nil : e.mode.map { .mode($0) }
            default: return nil
            }
        case .thinking: return .plain
        case .fold(let f):
            if f.live { return .running }
            switch f.outcome {
            case .failed: return .failure
            case .interrupted: return .warning
            case nil: return f.failed ? .failure : .plain
            }
        case .explored(let calls, _):
            if calls.contains(where: { !$0.done }) { return .running }
            return calls.contains(where: \.isError) ? .failure : .success
        case .spinner, .message, .summary, .queued: return nil
        case .rule: return TimelineDot.none
        case .outcome(_, let text, let continues, _, _, _): return text == "Interrupted" || continues != nil ? .warning : .failure
        case .signIn: return .failure
        case .slept: return .warning
        case .changes: return .plain
        case .tool(let e, _): return state(e)
        case .file(let e, _, _): return state(e)
        case .agent(let e, _, _):
            return e.agent.map {
                .agent(index: $0.index, name: $0.name, status: $0.status, waiting: $0.waiting > 0, background: $0.background)
            }
        }
    }

    private func layout(_ turn: Turn, _ group: ArraySlice<Entry>, into rows: inout [Row]) {
        if turn.finished, turn.outcome != .completed, answerStart(turn, group) != nil,
            !group.contains(where: { $0.kind == .answer }),
            let kept = group.lastIndex(where: { $0.kind == .tool || $0.kind == .agent })
        {
            var reordered = Array(group)
            let call = reordered.remove(at: kept - group.startIndex)
            reordered.append(call)
            layout(turn, reordered[...], keepingLast: true, into: &rows)
            return
        }
        layout(turn, group, keepingLast: false, into: &rows)
    }

    private func layout(_ turn: Turn, _ group: ArraySlice<Entry>, keepingLast: Bool, into rows: inout [Row]) {
        let split = keepingLast ? group.endIndex - 1 : answerStart(turn, group)
        let work = split.map { group[group.startIndex..<$0] } ?? group
        let foldable = work.filter { !Self.pinned($0) }
        let live = !turn.finished && split == nil
        let folds = live ? foldable.contains(where: Self.isWork) : split != nil && (!foldable.isEmpty || keepingLast)
        guard folds else {
            let answer = grouped(group)
            tagAnswer(turn, answer)
            rows.append(contentsOf: answer)
            finish(turn, folded: false, into: &rows)
            return
        }
        let prompts = work.prefix { $0.kind == .peer || $0.kind == .user }
        rows.append(contentsOf: prompts.compactMap(visibleRow))
        let tools = group.filter { $0.kind == .tool || $0.kind == .agent }
        let failed = tools.filter { $0.isError || $0.agent?.status == .failed }.count
        let label: String
        if live {
            label = liveLabel(turn, group)
            turns[turn.id]?.liveLabel = label
        } else {
            let worked = turn.finished ? turn.duration : turn.workEnded.map { $0.timeIntervalSince(turn.startedAt) }
            label = WorkedFor.label(duration: worked, items: foldable.count)
        }
        let open = Self.isOpen(turn)
        let now = turn.finished ? turn.endMode.flatMap { $0 != turn.startMode ? option($0).map(ModeMark.init) : nil } : nil
        rows.append(.fold(Fold(
            turn: turn.id, label: label, outcome: foldOutcome(turn), denied: turn.denied, open: open, live: live,
            count: live && !tools.isEmpty ? Self.count(tools.count, failed: failed) : nil, failed: failed > 0, now: now)))
        let rest = work.dropFirst(prompts.count)
        rows.append(contentsOf: open ? grouped(rest) : rest.filter {
            Self.pinned($0) || (turn.finished && $0.kind == .answer)
        }.compactMap(visibleRow))
        if let split {
            rows.append(.rule(turn: turn.id))
            let answer = grouped(group[split...])
            if !keepingLast { tagAnswer(turn, answer) }
            rows.append(contentsOf: answer)
        }
        finish(turn, folded: split != nil, into: &rows)
    }

    private func tagAnswer(_ turn: Turn, _ rows: [Row]) {
        guard turn.finished else { return }
        for row in rows.reversed() {
            if case .entry(let e) = row, e.kind == .answer, e.done {
                answerActions[row.id] = MessageActions(always: turn.id == lastAnswerTurn, canFork: true, canRollBack: turn.id != lastAnswerTurn)
                return
            }
        }
    }

    private func finish(_ turn: Turn, folded: Bool, into rows: inout [Row]) {
        if turn.finished {
            trailer(turn, folded: folded, into: &rows)
        } else if turn.id == current, pendingApprovals.isEmpty, pendingSendSince == nil || turn.id == liveTurn {
            rows.append(
                .spinner(
                    turn: turn.id, since: turn.id == liveTurn ? liveSendSince ?? turn.startedAt : turn.startedAt, claude: providerName == "Claude",
                    word: compactingSince != nil ? "Compacting" : connection.word, connection: compactingSince != nil ? .ok : connection))
        }
    }

    private func liveLabel(_ turn: Turn, _ group: ArraySlice<Entry>) -> String {
        if !pendingApprovals.isEmpty {
            return pendingApprovals.values.contains(true) ? "Waiting for your answer…" : "Waiting for permission…"
        }
        if let running = group.last(where: { ($0.kind == .tool && !$0.done) || $0.agent?.status == .running }) {
            let name = running.kind == .agent ? "Agent" : running.toolName == "Run" ? "command" : running.toolName ?? "tool"
            return "Running \(name)…"
        }
        if let last = group.last, last.kind == .thinking, !last.done { return "Thinking…" }
        return turn.liveLabel ?? "Thinking…"
    }

    private static func count(_ calls: Int, failed: Int) -> String {
        let text = calls == 1 ? "1 tool call" : "\(calls) tool calls"
        return failed > 0 ? "\(text) · \(failed) failed" : text
    }

    private func grouped(_ run: some Collection<Entry>) -> [Row] {
        let run = Array(run)
        var rows: [Row] = []
        var i = 0
        while i < run.count {
            var end = i
            while end < run.count, run[end].kind == .tool, run[end].readOnly, run[end].changes.isEmpty { end += 1 }
            if end - i >= 2 {
                let calls = Array(run[i..<end])
                let open = openKeys.contains("explored-\(calls[0].id.uuidString)")
                rows.append(.explored(calls, open: open))
                if open { rows.append(contentsOf: calls.map(row)) }
                i = end
            } else {
                if let row = visibleRow(run[i]) { rows.append(row) }
                i += 1
            }
        }
        return rows
    }

    private func visibleRow(_ entry: Entry) -> Row? {
        guard entry.kind == .answer, !entry.done else { return row(entry) }
        guard let blank = entry.text.range(of: "\n\n", options: .backwards) else { return nil }
        var settled = entry
        settled.text = String(entry.text[..<blank.upperBound])
        return .entry(settled)
    }

    private func trailer(_ turn: Turn, folded: Bool, into rows: inout [Row]) {
        let retry = retryableTurn == turn.id
        switch turn.outcome {
        case .completed: break
        case .interrupted: if !folded || retry { rows.append(.outcome(turn: turn.id, text: "Interrupted", retry: retry)) }
        case .failed(let message):
            let continues = continuation.flatMap { $0.turn == turn.id ? $0 : nil }
            rows.append(.outcome(
                turn: turn.id, text: message, continues: continues?.at, sends: continues?.sends, retry: retry,
                refusal: retry ? turn.refusal : nil))
        case .authFailed(let said): rows.append(.signIn(turn: turn.id, said: said))
        case .slept(let said): rows.append(.slept(turn: turn.id, said: said))
        }
        if !turn.changes.isEmpty {
            rows.append(.changes(
                turn: turn.id, files: turn.changes.count, added: turn.changes.reduce(0) { $0 + $1.added },
                removed: turn.changes.reduce(0) { $0 + $1.removed }))
        }
    }

    private func foldOutcome(_ turn: Turn) -> WorkedFor.Outcome? {
        switch turn.outcome {
        case .completed: nil
        case .interrupted, .slept: .interrupted
        case .failed, .authFailed: .failed
        }
    }

    private func answerStart(_ turn: Turn, _ group: ArraySlice<Entry>) -> Int? {
        if let from = turn.answerFrom, let i = group.firstIndex(where: { $0.id == from }) { return i }
        guard turn.finished else { return nil }
        guard let lastWork = group.lastIndex(where: Self.isWork) else { return nil }
        let after = group.index(after: lastWork)
        if after < group.endIndex, group[after...].contains(where: { $0.kind == .answer }) { return after }
        return lastWork
    }

    private static func isWork(_ e: Entry) -> Bool {
        e.kind == .tool || e.kind == .thinking || e.kind == .agent
    }

    private static func pinned(_ e: Entry) -> Bool {
        e.kind == .plan || e.kind == .peer || e.kind == .user || (e.kind == .notice && (e.isError || e.isReportRow))
    }

    private func row(_ entry: Entry) -> Row {
        switch entry.kind {
        case .tool where !entry.changes.isEmpty:
            let key = entry.id.uuidString
            let files = entry.changes.count > 1
                ? Set(entry.changes.map(\.path).filter { openKeys.contains("\(key)/\($0)") }) : []
            return .file(entry, open: openKeys.contains(key), openFiles: files)
        case .agent:
            let open = openKeys.contains(entry.id.uuidString)
            let lane = lanes[entry.agent?.id ?? ""] ?? []
            let shown = open ? lane : (entry.agent?.status == .running ? Array(lane.suffix(1)) : [])
            return .agent(entry, lane: shown.map(row), open: open)
        case .tool:
            return .tool(entry, open: openKeys.contains(entry.id.uuidString))
        case .thinking:
            return .thinking(entry, open: openKeys.contains(entry.id.uuidString))
        case .summary:
            return .summary(entry, expanded: openKeys.contains(MessageHeader.expandKey(entry)))
        default:
            return .entry(entry)
        }
    }

    package func changed(at index: Int? = nil) {
        mark(index)
        guard !batching, !drawScheduled else { return }
        drawScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + (unseen ? Self.hiddenDrawInterval : Self.drawInterval)) { [weak self] in
            self?.drawChange()
        }
    }

    func drawChange() {
        drawScheduled = false
        if !unseen { rebuild() } else if coveredFront { drawCovered() } else { refreshSummary() }
    }

    private func refreshSummary() {
        publish(summarizeAgents())
        guard touchesDirty else { return }
        touchesDirty = false
        let touches = touchedFiles()
        if touches != fileTouches { fileTouches = touches }
    }

    package func mark(_ index: Int?) {
        let i = max(index ?? 0, 0)
        dirtyFrom = min(dirtyFrom ?? i, i)
        if LinkTaps.on {
            linkDirtyFrom = min(linkDirtyFrom ?? i, i)
            LinkTaps.dirty?()
        }
    }

    @ObservationIgnored package var linkDirtyFrom: Int?

    package func linkTurn(_ id: String) -> Turn? { turns[id] }

    package func announceFold(_ turn: String) {
        guard !batching, let t = turns[turn] else { return }
        let answer = t.answerFrom?.uuidString ?? "rule-\(turn)"
        foldSeq += 1
        folded = (turn, answer, foldSeq)
    }
}

extension StoryTranscript {
    package var sendFeedback: [String] {
        store.sections.flatMap(\.items).compactMap {
            if case .spinner(_, _, _, let word, _) = $0.row { word ?? "Working" } else { nil }
        }
    }
}

extension TranscriptStore: TranscriptLogView {}

@MainActor
package enum RebuildCount {
    package static var on = false
    package private(set) static var shown = 0
    package private(set) static var hidden = 0
    package private(set) static var shownMs = 0.0
    package private(set) static var hiddenMs = 0.0

    static func add(hidden: Bool, ms: Double) {
        if hidden { Self.hidden += 1; hiddenMs += ms } else { shown += 1; shownMs += ms }
    }

    package static func reset() { shown = 0; hidden = 0; shownMs = 0; hiddenMs = 0 }
}

extension TranscriptStore {
    func findSources() -> [FindSource] { Self.findSources(entries[...]) }

    static func findSources(_ entries: ArraySlice<Entry>) -> [FindSource] {
        var out: [FindSource] = []
        out.reserveCapacity(entries.count)
        for e in entries {
            let kind: FindSource.Kind
            switch e.kind {
            case .user, .peer:
                kind = .plain(TextPrefix.of(MessageSender.shownText(e.text, sender: e.sender), lines: .max, bytes: .max).text)
            case .answer:
                kind = .answer(e.text, done: e.done)
            case .plan:
                kind = .texts([FindText(path: [0], text: String(planMarkdown(e.text).characters))])
            case .notice where !e.isReportRow && !Chat.offeredRollback(e.text):
                kind = .plain(e.text)
            case .thinking, .summary:
                kind = .plain(e.text)
            case .tool where e.changes.isEmpty:
                kind = .tool(header: ToolItem.isShell(e) ? ToolItem.headerText(e) : nil, parts: ToolItem.parts(e).map(\.text))
            default:
                continue
            }
            var hasher = Hasher()
            hasher.combine(e.kind == .answer ? 1 : 0)
            hasher.combine(e.text.utf8.count)
            hasher.combine(e.done)
            hasher.combine(e.result?.utf8.count ?? -1)
            hasher.combine(e.input?.utf8.count ?? -1)
            hasher.combine(e.summary)
            hasher.combine(e.text.utf8.suffix(64).reduce(0) { $0 &* 31 &+ Int($1) })
            out.append(FindSource(entry: e.id, kind: kind, signature: hasher.finalize()))
        }
        return out
    }

    func findStart() -> TextPoint? {
        if let start = selection.selectionStart { return start }
        guard let visible = findVisible() else { return nil }
        return selection.hit(CGPoint(x: visible.minX, y: visible.minY + 1))
    }

    func findVisible() -> CGRect? {
        guard let responder = selection.responder, let scroll = findScrollView?() ?? responder.enclosingScrollView, responder.window != nil else { return nil }
        let clip = scroll.contentView
        let rect = responder.convert(clip.bounds, from: clip)
        let document = scroll.documentView?.frame.height ?? .infinity
        let top = clip.bounds.minY > 1 ? Layout.Find.topMargin : 0
        let bottom = clip.bounds.maxY < document - 1 ? Layout.Find.bottomMargin : 0
        return CGRect(x: rect.minX, y: rect.minY + top, width: rect.width, height: max(0, rect.height - top - bottom))
    }

    func revealForFind(_ id: UUID, path: [Int]) {
        guard let at = index(of: id) else { return }
        var opened = false
        if at < windowStartIndex {
            windowStart = entries[...at].last { $0.kind == .user }?.id
            if windowStart == entries.first?.id { windowStart = nil }
            countHidden()
            invalidateAll()
            opened = true
        }
        let e = entries[at]
        if let turnID = e.turn, var turn = turns[turnID], !Self.isOpen(turn), findRow(id) == nil {
            turn.open = true
            turn.touched = true
            turns[turnID] = turn
            mark(turnIndex(turnID))
            opened = true
        }
        if opened { rebuild() }
        var keys: [String] = []
        switch findRow(id)?.row {
        case .explored(let calls, false)?:
            if let first = calls.first { keys.append("explored-\(first.id.uuidString)") }
        default: break
        }
        switch e.kind {
        case .tool where path != [-1]: if !openKeys.contains(e.id.uuidString) { keys.append(e.id.uuidString) }
        case .thinking: if !openKeys.contains(e.id.uuidString) { keys.append(e.id.uuidString) }
        case .summary: if !openKeys.contains(MessageHeader.expandKey(e)) { keys.append(MessageHeader.expandKey(e)) }
        default: break
        }
        guard !keys.isEmpty else { return }
        for key in keys { openKeys.insert(key) }
        mark(at)
        rebuild()
    }

    func openMessageForFind(_ id: UUID) {
        guard let at = index(of: id) else { return }
        let key = MessageHeader.expandKey(entries[at])
        guard !openKeys.contains(key) else { return }
        openKeys.insert(key)
        mark(at)
        rebuild()
    }

    func findRow(_ id: UUID) -> Item? {
        var group: Item?
        for section in sections {
            for item in section.items {
                switch item.row {
                case .entry(let e), .tool(let e, _), .thinking(let e, _), .file(let e, _, _), .message(let e, _, _), .summary(let e, _):
                    if e.id == id { return item }
                case .explored(let calls, _):
                    if group == nil, calls.contains(where: { $0.id == id }) { group = item }
                default:
                    break
                }
            }
        }
        return group
    }
}
