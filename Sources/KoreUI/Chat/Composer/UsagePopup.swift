import AppKit
import KoreCore
import Observation
import src
import SwiftUI

@MainActor @Observable
final class UsageState {
    enum Status: Equatable {
        case loading
        case fresh
        case unavailable(String?)
    }

    enum ResetStep: Hashable {
        case asking
        case using
        case reset
        case said(String, spent: Bool)
        case failed(String)
    }

    private(set) var isOpen = false
    private(set) var status = Status.loading
    private(set) var resetsOpen = false
    private(set) var resetSteps: [String?: ResetStep] = [:]
    private(set) var rereading = false
    private var held: [ResetRow] = []
    private(set) var reading: PlanReading?
    private(set) var readAt: Date?
    private(set) var shares: KoreShares?
    private(set) var sharing = false
    private(set) var extended = false
    private(set) var picked: String?
    private(set) var chatNames: [String: String] = [:]
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private var readingSerial = 0
    @ObservationIgnored private var sharingSerial = 0
    @ObservationIgnored private var askedAt: TimeInterval = 0
    @ObservationIgnored private var patienceTimer: Task<Void, Never>?
    @ObservationIgnored private var provider = ""
    @ObservationIgnored private var cli = ""
    @ObservationIgnored private var read: (@MainActor () async throws -> PlanReading)?
    @ObservationIgnored private var consume: (@MainActor (String?, UUID) async throws -> PlanResetOutcome)?
    @ObservationIgnored private var attribute: (@MainActor (PlanReading) async -> KoreShares?)?
    @ObservationIgnored private var accountCurrent: @MainActor () -> Bool = { true }

    private static func accountScope(_ provider: String) -> String {
        if StoryHost.installed, CLIProfiles.root.value == nil {
            let identity: AccountIdentity? = if case .signedIn(let identity) = AccountStore.shared.status(provider) { identity } else { nil }
            return ["scripted", String(AccountStore.shared.generation(provider)), identity?.email ?? "", identity?.workspace ?? ""].joined(separator: "\u{1F}")
        }
        let id = CLIProfiles.active(provider)
        let login = id.flatMap { id in CLIProfiles.added(provider).first { $0.id == id } }
        let email = id == nil ? CLIProfiles.mainEmail(provider) : login?.email
        let workspace = id == nil ? CLIProfiles.mainWorkspace(provider) : login?.workspace
        return [
            id ?? "main", String(AccountStore.shared.generation(provider)),
            email ?? "", workspace ?? "",
        ].joined(separator: "\u{1F}")
    }

    private static func profileScope(_ provider: String) -> String {
        let login = StoryHost.installed && CLIProfiles.root.value == nil ? "scripted" : CLIProfiles.active(provider) ?? "main"
        return [login, String(AccountStore.shared.generation(provider))].joined(separator: "\u{1F}")
    }

    private static func knownAccount(_ provider: String) -> PlanAccount? {
        if StoryHost.installed, CLIProfiles.root.value == nil {
            guard case .signedIn(let identity) = AccountStore.shared.status(provider) else { return nil }
            return PlanAccount(plan: identity.plan, email: identity.email, organization: identity.organization, access: .plan)
        }
        let id = CLIProfiles.active(provider)
        let login = id.flatMap { id in CLIProfiles.added(provider).first { $0.id == id } }
        guard let email = id == nil ? CLIProfiles.mainEmail(provider) : login?.email, !email.isEmpty else { return nil }
        let workspace = id == nil ? CLIProfiles.mainWorkspace(provider) : login?.workspace
        return PlanAccount(plan: provider == "codex" ? workspace : nil, email: email,
            organization: provider == "claude" ? workspace : nil, access: .plan)
    }

    static func sameAccount(_ actual: PlanAccount, expected: PlanAccount?, provider: String) -> Bool {
        if actual.access == .signedOut { return true }
        guard let expected, let email = expected.email else {
            if case .perToken = actual.access { return actual.email == nil }
            return false
        }
        guard actual.email?.lowercased() == email.lowercased() else { return false }
        if provider == "claude", let org = expected.organization, !org.isEmpty {
            return (actual.organization ?? actual.plan) == org
        }
        if provider == "codex", let plan = expected.plan, !plan.isEmpty { return actual.plan == plan }
        return true
    }

    private static var kept: [String: (reading: PlanReading, at: Date)] = [:]
    private static var keptShares: [String: KoreShares] = [:]
    private static var lastPicked: String?
    private static let patience: Duration = .seconds(35)

