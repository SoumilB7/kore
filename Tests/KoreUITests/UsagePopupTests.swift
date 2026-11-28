import Foundation
import KoreCore
@testable import src
import SwiftUI
import Testing

@testable import KoreUI

/// The usage popup's wording, and its / menu entry.
@Suite("Usage popup")
@MainActor
struct UsagePopupTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Claude's Reset ↗ goes to the CLI's own page, for a plan's sign-in only; Codex has none.
    @Test func theResetLinkIsAPlansAlone() throws {
        let claude = ProviderDescriptor.claude.usage
        let page = try #require(URL(string: "https://claude.ai/settings/usage"))
        #expect(claude.limitReset == page)
        let id = { (plan: String?, method: String, platform: String?) in
            AccountIdentity(plan: plan, method: method, changeable: true, platform: platform)
        }
        #expect(claude.limitReset(for: id("Claude Max", "Claude.ai", nil)) == page)
        #expect(claude.limitReset(for: id("Claude Pro", "Token from env", nil)) == page)
        #expect(claude.limitReset(for: nil) == page)
        #expect(claude.limitReset(for: id("Claude Console", "API key", nil)) == nil)
        #expect(claude.limitReset(for: id("Claude Console", "Console", nil)) == nil)
        #expect(claude.limitReset(for: id(nil, "Set in Claude's settings", "Amazon Bedrock")) == nil)
        #expect(ProviderDescriptor.codex.usage.limitReset == nil)
        #expect(ProviderDescriptor.codex.usage.limitReset(for: id("ChatGPT Pro", "ChatGPT", nil)) == nil)
    }

    /// The notice links only when its words name the plan's limit, never the API's rate limit.
    @Test func theNoticeLinksOnAPlanLimit() {
        #expect(OutcomeLine.limitReset("You've hit your session limit · resets 3pm", .claude) != nil)
        #expect(OutcomeLine.limitReset("Claude AI usage limit reached|1792615200", .claude) != nil)
        #expect(OutcomeLine.limitReset("API Error: rate limit exceeded", .claude) == nil)
        #expect(OutcomeLine.limitReset("You've hit your usage limit.", .codex) == nil)
        #expect(OutcomeLine.limitReset("You've hit your session limit", nil) == nil)
    }

    @Test func percentsAreFloored() {
        #expect(UsageText.percent(29.9) == "29%")
        #expect(UsageText.percent(0) == "0%")
        #expect(UsageText.percent(100) == "100%")
        #expect(UsageText.percent(130.2) == "130%")
        #expect(UsageText.percent(-3) == "0%")
        #expect(UsageText.fraction(130) == 1)
        #expect(UsageText.fraction(-3) == 0)
    }

    @Test func koresFiguresAreEstimates() {
        #expect(UsageText.kore(12.4) == "~12%")
        #expect(UsageText.kore(12.5) == "~13%")
        #expect(UsageText.kore(1) == "~1%")
        #expect(UsageText.kore(0.7) == "<1%")
        #expect(UsageText.kore(0) == "~0%")
        #expect(UsageText.inKore(0.2) == "<1% in Kore")
    }

    @Test func theHatchIsKoresPartOfTheFillTwoBandsAtLeast() {
        // A 200pt fill, Kore a quarter of what's used.
        #expect(UsageHatch.width(fill: 200, kore: 0.1, used: 0.4) == 50)
        // A sliver still shows two bands, never past the fill.
        #expect(UsageHatch.width(fill: 200, kore: 0.001, used: 0.4) == Size.usageHatchMin)
        #expect(UsageHatch.width(fill: 4, kore: 0.01, used: 0.02) == 4)
        // All of it, or none.
        #expect(UsageHatch.width(fill: 200, kore: 0.5, used: 0.4) == 200)
        #expect(UsageHatch.width(fill: 200, kore: 0, used: 0.4) == 0)
        #expect(UsageHatch.fill(0, in: CGSize(width: 100, height: 4)) == 4)
    }

    @Test func aBarsTooltipIsKoresShareOnceThereIsOne() async throws {
        let state = UsageState()
        let reset = Self.now.addingTimeInterval(3600)
        let reading = PlanReading(
            account: PlanAccount(access: .plan),
            limits: PlanLimits(bars: [
                PlanLimit(title: "Session (5hr)", used: 9, resetsAt: reset, window: 5 * 3600),
                PlanLimit(title: "Weekly (7 day)", used: 2, resetsAt: reset, window: 7 * 86400),
            ]))
        let shares = KoreShares(
            at: Self.now,
            limits: [
                "Session (5hr)": KoreShare(used: 9, kore: 9, chats: [ChatShare(id: "a", points: 9)]),
                "Weekly (7 day)": KoreShare(used: 2, kore: 0),
            ])
        state.open(provider: "test-\(UUID())", read: { reading }, useReset: { _, _ in .reset }, shares: { _ in shares })
        for _ in 0..<100 where state.shares == nil { try await Task.sleep(for: .milliseconds(10)) }
        let session = try #require(reading.limits?.bars.first)
        #expect(state.share(session)?.kore == 9)
        #expect(state.share(session)?.chats.first?.points == 9)
        #expect(state.barHelp(session, now: Self.now) == "~9% in Kore")
        // A share worked out for another reading of the limit (12%) isn't shown against this one
        // (9%): the bar waits for its own, and never reads what rose between as outside Kore.
        let olderSession = PlanLimit(title: "Session (5hr)", used: 12, resetsAt: reset, window: 5 * 3600)
        #expect(state.share(olderSession) == nil)
        #expect(state.barHelp(olderSession, now: Self.now).hasPrefix("Resets "))
        // Nothing from Kore: the reset, as before.
        let week = try #require(reading.limits?.bars.last)
        #expect(state.barHelp(week, now: Self.now).hasPrefix("Resets "))
        #expect(state.lines.first?.hasSuffix(" · ~9% in Kore") == true)
        #expect(state.lines.last?.contains("in Kore") == false)
        state.close()
    }

    @Test func theExtendedViewPicksALimitAndListsItsChats() async throws {
        let state = UsageState()
        let reset = Self.now.addingTimeInterval(3600)
        let reading = PlanReading(
            account: PlanAccount(access: .plan),
            limits: PlanLimits(bars: [
                PlanLimit(title: "Session (5hr)", used: 30, resetsAt: reset, window: 5 * 3600),
                PlanLimit(title: "Weekly (7 day)", used: 2, resetsAt: reset, window: 7 * 86400),
            ]))
        let shares = KoreShares(
            at: Self.now,
            limits: [
                "Session (5hr)": KoreShare(used: 30, kore: 12, chats: [ChatShare(id: "a", points: 9), ChatShare(id: "me", points: 3)]),
                "Weekly (7 day)": KoreShare(used: 2, kore: 0),
            ])
        state.open(provider: "test-\(UUID())", read: { reading }, useReset: { _, _ in .reset }, shares: { _ in shares })
        for _ in 0..<100 where state.shares == nil { try await Task.sleep(for: .milliseconds(10)) }
        state.openExtended()
        // The popup closes; the card opens on the first limit.
        #expect(!state.isOpen && state.extended)
        #expect(state.pickedLimit?.title == "Session (5hr)")
        state.named(["a": "Fix the race"])
        #expect(state.ledger(current: "me") == ["In Kore · ~12%", "Fix the race · ~9%", "This chat · ~3%", "Outside Kore · ~18%"])
        // ↓ past the last limit stays on it; nothing of Kore's there.
        state.step(1)
        state.step(1)
        #expect(state.pickedLimit?.title == "Weekly (7 day)")
        #expect(state.ledger(current: "me") == [UsageText.nothingFromKore])
        state.step(-1)
        #expect(state.picked == "Session (5hr)")
        state.closeExtended()
        // Next time it opens on the limit picked last.
        state.pick("Weekly (7 day)")
        state.openExtended()
        #expect(state.picked == "Weekly (7 day)")
        state.closeExtended()
    }

    /// A limit Kore can't place in a window (Claude's session not begun, a Codex window with no
    /// reset or length) gets no share: the ledger says so in a line, never a spinner for good.
    @Test(arguments: ["claude", "codex"]) func aLimitWithNoShareSaysWhyOnceWorkedOut(_ shape: String) async throws {
        let state = UsageState()
        let reset = Self.now.addingTimeInterval(86400)
        let (first, second, week) = shape == "claude"
            ? ("Session (5hr)", "Weekly Fable", "Weekly (7 day)") : ("5h limit", "Weekly limit · Spark", "Weekly limit")
        let reading = PlanReading(
            account: PlanAccount(plan: "Plan", email: "a@example.com", access: .plan),
            limits: PlanLimits(bars: [
                PlanLimit(title: first, used: 0, resetsAt: nil, window: shape == "claude" ? 5 * 3600 : nil, idle: shape == "claude" ? true : nil),
                PlanLimit(title: second, used: 18, resetsAt: shape == "claude" ? reset : nil, window: shape == "claude" ? nil : 7 * 86400),
                PlanLimit(title: week, used: 77, resetsAt: reset, window: 7 * 86400),
            ]))
        // As `KoreUsage` works it out: only the limit with a window and a reset.
        let shares = KoreShares(at: Self.now, limits: [week: KoreShare(used: 77, kore: 47, chats: [ChatShare(id: "a", points: 47)])])
        state.open(provider: "test-\(UUID())", read: { reading }, useReset: { _, _ in .reset }, shares: { _ in shares })
        for _ in 0..<100 where state.shares == nil { try await Task.sleep(for: .milliseconds(10)) }
        // The limit picked last is shared by the suite's tests: this one's picks run without a
        // pause and end on the first limit, as the others expect.
        state.openExtended()
        state.pick(week)
        #expect(state.ledger(current: nil).first == "In Kore · ~47%")
        state.pick(second)
        #expect(state.ledger(current: nil) == [UsageText.noBreakdown])
        state.pick(first)
        #expect(state.ledger(current: nil) == [UsageText.nothingFromKore])
        state.closeExtended()
    }

    /// An open whose read fails shows the reading kept from before ("as of"): its breakdown is
    /// worked out again from this Mac's files, and when none can be, the ledger says so.
    @Test(arguments: [true, false]) func aKeptReadingGetsItsBreakdownOrALine(_ found: Bool) async throws {
        let state = UsageState()
        let reset = Self.now.addingTimeInterval(86400)
        let reading = PlanReading(
            account: PlanAccount(plan: "Claude Ultra", email: "a@example.com", access: .plan),
            limits: PlanLimits(bars: [PlanLimit(title: "Weekly (7 day)", used: 77, resetsAt: reset, window: 7 * 86400)]))
        let shares = KoreShares(at: Self.now, limits: ["Weekly (7 day)": KoreShare(used: 77, kore: 47, chats: [ChatShare(id: "a", points: 47)])])
        let provider = "test-\(UUID())"
        // The first open's working-out finds nothing (another login's records, then).
        var asked = 0
        let share: @MainActor (PlanReading) async -> KoreShares? = { _ in
            asked += 1
            return asked > 1 && found ? shares : nil
        }
        state.open(provider: provider, read: { reading }, useReset: { _, _ in .reset }, shares: share)
        for _ in 0..<100 where asked == 0 { try await Task.sleep(for: .milliseconds(10)) }
        state.close()
        state.open(provider: provider, read: { throw UsageUnavailable() }, useReset: { _, _ in .reset }, shares: share)
        for _ in 0..<100 where asked < 2 { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<10 { await Task.yield() }
        #expect(state.reading == reading)
        state.openExtended()
        #expect(state.ledger(current: nil) == (found ? ["In Kore · ~47%", "Untitled chat · ~47%", "Outside Kore · ~30%"] : [UsageText.noBreakdown]))
        state.closeExtended()
    }

    /// Between an open and its read landing, a kept reading's ledger spins: its share may still
    /// come (worked out after the read). It never reads "No breakdown" first and then flips.
    @Test(arguments: [true, false]) func theLedgerWaitsForTheReadBeforeSayingThereIsNone(_ readWorks: Bool) async throws {
        let state = UsageState()
        let reset = Self.now.addingTimeInterval(86400)
        let reading = PlanReading(
            account: PlanAccount(plan: "Claude Ultra", email: "a@example.com", access: .plan),
            limits: PlanLimits(bars: [PlanLimit(title: "Weekly (7 day)", used: 77, resetsAt: reset, window: 7 * 86400)]))
        let shares = KoreShares(at: Self.now, limits: ["Weekly (7 day)": KoreShare(used: 77, kore: 47, chats: [ChatShare(id: "a", points: 47)])])
        let provider = "test-\(UUID())"
        var asked = 0
        let share: @MainActor (PlanReading) async -> KoreShares? = { _ in
            asked += 1
            return asked > 1 ? shares : nil
        }
        // A first open keeps the reading, with no share for it.
        state.open(provider: provider, read: { reading }, useReset: { _, _ in .reset }, shares: share)
        for _ in 0..<100 where asked == 0 { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<10 { await Task.yield() }
        #expect(!state.sharing)
        state.close()
        // The next open's read is held; the extended view opens on the kept reading meanwhile.
        let (gate, release) = AsyncStream<Void>.makeStream()
        let held: @MainActor () async throws -> PlanReading = {
            for await _ in gate { break }
            if readWorks { return reading }
            throw UsageUnavailable()
        }
        state.open(provider: provider, read: held, useReset: { _, _ in .reset }, shares: share)
        state.openExtended()
        #expect(state.extended && state.reading == reading)
        try await Task.sleep(for: .milliseconds(30))
        #expect(state.sharing)
        #expect(state.ledger(current: nil) == [])
        release.finish()
        for _ in 0..<100 where asked < 2 || state.sharing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(state.ledger(current: nil) == ["In Kore · ~47%", "Untitled chat · ~47%", "Outside Kore · ~30%"])
        state.closeExtended()
    }

    /// A box's chats are their own rows, the box named where a folder goes, and under In Kore a
    /// line for what came through each box; this chat's row, on a box, reads "This chat".
    @Test func theLedgerNamesBoxChatsAndSumsEachBox() async throws {
        let state = UsageState()
        let reading = PlanReading(
            account: PlanAccount(access: .plan),
            limits: PlanLimits(bars: [PlanLimit(title: "Weekly (7 day)", used: 40, resetsAt: Self.now.addingTimeInterval(3600), window: 7 * 86400)]))
        var basecamp = ChatShare(id: "mybox/c1", points: 9, box: "mybox")
        basecamp.title = "ComplianceOS basecamp"
        let shares = KoreShares(
            at: Self.now,
            limits: [
                "Weekly (7 day)": KoreShare(
                    used: 40, kore: 20, chats: [basecamp, ChatShare(id: "a", points: 6), ChatShare(id: "mybox/c2", points: 5, box: "mybox")])
            ])
        state.open(provider: "test-\(UUID())", read: { reading }, useReset: { _, _ in .reset }, shares: { _ in shares })
        for _ in 0..<100 where state.shares == nil { try await Task.sleep(for: .milliseconds(10)) }
        state.openExtended()
        state.named(["a": "Fix the race"])
        #expect(
            state.ledger(current: "mybox/c2") == [
                "In Kore · ~20%", "This Mac ~6% · mybox ~14%", "ComplianceOS basecamp · mybox · ~9%", "Fix the race · ~6%", "This chat · mybox · ~5%",
                "Outside Kore · ~20%",
            ])
        state.closeExtended()
    }

    @Test func resetsReadInTheLargestUnit() {
        let later = { (seconds: Double) in UsageText.resets(Self.now.addingTimeInterval(seconds), now: Self.now) }
        #expect(later(3 * 3600 - 300) == "Resets in 3h")
        #expect(later(12 * 60) == "Resets in 12m")
        #expect(later(6 * 86400 + 4 * 3600) == "Resets in 6d")
        #expect(later(59 * 60 + 50) == "Resets in 1h")
        #expect(later(30) == "Resets soon")
        #expect(later(-600) == "Resets soon")
        #expect(UsageText.resets(nil, now: Self.now) == "")
    }

    @Test func aReadingUnderAMinuteOldHasNoStamp() {
        let read = { (ago: Double) in UsageText.stamp(Self.now.addingTimeInterval(-ago), now: Self.now) }
        #expect(read(50) == nil)
        #expect(read(4 * 60 + 10) == "as of 4 min ago")
        #expect(read(2 * 3600 + 60) == "as of 2 h ago")
        #expect(read(3 * 86400) == "as of 3 d ago")
        #expect(UsageText.stamp(nil, now: Self.now) == nil)
    }

    @Test func aRowsResetIsShort() {
        let later = { (seconds: Double) in UsageText.resetsShort(Self.now.addingTimeInterval(seconds), now: Self.now) }
        #expect(later(12 * 60) == "12m")
        #expect(later(3 * 3600 - 300) == "3h")
        #expect(later(6 * 86400 + 4 * 3600) == "6d")
        #expect(later(30) == "now")
        #expect(later(-600) == "now")
        #expect(UsageText.resetsShort(nil, now: Self.now) == "")
    }

    @Test func aRowsTooltipIsTheResetsClockTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let locale = Locale(identifier: "en_US")
        // 2027-01-15 08:00 UTC, a Friday.
        let at = { (seconds: Double) in
            UsageText.resetsAt(Self.now.addingTimeInterval(seconds), now: Self.now, calendar: calendar, locale: locale)
                .replacingOccurrences(of: "\u{202F}", with: " ")
        }
        #expect(at(2 * 3600 + 600) == "Resets today 10:10 AM")
        #expect(at(6 * 86400 + 3600) == "Resets Thu 9:00 AM")
        #expect(at(26 * 86400) == "Resets Feb 10")
        #expect(UsageText.resetsAt(nil, now: Self.now) == "")
    }

    @Test func titlesLoseTheirWindowAndTheWordLimit() {
        #expect(UsageText.label("Session (5hr)") == "Session")
        #expect(UsageText.label("Weekly (7 day)") == "Weekly")
        #expect(UsageText.label("Weekly Fable") == "Weekly Fable")
        #expect(UsageText.label("5h limit") == "5h")
        #expect(UsageText.label("Weekly limit · gpt-6-luna") == "Weekly · gpt-6-luna")
        #expect(UsageText.label("Limit") == "Limit")
        #expect(UsageText.label("Limit · gpt-6-luna") == "Limit · gpt-6-luna")
    }

    @Test func fillTurnsAsTheLimitNears() {
        #expect(Theme.usageFill(0.79) == Theme.accent)
        #expect(Theme.usageFill(0.8) == Theme.warning)
        #expect(Theme.usageFill(0.99) == Theme.warning)
        #expect(Theme.usageFill(1) == Theme.danger)
    }

    @Test func theAccountLeavesOutAPersonalOrg() {
        let account = { (org: String?) in UsageText.who(PlanAccount(email: "you@example.com", organization: org, access: .plan)) }
        #expect(account("Acme Labs") == "you@example.com · Acme Labs")
        #expect(account(nil) == "you@example.com")
        #expect(account("") == "you@example.com")
        #expect(account("you@example.com") == "you@example.com")
        #expect(account("You@Example.com's Organization") == "you@example.com")
        #expect(account("you@example.com\u{2019}s organization") == "you@example.com")
        #expect(UsageText.who(PlanAccount(organization: "Acme Labs", access: .plan)) == "Acme Labs")
        #expect(UsageText.who(PlanAccount(access: .plan)) == "")
    }

    @Test func theExtrasLine() {
        let extras = [PlanExtra("Credits", "47,162"), PlanExtra(nil, "2 full resets available")]
        #expect(UsageText.extras(extras) == "Credits 47,162 · 2 full resets available")
    }

    @Test func aFullResetSaysWhenItExpires() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let locale = Locale(identifier: "en_US")
        // 2027-01-15 08:00 UTC, a Friday.
        let plain = { (text: String) in text.replacingOccurrences(of: "\u{202F}", with: " ") }
        let expires = { (seconds: Double) in
            plain(UsageText.expires(Self.now.addingTimeInterval(seconds), now: Self.now, calendar: calendar, locale: locale))
        }
        let at = { (seconds: Double) in
            plain(UsageText.expiresAt(Self.now.addingTimeInterval(seconds), now: Self.now, calendar: calendar, locale: locale))
        }
        #expect(expires(45 * 60) == "Expires in 45m")
        #expect(expires(20 * 3600) == "Expires in 20h")
        #expect(expires(6 * 86400 + 3600) == "Expires in 6d")
        #expect(expires(30) == "Expires soon")
        #expect(expires(8 * 86400 + 3600) == "Expires Jan 23, 9:00 AM")
        #expect(expires(400 * 86400) == "Expires Feb 19, 2028, 8:00 AM")
        #expect(at(6 * 86400 + 3600) == "Expires Thu, Jan 21, 9:00 AM")
        #expect(UsageText.expires(nil, now: Self.now) == "Does not expire")
        #expect(UsageText.expires(PlanReset.unreadable, now: Self.now) == "Expiration unavailable")
        #expect(UsageText.expiresAt(nil, now: Self.now) == "Does not expire")
        #expect(UsageText.expiresAt(PlanReset.unreadable, now: Self.now) == "Expiration unavailable")
    }

    @Test func aFullResetSaysWhatCameOfIt() {
        #expect(UsageText.said(.reset) == nil)
        #expect(UsageText.said(.nothingToReset) == "Your usage does not need a reset right now.")
        #expect(UsageText.said(.other("later")) == "Couldn't reset usage. Please try again.")
        #expect(UsageText.resetFailed(UsageUnavailable()) == "Couldn't reset usage: this chat has no account to read")
    }

    @Test func theWordingForEachCLI() {
        #expect(ProviderDescriptor.codex.usage.signedOut == "Codex isn't signed in. Sign in from Account in the / menu.")
        #expect(ProviderDescriptor.codex.usage.failed(nil) == "Couldn't read limits from Codex.")
        #expect(
            ProviderDescriptor.codex.usage.failed("Rate limits are unavailable")
                == "Couldn't read limits from Codex: Rate limits are unavailable")
        #expect(PlanReading.reason(of: UsageUnavailable()) == "this chat has no account to read")
        #expect(ProviderDescriptor.codex.usage.resetsCaption == "Reset your current usage limits")
        #expect(ProviderDescriptor.claude.usage.resetsCaption == nil)
    }

    // MARK: The / menu entry

    static let compact = SlashCommand(name: "compact", description: "", hint: "", kind: .command)
    static let cliUsage = SlashCommand(name: "usage", description: "the CLI's own", hint: "", kind: .command)
    static let pdf = SlashCommand(name: "pdf", description: "", hint: "", kind: .skill)

    func names(_ sigil: Character, _ query: String) -> [String] {
        SlashCommand.matches([Self.compact, Self.cliUsage, Self.pdf], sigil: sigil, query: query).map(\.label)
    }

    @Test func usageIsFirstOnABareSlashInPlaceOfTheCLIs() {
        #expect(names("/", "") == ["Usage", "Account", "/compact", "$pdf"])
        #expect(SlashCommand.matches([Self.cliUsage], sigil: "/", query: "").map(\.kind) == [.kore, .kore])
    }

    @Test func usageIsFoundByItsNameAndItsOtherWords() {
        #expect(names("/", "us") == ["Usage"])
        #expect(names("/", "lim") == ["Usage"])
        #expect(names("/", "sag") == ["Usage"])
        #expect(names("/", "co") == ["/compact", "Account"])
    }

    @Test func aDollarListsSkillsAlone() {
        #expect(names("$", "") == ["$pdf"])
        #expect(names("$", "us") == [])
    }
}
