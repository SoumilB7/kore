import AppKit
import KoreCore
import src

package struct StoryRow: Sendable, Equatable {
    package let kind: String
    package let tool: String?
    package let text: String
    package let result: String?
    package let done: Bool
    package let isError: Bool
    package let stopped: Bool
    package let inTurn: Bool
    package var sender: String?
}

package struct StoryReportChip: Sendable, Equatable {
    package let entry: UUID
    package let index: Int
    package let name: String
    package let short: String
    package let outcome: String?
    package let tone: String
    package let wake: Bool
    package let device: String?
    package let place: Int
    package let turn: String?
    package var id: StoryID { StoryID.Transcript.report(entry, index) }
}

extension Chat {
    package var storyReportChips: [StoryReportChip] {
        transcript.entries.enumerated().filter { $0.element.isReportRow }.flatMap { place, e in
            (e.sender?.chips ?? []).enumerated().map { i, r in
                StoryReportChip(
                    entry: e.id, index: i, name: r.name, short: r.short, outcome: r.outcome?.rawValue, tone: ReportChip.tone(r.outcome).rawValue,
                    wake: e.kind == .user, device: r.device, place: place, turn: e.turn)
            }
        }
    }

    package var storySenderTags: [(entry: UUID, name: String, shown: String, text: String, label: String)] {
        let viewer = (services as? BoxChatServices)?.connection.alias
        return transcript.entries.filter { $0.kind == .user && $0.sentBy == .chat }.map { e in
            (e.id, e.sender?.name ?? "", MessageSender.shownText(e.text, sender: e.sender), e.text, e.sender?.label(seenFrom: viewer) ?? "")
        }
    }

    package var storySentMessages: [String] { transcript.sentMessages }
    package var storyRailCount: Int { transcript.messageCount }
    package var storyHeaders: [UUID] {
        transcript.drawNow()
        return transcript.sections.compactMap { $0.header?.id }
    }

    package var storySummaryEntry: UUID? { transcript.entries.last { $0.kind == .summary }?.id }

    package var rows: [StoryRow] {
        transcript.entries.map { e in
            StoryRow(
                kind: e.kind == .answer ? "assistant" : "\(e.kind)", tool: e.toolName, text: e.text, result: e.result,
                done: e.done, isError: e.isError, stopped: e.stopped, inTurn: e.inTurn, sender: e.sentBy == .chat ? e.sender?.name : nil)
        }
    }

    package func storyChipShowsPicture(_ name: String, sent: Bool = false) -> Bool {
        let chips = sent ? transcript.entries.flatMap { transcript.chips($0) } : attachments
        return chips.contains { $0.name == name && $0.showsPicture }
    }

    package var storyTitle: String { title }
    package var isRunning: Bool { status.isRunning }
    package var storyConnection: String? { transcript.connectionWord }
    package var pendingApprovals: [Approval] { approvals.pending }
    package var mode: String { controls.mode }
    package var isCompacting: Bool { context.compacting }

    package func storyCompact() { compact() }
    package func storySetAutoCompact(_ point: Int?) { setAutoCompact(point) }

    package func storyAttach(_ urls: [URL]) { attach(urls) }
    package func storyDetachAll() { for a in attachments { removeAttachment(a.id) } }
    package var storyAttachmentNames: [String] { attachments.map(\.name) }
    package func storyType(_ text: String) { draft = text }
    package var storyComposerGrowth: CGFloat { transcript.composerGrowth }

    package func storySend(_ text: String) {
        draft = text
        send()
    }

    package func storyStop() { stop() }

    package func storyAnswer(_ approval: Approval, _ decision: Decision) { answer(approval, decision) }

    package func storySetMode(_ id: String) { setMode(id) }
    func storyOpenAccount() { openAccount() }
    package var storyPlanMode: Bool { controls.planMode }
    package var storyPlanning: Bool { controls.planning }
    package var storyForkOf: String? { fork?.from }