    func open(
        provider: String, read: @escaping @MainActor () async throws -> PlanReading,
        useReset: @escaping @MainActor (String?, UUID) async throws -> PlanResetOutcome,
        shares: @escaping @MainActor (PlanReading) async -> KoreShares? = { _ in nil },
        cacheScope: String? = nil,
        expectedAccount: PlanAccount? = nil
    ) {
        let scope = cacheScope ?? Self.accountScope(provider)
        var boundScope = scope
        let cli = provider
        let profile = Self.profileScope(cli)
        let current: @MainActor () -> Bool = { cacheScope != nil || Self.profileScope(cli) == profile && Self.accountScope(cli) == boundScope }
        accountCurrent = current
        self.cli = cli
        let checkIdentity = expectedAccount != nil || cacheScope == nil && Registry.provider(cli) != nil
        var expected = expectedAccount ?? Self.knownAccount(cli)
        let rawRead = read
        let read: @MainActor () async throws -> PlanReading = {
            if checkIdentity, expected == nil {
                await AccountStore.shared.refresh(cli)
                guard cacheScope != nil || Self.profileScope(cli) == profile else { throw UsageUnavailable() }
                expected = Self.knownAccount(cli)
                boundScope = Self.accountScope(cli)
            }
            guard current() else { throw UsageUnavailable() }
            let new: PlanReading
            do { new = try await rawRead() } catch let error where LoginLapse.of(error) { new = PlanReading(account: .signedOut, limits: nil) }
            guard current(), !checkIdentity || Self.sameAccount(new.account, expected: expected, provider: cli) else {
                throw UsageUnavailable()
            }
            return new
        }
        let provider = provider + "\u{1F}" + scope
        serial += 1
        let open = serial
        readingSerial = open
        isOpen = true
        status = .loading
        (resetsOpen, resetSteps, rereading, held) = (false, [:], false, [])
        (self.provider, self.read, self.consume, attribute) = (provider, read, useReset, shares)
        let last = checkIdentity && expected == nil ? nil : Self.kept[provider]
        (reading, readAt) = (last?.reading, last?.at)
        self.shares = last == nil ? nil : Self.keptShares[provider]
        sharingSerial += 1
        let run = sharingSerial
        sharing = true
        Task { [weak self] in
            let outcome: Result<PlanReading, any Error>
            do { outcome = .success(try await read()) } catch { outcome = .failure(error) }
            defer { self?.endSharing(run) }
            guard current() else {
                guard let self, self.shows(open) else { return }
                (self.reading, self.readAt, self.shares) = (nil, nil, nil)
                self.status = .unavailable(nil)
                return
            }
            if case .success(let new) = outcome, new.limits != nil || new.account.access != .plan {
                Self.kept[provider] = (new, Date())
                UsageCues.shared.take(cli, reading: new)
            }
            guard let self, self.shows(open) else { return }
            self.land(outcome, last: last)
            if case .success(let new) = outcome, new.limits != nil {
                self.attribute(new, open: open)
            } else if let shown = self.reading, shown.limits != nil, !self.covered(shown) {
                self.attribute(shown, open: open)
            }
        }
        patienceTimer?.cancel()
        patienceTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.patience)
            guard let self, !Task.isCancelled, self.shows(open), self.status == .loading else { return }
            self.status = .unavailable(nil)
            self.endSharing(run)
        }
    }

    private func shows(_ open: Int) -> Bool {
        serial == open || extended && readingSerial == open
    }

    private func endSharing(_ run: Int) {
        if sharingSerial == run { sharing = false }
    }

    private func attribute(_ reading: PlanReading, open: Int) {
        guard let attribute else { return }
        let provider = provider
        let current = accountCurrent
        sharingSerial += 1
        let run = sharingSerial
        sharing = true
        Task { [weak self] in
            let shares = await attribute(reading)
            if let shares, current() { Self.keptShares[provider] = shares }
            guard let self else { return }
            self.endSharing(run)
            guard let shares, current(), self.readingSerial == open, self.provider == provider, self.reading == reading else { return }
            self.shares = shares
        }
    }

    private func covered(_ reading: PlanReading) -> Bool {
        guard shares != nil else { return false }
        return (reading.limits?.bars ?? []).allSatisfy { $0.resetsAt == nil || $0.window == nil || share($0) != nil }
    }

    func ledgerNote(_ limit: PlanLimit) -> String? {
        guard share(limit) == nil, !sharing else { return nil }
        return limit.used <= 0 ? UsageText.nothingFromKore : UsageText.noBreakdown
    }

    func openExtended() {
        let titles = reading?.limits?.bars.map(\.title) ?? []
        guard !titles.isEmpty, reading?.account.access == .plan else { return }
        close()
        picked = Self.lastPicked.flatMap { titles.contains($0) ? $0 : nil } ?? titles.first
        extended = true
    }

    func closeExtended() {
        extended = false
    }

    func pick(_ title: String) {
        picked = title
        Self.lastPicked = title
    }

    func step(_ by: Int) {
        let titles = reading?.limits?.bars.map(\.title) ?? []
        guard let at = picked.flatMap(titles.firstIndex(of:)) else { return }
        pick(titles[min(max(at + by, 0), titles.count - 1)])
    }

    var pickedLimit: PlanLimit? { reading?.limits?.bars.first { $0.title == picked } ?? reading?.limits?.bars.first }

    func named(_ names: [String: String]) {
        guard names != chatNames else { return }
        chatNames = names
    }

    func ledger(current: String?) -> [String] {
        guard let limit = pickedLimit else { return [] }
        guard let share = share(limit) else { return ledgerNote(limit).map { [$0] } ?? [] }
        guard share.kore > 0 else { return [UsageText.nothingFromKore] }
        let boxes = UsageText.places(share).map { [$0] } ?? []
        let chats = share.chats.map { chat in
            [chat.id == current ? "This chat" : chatNames[chat.id] ?? chat.title ?? UsageText.untitled, chat.box, UsageText.kore(chat.points)]
                .compactMap { $0 }.joined(separator: " · ")
        }
        return ["In Kore · " + UsageText.kore(share.kore)] + boxes + chats + ["Outside Kore · " + UsageText.kore(share.outside)]
    }

    func share(_ limit: PlanLimit) -> KoreShare? {
        guard let share = shares?.limits[limit.title], abs(share.used - limit.used) < 0.001 else { return nil }
        return share
    }

    func barHelp(_ limit: PlanLimit, now: Date) -> String {
        guard let kore = share(limit)?.kore, kore > 0 else { return UsageText.resetsAt(limit, now: now) }
        return UsageText.inKore(kore)
    }

    func close() {
        guard isOpen else { return }
        serial += 1
        isOpen = false
    }

    func accountChanged() {
        close()
        closeExtended()
        readingSerial += 1
        (reading, readAt, shares) = (nil, nil, nil)
        (sharing, sharingSerial) = (false, sharingSerial + 1)
        resetSteps = [:]
    }

    func toggleResets() {
        resetsOpen.toggle()
        if !resetsOpen { cancelReset() }
    }

    func stepBack() -> Bool {
        if resetSteps.values.contains(.asking) {
            cancelReset()
        } else if resetsOpen {
            resetsOpen = false
        } else {
            return false
        }
        return true
    }

    func askReset(_ id: String?) {
        guard !resetsBusy else { return }
        cancelReset()
        resetSteps[id] = .asking
        askedAt = ProcessInfo.processInfo.systemUptime
    }

    func cancelReset() {
        resetSteps = resetSteps.filter { $0.value != .asking }
    }

    var confirmable: Bool { ProcessInfo.processInfo.systemUptime - askedAt >= NSEvent.doubleClickInterval }

    var resetsBusy: Bool { rereading || resetSteps.values.contains(.using) }

    func useReset() {
        guard accountCurrent(), let confirmed = reading?.account, confirmed.access == .plan,
            let asking = resetSteps.first(where: { $0.value == .asking }), confirmable, !resetsBusy, let consume, let read else { return }
        let credit = asking.key
        if held.isEmpty { held = resetRows }
        resetSteps[credit] = .using
        let (open, provider) = (serial, provider)
        let current = accountCurrent
        let cli = cli
        Task { [weak self] in
            guard current() else { return }
            let step: ResetStep
            do {
                let checked = try await read()
                guard current(), checked.account.access == .plan,
                    Self.sameAccount(checked.account, expected: confirmed, provider: cli)
                else { throw UsageUnavailable() }
                let outcome = try await consume(credit, UUID())
                let said = UsageText.said(outcome) ?? ""
                switch outcome {
                case .reset: step = .reset
                case .noCredit, .alreadyRedeemed: step = .said(said, spent: true)
                case .nothingToReset, .other: step = .said(said, spent: false)
                }
            } catch {
                step = .failed(UsageText.resetFailed(error))
            }
            guard current() else { return }
            guard let self, self.serial == open else {
                if let new = try? await read(), current(), new.limits != nil {
                    Self.kept[provider] = (new, Date())
                    UsageCues.shared.take(cli, reading: new)
                }
                return
            }
            (self.resetSteps[credit], self.rereading) = (step, true)
            let new = try? await read()
            if let new, current(), new.limits != nil {
                Self.kept[provider] = (new, Date())
                UsageCues.shared.take(cli, reading: new)
            }
            guard current(), self.serial == open else { return }
            if let new, new.limits != nil {
                (self.reading, self.readAt, self.status) = (new, Date(), .fresh)
                self.attribute(new, open: open)
            }
            self.rereading = false
        }
    }

    var resetRows: [ResetRow] {
        let listed = reading?.limits?.resets.map { resets in resets.credits?.map(ResetRow.init) ?? [ResetRow(credit: nil)] } ?? []
        guard !held.isEmpty else { return listed }
        let kept = held.compactMap { row in listed.first { $0.id == row.id } ?? (resetSteps[row.id] == nil ? nil : row) }
        return kept + listed.filter { row in !held.contains { $0.id == row.id } }
    }

    private func land(_ outcome: Result<PlanReading, any Error>, last: (reading: PlanReading, at: Date)?) {
        switch outcome {
        case .success(let new) where new.limits != nil || new.account.access != .plan:
            (reading, readAt, status) = (new, Date(), .fresh)
        case .success(let new):
            reading = PlanReading(account: new.account, limits: last?.reading.limits)
            status = .unavailable(new.reason)
        case .failure(let error):
            status = .unavailable(PlanReading.reason(of: error))
        }
        if reading?.account.access == .signedOut { extended = false }
    }

    var lines: [String] {
        let now = Date()
        let bars = (reading?.limits?.bars ?? []).map { bar in
            let kore = share(bar).flatMap { $0.kore > 0 ? UsageText.inKore($0.kore) : nil }
            return [bar.title, UsageText.percent(bar.used), UsageText.resets(bar, now: now), kore].compactMap { $0 }
                .joined(separator: " · ")
        }
        guard resetsOpen else { return bars }
        return bars + resetRows.map { row in [row.title, resetDetail(row, now: now)].joined(separator: " · ") }
    }

    private func resetDetail(_ row: ResetRow, now: Date) -> String {
        switch resetSteps[row.id] {
        case .asking: "Use this reset?"
        case .using: UsageText.resetting
        case .reset: UsageText.didReset
        case .said(let words, _), .failed(let words): words
        case nil where row.credit?.redeeming == true: UsageText.resetting
        case nil: row.credit.map { UsageText.expires($0.expiresAt, now: now) } ?? "\(reading?.limits?.resets?.available ?? 0) available"
        }
    }
}

