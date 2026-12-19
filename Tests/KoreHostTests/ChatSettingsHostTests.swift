import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("kore-host, a chat's settings carried", .serialized)
@MainActor
struct ChatSettingsHostTests {
    func rig() throws -> HostRig {
        let rig = try HostRig()
        rig.host.sessionEnv = ["HOME": rig.root.path, "CLAUDE_CONFIG_DIR": rig.root.appendingPathComponent("boxclaude").path]
        try FileManager.default.createDirectory(at: rig.root.appendingPathComponent(".config/claude-accounts/work"), withIntermediateDirectories: true)
        try rig.host.start()
        return rig
    }

    func apply(_ rig: HostRig, _ kind: ControlKind, _ args: ControlArgs, _ control: GrantControl) async throws -> LinkMessage.Result {
        var later: LinkMessage.Result?
        if let now = rig.host.apply(.control(kind, args), id: kind.rawValue, control: control, reply: { later = $0 }) { return now }
        try await until { later != nil }
        return later!
    }

    @Test(arguments: ["claude", "codex"])
    func aForkOnTheBoxTakesItsOriginalsSettings(_ cli: String) async throws {
        let rig = try rig()
        defer { rig.finish() }
        let backend = StreamStandIn()
        rig.host.services.backend = { _, _ in backend }
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: "haiku", effort: "low"))
        if cli == "claude" { hc.setAccount("work") }
        hc.setAutoCompact(70)
        hc.carry(ChatSettings(fast: true, plan: true, planAllow: true))
        rig.host.arsenalSaid("own", hc)
        #expect(rig.host.apply(.send(chatId: hc.id, text: "plan it"), id: "s1", control: .act) { _ in }?.ok == true)
        try await until { hc.chat?.transcriptView.entries.contains { $0.kind == .answer } == true && hc.chat?.isBusy == false }
        let chat = try #require(hc.chat)
        #expect(chat.launchFastMode == true && chat.controls.planAllow && chat.controls.planMode == (cli == "codex"))
        let message = try #require(chat.transcriptView.entries.first { $0.kind == .user })

        let fork = try await apply(rig, .chatFork, ControlArgs(chatId: hc.id, entryId: message.id.uuidString), .full)
        let made = try #require(fork.chatId.flatMap(rig.host.chat))
        #expect(made.record.account == (cli == "claude" ? "work" : nil) && made.record.autoCompact == 70 && made.arsenal == "own")
        #expect(made.record.fast == true && made.record.planAllow == true && made.record.planMode == (cli == "codex" ? true : nil))
        #expect(made.record.modelId == "haiku")
        #expect(made.record.effort == "low")
        #expect(made.record.draft == "plan it")
        let live = made.live(services: rig.host.services)
        #expect(live.launchFastMode == true && live.controls.planAllow && live.context.autoCompactAt == 70)
        #expect(live.controls.planMode == (cli == "codex"))

        let acted = try await apply(rig, .chatFork, ControlArgs(chatId: hc.id, entryId: message.id.uuidString), .act)
        let plain = try #require(acted.chatId.flatMap(rig.host.chat))
        #expect(plain.arsenal == nil && plain.record.autoCompact == 70 && plain.record.fast == true && plain.record.planAllow == true)
        #expect(plain.record.account == (cli == "claude" ? "work" : nil))
    }

    @Test(arguments: ["claude", "codex"])
    func everySettingANewChatIsGivenComesBackFromIt(_ cli: String) throws {
        let rig = try rig()
        defer { rig.finish() }
        let given = ChatSettings(
            modelId: "haiku", effort: "low", mode: "default", fast: true, plan: true, planAllow: true, autoCompact: 70, login: "work",
            arsenal: "own", draft: "carried text", at: 5, changed: true, modeCeiling: 2, contextUsed: 1000, contextWindow: 200_000,
            reminder: LinkReminder(at: 4_000_000_000_000, note: "check back"))
        let hc = try #require(
            rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: given.modelId, mode: given.mode, effort: given.effort, settings: given))
        let back = hc.settings
        for setting in ChatSettings.Setting.allCases {
            switch setting {
            case .modelId: #expect(back.modelId == given.modelId)
            case .effort: #expect(back.effort == given.effort)
            case .context: #expect(back.contextUsed == given.contextUsed && back.contextWindow == given.contextWindow)
            case .modeCeiling: #expect(back.modeCeiling == given.modeCeiling)
            case .mode: #expect(back.mode == given.mode)
            case .fast: #expect(back.fast == given.fast)
            case .plan: #expect(back.plan == (cli == "codex" ? given.plan : nil))
            case .planAllow: #expect(back.planAllow == given.planAllow)
            case .autoCompact: #expect(back.autoCompact == given.autoCompact)
            case .opener: #expect(back.opener == nil)
            case .draft: #expect(back.draft == given.draft)
            case .login: #expect(back.login == (cli == "claude" ? given.login : nil))
            case .reminder: #expect(back.reminder == given.reminder)
            case .arsenal: #expect(back.arsenal == given.arsenal)
            case .at, .changed: #expect(back.changed == nil)
            }
        }
    }

    @Test func aCopysContextReadingStaysWithItUntilItsCLIReads() throws {
        let rig = try rig()
        defer { rig.finish() }
        let settings = ChatSettings(modelId: "haiku", effort: "low", contextUsed: 170_000, contextWindow: 200_000)
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku", effort: "low", settings: settings))
        let controls = HostMeta.controls(hc)
        #expect(controls.contextUsed == 170_000 && controls.contextWindow == 200_000 && controls.contextPct == 85)
        #expect(controls.modelId == "haiku" && controls.effort == "low")
        #expect(hc.settings.contextReading?.used == 170_000 && hc.settings.contextWindow == 200_000)
    }

    @Test(arguments: ["claude", "codex"])
    func aFreshForkStartsEmptyAndAWokenOneKeepsItsRing(_ cli: String) throws {
        let rig = try rig()
        defer { rig.finish() }
        rig.host.services.backend = { _, _ in StreamStandIn() }
        let settings = ChatSettings(modelId: "haiku", effort: "low", contextUsed: 170_000, contextWindow: 200_000)
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: cli, modelId: "haiku", effort: "low", settings: settings))
        let chat = hc.live(services: rig.host.services)
        #expect(HostMeta.controls(hc).contextUsed == 170_000)

        let fresh = try #require(rig.host.forked(hc, chat, .fresh, draft: "", arsenal: false, fullAccess: false))
        #expect(HostMeta.controls(fresh).contextUsed == nil && HostMeta.controls(fresh).contextPct == nil)

        let filled = try #require(rig.host.forked(hc, chat, .pending(ForkPoint(from: "s1", at: "u1")), draft: "", arsenal: false, fullAccess: false))
        #expect(HostMeta.controls(filled).contextPct == 85)
        _ = filled.live(services: rig.host.services)
        #expect(HostMeta.controls(filled).contextUsed == 170_000 && HostMeta.controls(filled).contextPct == 85)
    }

    @Test func aReminderGoesWithAMoveAndStaysOnACopy() throws {
        let rig = try rig()
        defer { rig.finish() }
        let due = LinkReminder(at: 1_900_000_000_000, note: "check the deploy", by: "MP [mybox]")
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: "haiku", settings: ChatSettings(draft: "x", reminder: due)))
        #expect(hc.record.reminder == due && hc.settings.reminder == due)
        #expect(hc.settings.withoutDraft.reminder == due && hc.settings.asCopy.reminder == nil && hc.settings.asCopy.draft == nil)
        try hc.saveRecord()
        let meta = try Data(contentsOf: rig.paths.chats.appendingPathComponent(hc.id).appendingPathComponent("meta.json"))
        #expect(try JSONDecoder().decode(ChatRecord.self, from: meta).reminder == due)
        hc.keepReminder(nil)
        #expect(hc.settings.reminder == nil)
        let kept = due.chatReminder
        #expect(kept.note == "check the deploy" && kept.setBy == .chat("MP [mybox]") && LinkReminder(kept) == due)
        #expect(LinkReminder(ChatReminder(at: kept.at)).by == nil)
        #expect(ChatSettings(reminder: due).linkable.reminder == due)
        for odd in [LinkReminder(at: 0), LinkReminder(at: 1, note: "two\nlines"), LinkReminder(at: 1, note: String(repeating: "x", count: 301))] {
            #expect(ChatSettings(reminder: odd).linkable.reminder == nil)
        }
    }

    @Test func aNewChatFallsBackToTheFoldersLoginAndSaysSo() throws {
        let rig = try rig()
        defer { rig.finish() }
        let folder = rig.folder.path
        let gone = try #require(rig.host.newChat(folder: folder, provider: "claude", modelId: nil, settings: ChatSettings(login: "personal")))
        #expect(gone.record.account == nil && gone.carriedNote == "personal isn't signed in here · on main")
        rig.host.accounts.setFolderDefault(folder, "work")
        let fallback = try #require(rig.host.newChat(folder: folder, provider: "claude", modelId: nil, settings: ChatSettings(login: "personal")))
        #expect(fallback.record.account == "work" && fallback.carriedNote == "personal isn't signed in here · on work")
        let main = try #require(rig.host.newChat(folder: folder, provider: "claude", modelId: nil, settings: ChatSettings(login: LinkAccount.main)))
        #expect(main.record.account == nil && main.carriedNote == nil)
        let codex = try #require(rig.host.newChat(folder: folder, provider: "codex", modelId: nil, settings: ChatSettings(login: "work")))
        #expect(codex.record.account == nil && codex.carriedNote == nil)
    }

    @Test func aTierIsCappedToOneTheTargetTakes() {
        let all = Set(LinkPolicy.arsenalTiers)
        #expect(ChatSettings.cap("device", to: all) == "device")
        #expect(ChatSettings.cap("device", to: ["watch", "own", "drive"]) == "drive")
        #expect(ChatSettings.cap("drive", to: ["watch"]) == "watch")
        #expect(ChatSettings.cap("own", to: []) == nil && ChatSettings.cap(nil, to: all) == nil && ChatSettings.cap("full", to: all) == nil)
    }

    @Test func aLinkCarriesOnlyPlainSettings() throws {
        #expect(ChatSettings(modelId: "claude-haiku-4-5", autoCompact: 0, login: "work", arsenal: "device", draft: "x").plain)
        #expect(!ChatSettings(autoCompact: 55).plain && !ChatSettings(arsenal: "full").plain && !ChatSettings(login: "../x").plain)
        #expect(!ChatSettings(draft: String(repeating: "x", count: LinkPolicy.maxText + 1)).plain)
        let commit = ControlArgs(
            sourceId: "s1", provider: "claude", sessionId: "s2", folder: "/w", phase: MovePhase.commit.rawValue, moveId: "abcdefgh-1234",
            settings: ChatSettings(arsenal: "full"))
        #expect(LinkPolicy.checkBox(.chatAdoptCopy, commit, nil, control: .full) != .allow)
        var fine = commit
        fine.settings = ChatSettings(arsenal: "own")
        #expect(LinkPolicy.checkBox(.chatAdoptCopy, fine, nil, control: .full) == .allow)
        let wire = try JSONEncoder().encode(fine)
        #expect(try JSONDecoder().decode(ControlArgs.self, from: wire).settings == fine.settings)
        let fork = ControlArgs(provider: "claude", folder: "/w", settings: ChatSettings(autoCompact: 70, arsenal: "own"))
        #expect(LinkPolicy.checkBox(.chatNew, fork, nil, control: .full) == .allow)
        for settings in [ChatSettings(arsenal: "watch"), ChatSettings(login: "work"), ChatSettings(planAllow: true)] {
            var asked = fork
            asked.settings = settings
            #expect(LinkPolicy.checkBox(.chatNew, asked, nil, control: .standard) == .deny(.deniedControl, "That needs a grant with full control."))
        }
        var ordinary = fork
        ordinary.settings = ChatSettings(fast: true, planAllow: false, autoCompact: 70)
        #expect(LinkPolicy.checkBox(.chatNew, ordinary, nil, control: .standard) == .allow)
        ordinary.settings?.mode = "bypassPermissions"
        #expect(LinkPolicy.checkBox(.chatNew, ordinary, nil, control: .full, levels: ["bypassPermissions": .danger]) != .allow)
        let old = try JSONDecoder().decode(MoveInfo.self, from: Data(#"{"moveId":"m","provider":"claude","sessionId":"s","folders":[],"root":"/","files":[],"gen":0,"modelId":"haiku"}"#.utf8))
        #expect(old.settings == nil && old.modelId == "haiku")
        let result = try JSONDecoder().decode(MoveResult.self, from: Data(#"{"t":"result","id":"1","ok":true,"chatId":"c"}"#.utf8))
        #expect(result.settings == nil && result.chatId == "c")
    }

    @Test func eachSideDecidesItsOwnSinceAndTheClocksNeverMeet() {
        let since: Int64 = 1_000_000
        for mac in [nil, false, true] as [Bool?] {
            #expect(!HostDaemon.boxNewer(boxAt: nil, since: since, macChanged: mac))
            #expect(!HostDaemon.boxNewer(boxAt: since - 5, since: since, macChanged: mac))
        }
        #expect(HostDaemon.boxNewer(boxAt: since + 5, since: since, macChanged: false))
        #expect(!HostDaemon.boxNewer(boxAt: since + 5, since: since, macChanged: true))
        #expect(!HostDaemon.boxNewer(boxAt: Int64.max, since: since, macChanged: true))
        #expect(!HostDaemon.boxNewer(boxAt: since + 5, since: since, macChanged: nil))
    }
}