    package var isModelPickerOpen: Bool { picker.open == .model }
    package var isModePickerOpen: Bool { picker.open == .mode }
    package var storyModel: String? { controls.modelId }
    package var storyEffort: String? { controls.effort }
    package var storyModelIds: [String] { controls.models.map(\.id) }
    package var storyModelPill: String { [controls.modelLabel, controls.effortLabel].compactMap { $0 }.joined(separator: " · ") }
    package var storyModelRows: [String] {
        ModelFamily.group(controls.models).enumerated().map { row, family in
            let chips = family.members.enumerated().map { column, member in
                let label = member.version ?? member.model.name
                let lit = picker.lit == .chip(row: row, column: column) ? "*" : ""
                return lit + (member.model.id == controls.modelId ? "[\(label)]" : label)
            }
            return family.versionless ? chips[0] : family.name + ": " + chips.joined(separator: " ")
        }
    }
    package var storyEffortStops: [String] {
        let offered = controls.currentModel?.efforts ?? []
        let stops = controls.effortScale.map { level in
            !offered.contains(level) ? "(\(level))" : level == controls.effort ? "[\(level)]" : level
        }
        return (picker.lit == .effort ? ["*"] : []) + stops
    }
    package var storyFastMode: String? {
        guard controls.fastModeShown else { return nil }
        let lit = picker.lit == .fast ? "*" : ""
        return lit + (controls.fastUnavailable != nil ? "unavailable" : controls.fastPaused ? "paused" : controls.fastMode ? "on" : "off")
    }
    package var storyModePill: String { (provider.planToggle != nil ? controls.permissionsMode : controls.activeMode).label }
    package func storyModeTint(_ id: String) -> String? {
        guard let mode = (provider.modes + [provider.planToggle].compactMap { $0 }).first(where: { $0.id == id }) else { return nil }
        let rungs: [(Rung, String)] = [(.plan, "plan"), (.edits, "edits"), (.auto, "auto"), (.danger, "danger")]
        return mode.rung.map { rung in rungs.first { $0.0 == rung }?.1 ?? "other" } ?? "neutral"
    }
    package var storyModeRows: [String] {
        let modes = controls.availableModes
        var rows = modes.enumerated().map { index, mode in
            (picker.lit == .row(index) ? "*" : "") + (mode.id == controls.mode ? "✓ " : "") + mode.label
        }
        if let plan = provider.planToggle {
            rows.append((picker.lit == .row(modes.count) ? "*" : "") + plan.label + (controls.planMode ? ": on" : ": off"))
        }
        return rows
    }

    package func storySetPlanAllow(_ on: Bool) { setPlanAllow(on) }

    package var storyPlanAllow: String {
        let at = controls.availableModes.count + (provider.planToggle == nil ? 0 : 1)
        return (picker.lit == .row(at) ? "*" : "") + (controls.planAllow ? "on" : "off")
    }

    package var storyRemote: String? { controls.remote?.line(cli: provider.id) }

    package var storyCommands: [String] { controls.offered.map(\.name) }

    package var isAgentMapOpen: Bool { agentMap.isOpen }
    package var storyAgentCounts: (button: String, header: String) {
        let summary = transcript.agentSummary
        return (AgentsButton.label(summary), MapHeader.counts(summary))
    }

    package func storyAgentWord(_ id: String) -> String? {
        transcript.agent(id).map { AgentNodeMeter.text($0, duration: $0.duration, waiting: $0.waiting > 0, background: $0.background) }
    }

    package var storyAgentMapSelected: String? { agentMap.selected }
    package var storyAgentMapPane: String? { agentMap.pane.map { "\($0)" } }
    package var storyAgentMapGroups: [String] {
        let rows = AgentMapRows(transcript.agentTree(), folded: [], open: [])
        return AgentMapState.Fold.allCases.compactMap { fold in
            rows.nodes(fold).isEmpty ? nil : AgentMapRows.label(fold, rows.nodes(fold))
        }
    }

    package var storyBackground: [String] {
        commands.all.map { row in
            [row.title, CommandText.word(row.state) ?? (row.isLive ? "running" : "done"), row.owner.sub ?? "main"].joined(separator: " · ")
        }
        .sorted()
    }
    package var storyLiveCommands: Int { commands.summary.total }
    package func storyAccountChanged() { accountChanged() }
    package var storyOutlivedCommands: Int { commands.summary.outlived }