struct ResetRow: Equatable {
    let credit: PlanReset?

    var id: String? { credit?.id }
    var title: String { credit?.title ?? "Full reset" }
}

struct UsagePopup: View {
    let chat: Chat
    let state: UsageState
    let wording: UsageWording
    let room: CGFloat

    var body: some View {
        ComposerPopup(
            chat: chat, id: StoryID.Composer.usage, room: room, isOpen: { state.isOpen }, stepBack: { state.stepBack() },
            close: { state.close() }
        ) {
            content
        }
    }

    @ViewBuilder private var content: some View {
        let account = state.reading?.account
        switch account?.access {
        case .signedOut:
            HStack(spacing: Space.md) {
                Text(wording.signedOut).font(TextStyle.label).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 0)
                Button("Sign in") { chat.signInAgain() }
                    .smallButton(prominent: true)
                    .storyID(StoryID.Composer.usage.part(.signIn))
                    .tabStop(StoryID.Composer.usage.part(.signIn)) { chat.signInAgain() }
            }
            .frame(minHeight: Size.usageResetRow)
        case .perToken(let line):
            VStack(alignment: .leading, spacing: Space.md) {
                header(account)
                Text(line).font(TextStyle.caption).foregroundStyle(Theme.secondary)
            }
        case .plan, nil:
            VStack(alignment: .leading, spacing: 0) {
                if account != nil || state.status == .loading { header(account) }
                limits
            }
        }
    }

    private func header(_ account: PlanAccount?) -> some View {
        HStack(spacing: Space.md) {
            Text(account?.plan ?? " ")
                .font(TextStyle.title)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .tip(account.map(UsageText.who) ?? "")
            Spacer(minLength: 0)
            freshness
            HStack(spacing: Space.xxs) {
                if state.reading?.limits?.bars.isEmpty == false, account?.access == .plan {
                    IconButton(symbol: "rectangle.expand.vertical", kind: .mini, font: TextStyle.caption, help: "Extended view") {
                        state.openExtended()
                    }
                    .storyID(StoryID.Composer.usage.part(.extended))
                    .tabStop(StoryID.Composer.usage.part(.extended)) { state.openExtended() }
                }
                if let url = account?.manage {
                    IconButton(
                        symbol: "arrow.up.right", kind: .mini, font: Glyph.chevron, help: "Manage usage on \(url.host() ?? url.absoluteString)"
                    ) {
                        StoryHost.open(url)
                        state.close()
                    }
                    .storyID(StoryID.Composer.usage.part(.open))
                    .tabStop(StoryID.Composer.usage.part(.open)) {
                        StoryHost.open(url)
                        state.close()
                    }
                }
            }
            .padding(.trailing, account?.manage == nil ? 0 : -Space.sm)
        }
        .frame(minHeight: Size.MessageActions.button)
    }

    @ViewBuilder private var freshness: some View {
        if state.status == .loading, state.reading?.limits == nil {
            SpinningArc().frame(width: Size.spinner, height: Size.spinner)
        } else if state.status != .fresh, let stamp = UsageText.stamp(state.readAt, now: Date()) {
            Text(stamp).font(TextStyle.caption).foregroundStyle(Theme.tertiary).lineLimit(1).fixedSize()
        }
    }

    @ViewBuilder private var limits: some View {
        let unavailable: String?? = if case .unavailable(let detail) = state.status { .some(detail) } else { nil }
        if let detail = unavailable {
            Text(wording.failed(detail))
                .font(TextStyle.caption)
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, state.reading == nil ? 0 : Space.xs)
        }
        let bars = state.reading?.limits?.bars
        let rows = bars.map { $0.map(Optional.some) } ?? (state.status == .loading ? wording.rows.map { _ in nil } : [])
        if !rows.isEmpty {
            let now = Date()
            Grid(alignment: .leading, horizontalSpacing: Space.lg, verticalSpacing: Space.sm) {
                ForEach(rows.indices, id: \.self) { index in
                    row(rows[index], placeholder: wording.rows.indices.contains(index) ? wording.rows[index] : "", now: now)
                }
            }
            .padding(.top, Space.sm)
            .opacity(unavailable == nil ? 1 : Theme.dimmed)
        }
        let extras = state.reading?.limits?.extras ?? []
        let reset = state.reading?.account.access == .plan && bars?.isEmpty == false ? wording.limitReset : nil
        if !extras.isEmpty || reset != nil {
            HStack(spacing: Space.md) {
                if !extras.isEmpty { extrasLine(extras, live: unavailable == nil && state.status != .loading) }
                Spacer(minLength: 0)
                if let reset {
                    CaptionButton(title: "Reset", tint: Theme.secondary, hover: Theme.accent, opens: true) {
                        StoryHost.open(reset)
                        state.close()
                    }
                    .tip("Limit resets on \(reset.host() ?? reset.absoluteString)")
                    .storyID(StoryID.Composer.usage.part(.limitReset))
                    .tabStop(StoryID.Composer.usage.part(.limitReset)) {
                        StoryHost.open(reset)
                        state.close()
                    }
                }
            }
            .font(TextStyle.caption)
            .foregroundStyle(Theme.secondary)
            .padding(.top, Space.md)
            .opacity(unavailable == nil ? 1 : Theme.dimmed)
        }
        if state.resetsOpen, let caption = wording.resetsCaption {
            let rows = state.resetRows
            if !rows.isEmpty {
                resets(rows, caption: caption).transition(.opacity.animation(Motion.fade))
            }
        }
    }

    @ViewBuilder private func extrasLine(_ extras: [PlanExtra], live: Bool) -> some View {
        let line = UsageText.extras(extras)
        if let resets = extras.first(where: \.isResets), live, wording.resetsCaption != nil {
            let rest = UsageText.extras(extras.filter { !$0.isResets })
            HStack(spacing: 0) {
                if !rest.isEmpty { Text(rest + " · ").lineLimit(1).truncationMode(.tail) }
                CaptionButton(title: resets.value, tint: Theme.secondary, hover: Theme.accent, unfolds: state.resetsOpen) {
                    state.toggleResets()
                }
                .storyID(StoryID.Composer.usage.part(.reset))
                .tabStop(StoryID.Composer.usage.part(.reset)) { state.toggleResets() }
            }
        } else {
            Text(line).lineLimit(1).truncationMode(.tail).tip(line)
        }
    }

    private func resets(_ rows: [ResetRow], caption: String) -> some View {
        let now = Date()
        let unlisted = state.reading?.limits?.resets?.unlisted ?? 0
        let list = VStack(spacing: 0) {
            ForEach(rows, id: \.id) { row in
                ResetRowView(
                    row: row, step: state.resetSteps[row.id], available: state.reading?.limits?.resets?.available ?? 0,
                    busy: state.resetsBusy, now: now, state: state)
            }
            if unlisted > 0 {
                Text("\(unlisted) more")
                    .font(TextStyle.caption)
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
                    .padding(.horizontal, Space.sm)
                    .frame(maxWidth: .infinity, minHeight: Size.usageResetRow, alignment: .leading)
            }
        }
        return VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(Theme.border).frame(height: Stroke.hairline).padding(.vertical, Space.md)
            HStack(spacing: Space.xs) {
                Text(caption).lineLimit(1).truncationMode(.tail).tip(caption)
                Spacer(minLength: 0)
                if state.rereading { SpinningArc().frame(width: Size.spinner, height: Size.spinner) }
            }
            .font(TextStyle.caption)
            .foregroundStyle(Theme.tertiary)
            .frame(height: Size.spinner)
            .padding(.bottom, Space.xs)
            Group {
                if rows.count + (unlisted > 0 ? 1 : 0) > 5 {
                    ScrollView { list }.scrollIndicators(.automatic).frame(height: Size.usageResetsMax)
                } else {
                    list
                }
            }
            .padding(.horizontal, -Space.sm)
        }
    }

    private func row(_ limit: PlanLimit?, placeholder: String, now: Date) -> some View {
        let reset = limit.map { UsageText.resetsShort($0.resetsAt, now: now) } ?? ""
        let help = limit.map { UsageText.resetsAt($0, now: now) } ?? ""
        let kore = limit.flatMap { state.share($0)?.kore } ?? 0
        return GridRow {
            CappedWidth(cap: Size.usageTitleMax) {
                Text(UsageText.label(limit?.title ?? placeholder))
                    .font(TextStyle.label)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minHeight: Size.contextCardLine)
            .tip(help)
                .storyID(limit.map { StoryID.Composer.usageLimit($0.title) })
            LimitBar(
                fraction: limit.map { UsageText.fraction($0.used) } ?? 0, kore: UsageText.fraction(kore),
                share: limit.map { StoryID.Composer.usageLimit($0.title).part(.share) })
                .frame(minWidth: Size.usageBarMin, maxWidth: .infinity)
                .storyID(limit.map { StoryID.Composer.usageLimit($0.title).part(.track) })
                .tip(limit.map { state.barHelp($0, now: now) } ?? "")
                .accessibilityLabel(kore > 0 ? "about \(UsageText.kore(kore).dropFirst()) in Kore" : "")
            Text(limit.map { UsageText.percent($0.used) } ?? "—")
                .font(TextStyle.label.monospacedDigit())
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
                .gridColumnAlignment(.trailing)
                .tip(help)
            HStack(spacing: Space.xxs) {
                Image(systemName: "arrow.clockwise").font(Glyph.chevron).foregroundStyle(Theme.tertiary)
                Text(reset.isEmpty ? "00m" : reset).font(TextStyle.caption.monospacedDigit()).foregroundStyle(Theme.secondary)
            }
            .lineLimit(1)
            .fixedSize()
            .opacity(reset.isEmpty ? 0 : 1)
            .tip(help)
        }
    }
}

