import Foundation
import HostClient
import KoreCore
import Testing
import src
@testable import KoreUI

/// This clone's own domains (`testDomain`): another clone's test run can't clear them.
private let arsenalMemoryTestsDomain = testDomain("arsenal-memory-tests")

@MainActor
@Suite("Arsenal tiers kept across restarts", .serialized)
struct ArsenalMemoryTests {
    /// Set in each test's own body: another suite may swap the shared defaults between a suite's
    /// init and its test, but not within a synchronous main-actor body.
    static func fresh() {
        ArsenalMemory.defaults = UserDefaults(suiteName: arsenalMemoryTestsDomain)!
        ArsenalMemory.clear()
    }

    @Test func keptByCLIAndSessionUntilOff() {
        Self.fresh()
        ArsenalMemory.keep(.drive, under: "claude:s1")
        ArsenalMemory.keep(.watch, under: "codex:s1")
        #expect(ArsenalMemory.tier(key: "claude:s1") == .drive)
        #expect(ArsenalMemory.tier(key: "codex:s1") == .watch)
        ArsenalMemory.keep(.own, under: "claude:s1")
        #expect(ArsenalMemory.tier(key: "claude:s1") == .own)
        ArsenalMemory.keep(nil, under: "claude:s1")
        #expect(ArsenalMemory.tier(key: "claude:s1") == nil)
        #expect(ArsenalMemory.tier(key: "codex:s1") == .watch)
    }

    @Test func aRenamedSessionLetsTheOldKeyGo() {
        Self.fresh()
        let kept = ArsenalMemory.keep(.drive, under: "claude:old")
        ArsenalMemory.keep(.drive, under: "claude:new", replacing: kept)
        #expect(ArsenalMemory.tier(key: "claude:old") == nil)
        #expect(ArsenalMemory.tier(key: "claude:new") == .drive)
    }

    @Test func survivesANewProcessReadingTheSameDefaults() {
        Self.fresh()
        ArsenalMemory.keep(.own, under: "claude:s2")
        // What a restarted Kore reads: the same domain, read afresh.
        let reread = UserDefaults(suiteName: arsenalMemoryTestsDomain)!
        #expect((reread.array(forKey: ArsenalMemory.defaultsKey) as? [[String]])?.contains(["claude:s2", "own"]) == true)
    }

    /// Device, the top tier, is kept and read back as itself, by its wire id.
    @Test func deviceIsKeptAsItself() {
        Self.fresh()
        ArsenalMemory.keep(.device, under: "codex:s3")
        #expect(ArsenalMemory.tier(key: "codex:s3") == .device)
        let reread = UserDefaults(suiteName: arsenalMemoryTestsDomain)!
        #expect((reread.array(forKey: ArsenalMemory.defaultsKey) as? [[String]])?.contains(["codex:s3", "device"]) == true)
        #expect(ArsenalTier.device.title == "Device" && ArsenalTier.device.built)
        #expect(ArsenalTier.allCases.filter(\.built) == [.watch, .own, .drive, .device])
    }

    @Test func stopAgentControlForgetsEveryChat() {
        Self.fresh()
        ArsenalMemory.keep(.drive, under: "claude:a")
        ArsenalMemory.keep(.watch, under: "codex:b")
        ArsenalMemory.clear()
        #expect(ArsenalMemory.tier(key: "claude:a") == nil && ArsenalMemory.tier(key: "codex:b") == nil)
    }

    @Test func theOldestGiveWayPastTheLimit() {
        Self.fresh()
        for n in 0...ArsenalMemory.limit { ArsenalMemory.keep(.watch, under: "claude:\(n)") }
        #expect(ArsenalMemory.tier(key: "claude:0") == nil)
        #expect(ArsenalMemory.tier(key: "claude:\(ArsenalMemory.limit)") == .watch)
    }

    /// S8: once a box's copies here are gone, its chats' tiers and openers aren't kept here again.
    @Test func aRetiredBoxsChatsKeepNothingHere() throws {
        Self.fresh()
        let defaults = ArsenalMemory.defaults
        let keys = [BoxLayoutSwitch.cutoverPrefix + "mybox", "boxOpeners.mybox", "boxOpeners.other"]
        for key in keys { defaults.removeObject(forKey: key) }
        defer { for key in keys { defaults.removeObject(forKey: key) } }
        let cutover = BoxLayoutSwitch.Cutover(generation: 2, at: Date(), retired: true)
        defaults.set(try JSONEncoder().encode(cutover), forKey: BoxLayoutSwitch.cutoverPrefix + "mybox")
        #expect(ArsenalMemory.keep(.own, under: "box:mybox:c1") == nil && ArsenalMemory.tier(key: "box:mybox:c1") == nil)
        ArsenalMemory.keep(.own, under: "box:other:c1")
        ArsenalMemory.keep(.own, under: "claude:s1")
        #expect(ArsenalMemory.tier(key: "box:other:c1") == .own && ArsenalMemory.tier(key: "claude:s1") == .own)
        BoxOpeners.keep(ArsenalOpener(by: "k-lead", turn: nil), id: "c1", alias: "mybox", defaults: defaults)
        BoxOpeners.keep(ArsenalOpener(by: "k-lead", turn: nil), id: "c1", alias: "other", defaults: defaults)
        #expect(BoxOpeners.all("mybox", defaults: defaults).isEmpty && BoxOpeners.all("other", defaults: defaults).count == 1)
    }

    /// The note is a text block of its own before the user's, and where blocks are read as one text
    /// it ends its own line: it can't run into what the user typed.
    @Test func claudesNoteEndsItsOwnLine() {
        Self.fresh()
        let note = KoreReach.note(tier: "Workspace", chat: "1a2b3c4d")
        let blocks = [ClaudeBackend.noteBlock(note), .object(["type": "text", "text": .string("how long will it take?")])]
        let joined = blocks.compactMap { $0["text"]?.string }.joined()
        #expect(joined == note + "\n\nhow long will it take?")
        #expect(KoreReach.isNote(blocks[0]["text"]?.string ?? ""))
    }
}