    package var isUsageOpen: Bool { usage.isOpen }
    package var isContextCardOpen: Bool { contextCard.shown }
    package func storyOpenContextCard() { contextCard.open() }
    package var storyUsageHeader: String {
        guard let account = usage.reading?.account else { return "" }
        return [account.plan, UsageText.who(account)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
    package var storyUsage: [String] { usage.lines }
    package var storyUsageSignedOut: String? { usage.reading?.account.access == .signedOut ? provider.usage.signedOut : nil }
    package var storyUsageTitles: [String] { (usage.reading?.limits?.bars ?? []).map { UsageText.label($0.title) } }
    package func storyUsageBarHelp(_ title: String) -> String? {
        usage.reading?.limits?.bars.first { $0.title == title }.map { usage.barHelp($0, now: Date()) }
    }
    package var isUsageExtendedOpen: Bool { usage.extended }
    package var storyUsagePicked: String? { usage.pickedLimit?.title }
    package var storyUsageLedger: [String] { usage.ledger(current: UsageChats.key(self)) }
    package var storyUsageExtras: String { UsageText.extras(usage.reading?.limits?.extras ?? []) }
    package var isUsageResetsOpen: Bool { usage.resetsOpen }
    package var storyUsageConfirmable: Bool { usage.confirmable }

    package var isAccountOpen: Bool { account.isOpen }
    package var storyAccount: [String] { account.lines(product: provider.usage.product) }
    package var storyLogins: [String] {
        accountStore.logins(provider.id).map { login in
            let cue = login.duplicate ? AccountText.duplicate : login.signedOut ? AccountText.loginSignedOut : nil
            return (login.active ? "✓ " : "") + (login.email ?? "?") + (cue.map { " · " + $0 } ?? "")
        }
    }
    package var storyLoginUsage: [String: [String]] {
        let store = accountStore
        return Dictionary(uniqueKeysWithValues: store.logins(provider.id).map { login in
            let key = LoginUsage.Key(provider.id, login, generation: store.generation(provider.id))
            let lines: [String]
            switch store.loginUsage.state(key) {
            case .idle: lines = ["Not read"]
            case .loading: lines = ["Reading usage…"]
            case .unavailable: lines = ["Usage unavailable"]
            case .ready(let reading, _): lines = LoginUsage.bars(reading).map { UsageText.label($0.title) + " · " + UsageText.percent($0.used) }
            }
            return (AccountStore.loginKey(login.id), lines)
        })
    }
    package var storyLoginResets: [String: [String]] {
        let store = accountStore
        return Dictionary(uniqueKeysWithValues: store.logins(provider.id).map { login in
            let key = LoginUsage.Key(provider.id, login, generation: store.generation(provider.id))
            let lines: [String]
            if case .ready(let reading, _) = store.loginUsage.state(key) {
                let now = Date()
                lines = LoginUsage.bars(reading).filter { !UsageText.resetsShort($0.resetsAt, now: now).isEmpty }.map { UsageText.label($0.title) + " " + LoginMeters.reset($0, now: now) }
            } else { lines = [] }
            return (AccountStore.loginKey(login.id), lines)
        })
    }
    package var storyLoginTitles: [String] {
        accountStore.logins(provider.id).map { $0.email.map(AccountPrivacy.shared.shown) ?? "?" }
    }
    package var storyLoginPlans: [String: String] {
        let store = accountStore
        let identity: AccountIdentity? = if case .signedIn(let identity) = store.status(provider.id) { identity } else { nil }
        return Dictionary(uniqueKeysWithValues: store.logins(provider.id).compactMap { login in
            let usage = store.loginUsage.state(LoginUsage.Key(provider.id, login, generation: store.generation(provider.id)))
            return LoginRow.pill(usage, plan: login.active ? identity?.plan : nil).map { (AccountStore.loginKey(login.id), $0) }
        })
    }
    package static var storyAccountPrivacy: Bool {
        get { AccountPrivacy.shared.on }
        set { AccountPrivacy.shared.on = newValue }
    }
    package var storyHasWork: Bool { hasWork }
    package var storyRunningAgents: Int { transcript.agentSummary.running.count }
    package var storyAccountCaption: String? {
        let store = accountStore
        if account.askingSignOut {
            return AccountText.signOutCaption(working: store.workingChats(provider.id), setting: account.identity?.isKoreSetting == true)
        }
        if account.showsKeyField {
            if case .keyFailed(let reason) = store.flow(provider.id)?.step { return AccountText.signInFailed(reason) }
            return AccountText.keyCaption(provider.id)
        }
        guard let flow = store.flow(provider.id) else { return nil }
        if flow.step == .terminal { return AccountText.terminalCaption(flow.method) }
        guard flow.switching else { return nil }
        switch flow.step {
        case .starting, .browser, .code: return AccountText.switchCaption(working: store.workingChats(provider.id))
        default: return nil
        }
    }
    package var storyAccountConfirmable: Bool { account.confirmable }
    package var storyAccountMenu: [String]? {
        account.methodsShown.map { items in
            let remove = account.removable.map { $0.duplicate ? AccountText.removeDuplicate : AccountText.remove }
            return MethodMenuItem.paths(items).flatMap { path, item in
                (item.separated ? ["—"] : []) + [(item.checked ? "✓ " : "") + path]
            } + (remove.map { [$0] } ?? [])
        }
    }
    package var storyAccountMenuTop: [String]? {
        account.methodsShown.map { items in
            items.map { item in [item.title + (item.method == nil ? " ▸" : ""), item.hint].compactMap { $0 }.joined(separator: " · ") }
        }
    }
    package var storyAccountHasMenu: Bool { account.hasMenu }
    package var storyAccountEditing: Bool { account.isEditing }
    package func storySignInLogin(_ id: String?) {
        account.toggleLoginMenu(id)
        account.signIn()
    }
    var storyAccountGeneration: Int { accountStore.generation(provider.id) }

    package var storySignInNoticeTurn: String? {
        for section in transcript.sections.reversed() {
            for item in section.items.reversed() {
                if case .signIn(let turn, _) = item.row { return turn }
            }
        }
        return nil
    }
    package var storySignInNotice: String? {
        guard storySignInNoticeTurn != nil else { return nil }
        return AccountText.expired(provider.usage.product, signedOut: AccountStore.shared.status(provider.id) == .signedOut)
    }
}

extension Workspace {
    package func storyRefreshHistory() async { await refresh() }
    var storyClosingTab: UUID? { tabs.first(where: asking)?.id }
    package var storyCloseConfirmable: Bool {
        closing.map { ProcessInfo.processInfo.systemUptime - $0.at >= NSEvent.doubleClickInterval } ?? false
    }

    package var storyHistory: [(id: String, title: String)] { chats.map { ($0.id, $0.title) } }
    package var storyArchivedHistory: [String] { chats.filter(\.archived).map(\.id) }

    package func storyReload() { reload([activeTab]) }

    package func storyFork(_ chat: Chat, message n: Int) async -> Bool {
        let messages = chat.transcript.entries.filter { $0.kind == .user }
        guard n >= 1, n <= messages.count else { return false }
        let entry = messages[n - 1]
        guard let start = await chat.forkStart(entry) else { return false }
        fork(chat, start, text: entry.text)
        return true
    }

    package func storyFork(_ chat: Chat, answer n: Int) async -> Bool {
        let answers = chat.transcript.entries.filter { $0.kind == .answer }
        guard n >= 1, n <= answers.count else { return false }
        guard let start = await chat.forkStart(after: answers[n - 1]) else { return false }
        fork(chat, start, text: "")
        return true
    }
}

@MainActor
package enum StoryUsageCue {
    package static func report(_ cli: String, fiveHour: Double?, weekly: Double?, fiveHourResets: Date, weeklyResets: Date) {
        var readings: [UsageCueBook.Reading] = []
        if let fiveHour { readings.append(.init(.init(.fiveHour), used: fiveHour, resetsAt: fiveHourResets)) }
        if let weekly { readings.append(.init(.init(.weekly), used: weekly, resetsAt: weeklyResets)) }
        UsageCues.shared.take(cli, account: nil, readings)
    }

    package static func mark(_ cli: String) -> String? { UsageCues.shared.cue(cli).map(UsageCueText.percent) }
    package static func line(_ cli: String) -> String? { UsageCues.shared.cue(cli).map { UsageCueText.line($0, now: Date()) } }
    package static var kept: [Int] {
        UsageCueBook.load(.standard).dismissed.values.sorted()
    }

    package static func reset() { UsageCues.shared.reset() }
}

@MainActor
package enum StoryAwake {
    package static var isOn: Bool { StayAwake.current?.isOn ?? false }
    package static var mode: String? { StayAwake.current?.mode.rawValue }
    package static var state: String {
        switch StayAwake.current?.state {
        case .holding: "holding"
        case .waiting: "waiting"
        case .paused: "paused"
        case .off, nil: "off"
        }
    }
    package static var line: String? { StayAwake.current?.line }
    package static var symbol: String? { StayAwake.current.map { StayAwakeLook($0.state).symbol } }
    package static var held: String? { (StayAwake.current?.hold as? RecordedHold)?.current }
    package static var holds: [String?] { (StayAwake.current?.hold as? RecordedHold)?.reasons ?? [] }

    package static func reset(grace: TimeInterval = 120) {
        guard let awake = StayAwake.current else { return }
        awake.choose(.whileAgentsWork)
        awake.turnOff()
        awake.grace = grace
    }
}

extension Chat {
    package var storyContinuesTurn: String? { transcript.continuation?.turn }
    package var storyContinuesLine: String? { continuesAt.map { ContinueText.line($0, now: Date()) } }
    package var storySendsAtReset: String? { sendsAtReset.map { Chat.message(command: $0.command, draft: $0.draft) } }
    package var storySendsLine: String? { transcript.continuation?.sends }
}

extension Chat {
    package var storyImportOpen: Bool { importer.isOpen }
    package var storyImportRows: [String] { importer.shown.map(\.title) }
    package var storyImportPicked: String? { importer.shown.first { $0.id == importer.picked }?.title }
    package func storyImportRowID(_ title: String) -> String? { importer.shown.first { $0.title == title }?.id }
    package var storyImportLine: String { importer.text(in: self) }
    package var storyImportReady: Bool { importer.canImport }
    package var storyContextUsed: String { context.usedText }
}