struct CaptionButton: View {
    let title: String
    let tint: Color
    let hover: Color
    var unfolds: Bool?
    var opens = false
    let action: () -> Void
    @StateObject private var hovered = Local(false)
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let lit = hovered.value && isEnabled
        Button(action: action) {
            HStack(spacing: Space.xxs) {
                (opens ? Text(title) + Text(" ") + Text(Image(systemName: "arrow.up.right")).font(Glyph.chevron)
                    .foregroundStyle(isEnabled && lit ? hover : Theme.tertiary) : Text(title))
                    .lineLimit(1).fixedSize()
                if let unfolds {
                    Image(systemName: "chevron.down")
                        .font(Glyph.chevron)
                        .foregroundStyle(lit ? hover : Theme.tertiary)
                        .rotationEffect(.degrees(unfolds ? 180 : 0))
                        .animation(reduceMotion ? nil : Motion.fade, value: unfolds)
                }
            }
            .foregroundStyle(isEnabled ? (lit ? hover : tint) : Theme.tertiary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
    }
}

private struct ResetRowView: View {
    let row: ResetRow
    let step: UsageState.ResetStep?
    let available: Int
    let busy: Bool
    let now: Date
    let state: UsageState
    @StateObject private var hovered = Local(false)

    var body: some View {
        let id = StoryID.Composer.usageReset(row.id)
        HStack(spacing: step == .asking ? Space.md : Space.lg) {
            switch step {
            case .asking:
                Text("Use this reset?").foregroundStyle(Theme.text).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                Button("Yes, use reset") { state.useReset() }
                    .smallButton(prominent: true)
                    .storyID(id.part(.allow))
                    .tabStop(id.part(.allow)) { state.useReset() }
                Button("No, go back") { state.cancelReset() }
                    .smallButton()
                    .storyID(id.part(.cancel))
                    .tabStop(id.part(.cancel), after: id.part(.use)) { state.cancelReset() }
            case .using:
                title(Theme.text)
                sending
            case .reset:
                title(Theme.text)
                HStack(spacing: Space.xs) {
                    Image(systemName: "checkmark").font(Glyph.chevron)
                    said(UsageText.didReset, Theme.secondary)
                }
                Spacer(minLength: 0)
            case .said(let words, let spent):
                title(spent ? Theme.secondary : Theme.text)
                said(words, Theme.secondary)
                Spacer(minLength: 0)
            case .failed(let words):
                title(Theme.text)
                said(words, Theme.danger)
                Spacer(minLength: 0)
                use(id)
            case nil:
                title(Theme.text)
                if row.credit?.redeeming == true {
                    sending
                } else {
                    Text(expiry)
                        .font(TextStyle.caption.monospacedDigit())
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    use(id)
                }
            }
        }
        .font(TextStyle.caption)
        .foregroundStyle(Theme.secondary)
        .id(step)
        .transition(.opacity.animation(Motion.fade))
        .padding(.horizontal, Space.sm)
        .frame(maxWidth: .infinity, minHeight: Size.usageResetRow, maxHeight: Size.usageResetRow, alignment: .leading)
        .hoverFill(step == .asking || (hovered.value && step == nil), step == .asking ? Theme.Row.selected(.surface) : Theme.Row.hover(.surface))
        .contentShape(Rectangle())
        .onHover { hovered.value = $0 }
        .tip(step == nil ? row.credit.map { UsageText.expiresAt($0.expiresAt, now: now) } ?? "" : "")
        .accessibilityElement(children: .combine)
        .storyID(id)
    }

    private var expiry: String {
        row.credit.map { UsageText.expires($0.expiresAt, now: now) } ?? "\(available) available"
    }

    private func title(_ color: Color) -> some View {
        CappedWidth(cap: Size.usageTitleMax) {
            Text(row.title).font(TextStyle.label).foregroundStyle(color).lineLimit(1).truncationMode(.tail)
        }
    }

    private var sending: some View {
        HStack(spacing: Space.xs) {
            SpinningArc().frame(width: Size.spinner, height: Size.spinner)
            Text(UsageText.resetting).lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    private func said(_ words: String, _ color: Color) -> some View {
        Text(words).foregroundStyle(color).lineLimit(1).truncationMode(.tail).tip(words)
    }

    private func use(_ id: StoryID) -> some View {
        Button("Use reset") { state.askReset(row.id) }
            .smallButton()
            .accessibilityLabel("Use \(row.title.lowercased()), \(expiry.prefix(1).lowercased() + expiry.dropFirst())")
            .storyID(id.part(.use))
            .tabStop(id.part(.use), after: id.part(.cancel)) { state.askReset(row.id) }
            .disabled(busy)
    }
}

struct CappedWidth: SwiftUI.Layout {
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let width = min(content.sizeThatFits(.unspecified).width, cap, proposal.width ?? .infinity)
        return content.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(bounds.size))
    }
}

struct LimitBar: View {
    let fraction: Double
    let kore: Double
    let share: StoryID?
    var height = Size.contextTrack.intent
    @StateObject private var shown: Local<Double>
    @StateObject private var koreShown: Local<Double>
    @StateObject private var hatch: Local<Double>
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(fraction: Double, kore: Double, share: StoryID?, height: CGFloat = Size.contextTrack.intent) {
        self.fraction = fraction
        self.kore = kore
        self.share = share
        self.height = height
        _shown = StateObject(wrappedValue: Local(fraction))
        _koreShown = StateObject(wrappedValue: Local(kore))
        _hatch = StateObject(wrappedValue: Local(kore > 0 ? 1 : 0))
    }

    var body: some View {
        UsageBar(fraction: shown.value, kore: koreShown.value, hatch: hatch.value, height: height)
            .overlay(alignment: .leading) {
                if kore > 0, fraction > 0, let share {
                    GeometryReader { geometry in
                        Color.clear
                            .frame(width: UsageHatch.width(fill: UsageHatch.fill(fraction, in: geometry.size), kore: kore, used: fraction))
                            .storyID(share)
                    }
                }
            }
            .onChange(of: fraction) { _, now in
                if reduceMotion { shown.value = now } else { withAnimation(Motion.contextArc) { shown.value = now } }
            }
            .onChange(of: kore) { before, now in
                if reduceMotion {
                    (koreShown.value, hatch.value) = (now, now > 0 ? 1 : 0)
                } else if before <= 0 || now <= 0 {
                    if now > 0 { koreShown.value = now }
                    withAnimation(Motion.fade) { hatch.value = now > 0 ? 1 : 0 }
                } else {
                    withAnimation(Motion.contextArc) { koreShown.value = now }
                }
            }
    }
}

enum UsageHatch {
    static func fill(_ fraction: Double, in size: CGSize) -> CGFloat { max(size.width * fraction, size.height) }

    static func width(fill: CGFloat, kore: Double, used: Double) -> CGFloat {
        guard kore > 0, used > 0 else { return 0 }
        return min(max(fill * min(kore / used, 1), Size.usageHatchMin), fill)
    }

    static func bar(_ width: CGFloat, _ line: CGFloat) -> Path {
        Path(roundedRect: CGRect(x: 0, y: 0, width: width, height: line), cornerRadius: line / 2)
    }

    static func bands(_ rect: CGRect) -> Path {
        let step = Size.usageHatch.period * 2.squareRoot()
        var path = Path()
        var x = -rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += step
        }
        return path
    }
}

struct UsageBar: View, @preconcurrency Animatable {
    var fraction: Double
    var kore: Double
    var hatch: Double
    var tint: Double?
    var height = Size.contextTrack.intent

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { AnimatablePair(fraction, AnimatablePair(kore, hatch)) }
        set { (fraction, kore, hatch) = (newValue.first, newValue.second.first, newValue.second.second) }
    }

    var body: some View {
        let (fraction, kore, hatch, tint) = (fraction, kore, hatch, tint ?? fraction)
        let color = Theme.usageFill(tint)
        ZStack {
            Capsule().fill(Theme.contextTrack)
            if fraction > 0 {
                let shown = kore > 0 && hatch > 0
                SizedPath { size in
                    let width = UsageHatch.fill(fraction, in: size)
                    let stretch = shown ? UsageHatch.width(fill: width, kore: kore, used: fraction) : 0
                    let bar = UsageHatch.bar(width, size.height)
                    guard stretch > 0 else { return bar }
                    return bar.intersection(Path(CGRect(x: stretch, y: 0, width: width - stretch, height: size.height)))
                }
                .fill(color)
                if shown {
                    if hatch < 1 {
                        SizedPath { size in
                            let width = UsageHatch.fill(fraction, in: size)
                            let stretch = UsageHatch.width(fill: width, kore: kore, used: fraction)
                            return UsageHatch.bar(width, size.height).intersection(Path(CGRect(x: 0, y: 0, width: stretch, height: size.height)))
                        }
                        .fill(color.opacity(1 - hatch))
                    }
                    SizedPath { size in
                        let width = UsageHatch.fill(fraction, in: size)
                        let hatched = CGRect(x: 0, y: 0, width: UsageHatch.width(fill: width, kore: kore, used: fraction), height: size.height)
                        return UsageHatch.bands(hatched).strokedPath(StrokeStyle(lineWidth: Size.usageHatch.band))
                            .intersection(UsageHatch.bar(width, size.height).intersection(Path(hatched)))
                    }
                    .fill(color)
                }
            }
        }
        .frame(height: height)
    }
}
