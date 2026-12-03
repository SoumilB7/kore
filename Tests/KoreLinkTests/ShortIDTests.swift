import AgentTools
import Foundation
import LinkProtocol
import Testing

/// Short ids (the owner via Kore-main, 2026-12-03): Codex's thread ids are UUIDv7s, whose first 8
/// letters are the millisecond they were made, so chats started together shared a short id. A
/// UUIDv7's short id comes from its random end; any short id a list would show twice is lengthened;
/// the old start still names a chat when only one has it, and names none when several do.
@Suite("Short ids")
struct ShortIDTests {
    /// A UUIDv7 made at `ms`, its random part from `random`.
    static func uuid7(ms: UInt64, _ random: inout some RandomNumberGenerator) -> String {
        var bytes = (0..<16).map { _ in UInt8.random(in: 0...255, using: &random) }
        for i in 0..<6 { bytes[i] = UInt8((ms >> (8 * UInt64(5 - i))) & 0xff) }
        bytes[6] = 0x70 | (bytes[6] & 0x0f)
        bytes[8] = 0x80 | (bytes[8] & 0x3f)
        let hex = Array(bytes.map { String(format: "%02x", $0) }.joined())
        return [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(hex[$0]) }.joined(separator: "-")
    }

    /// Repeatable: a seeded generator (SplitMix64).
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// 200 chats started within one second, 40 of them in the same millisecond.
    static func batch() -> [String] {
        var random = Seeded(state: 0x5EED)
        let start: UInt64 = 1_796_400_000_000
        return (0..<200).map { uuid7(ms: start + UInt64($0 < 40 ? 0 : $0 * 4), &random) }
    }

    @Test func idsMadeWithinASecondShareTheirStartButNotTheirShortIds() {
        let ids = Self.batch()
        #expect(ids.allSatisfy(ShortID.isTimeOrdered))
        // The old short ids: all the same (a UUIDv7's first 8 change every 65 seconds).
        #expect(Set(ids.map { $0.prefix(8) }).count == 1)
        let shorts = ShortID.each(ids)
        #expect(Set(shorts).count == ids.count)
        #expect(shorts.allSatisfy { $0.count == ShortID.length })
        // Without the list to hand, the same (none of these needed more).
        #expect(ids.map(ShortID.of) == shorts)
    }

    @Test func eachShortIdNamesItsChatAndNoOther() {
        let ids = Self.batch()
        let sessions = ids.map { (id: $0, title: "Chat", archived: false) }
        for (id, short) in zip(ids, ShortID.each(ids)) {
            #expect(ShortID.matches(short, in: ids) == [id])
            #expect(AgentRefs.resolvePast(short, sessions: sessions) == .session(id))
            #expect(AgentRefs.resolvePast(short.uppercased(), sessions: sessions) == .session(id))
            #expect(AgentRefs.resolvePast(id, sessions: sessions) == .session(id))
        }
    }

    @Test func theSharedStartNamesNoneAndSaysWhichItCouldBe() {
        let ids = Self.batch()
        let sessions = ids.map { (id: $0, title: "Chat", archived: false) }
        let start = String(ids[0].prefix(8))
        guard case .ambiguous(let candidates) = AgentRefs.resolvePast(start, sessions: sessions) else {
            Issue.record("the shared start named one chat")
            return
        }
        #expect(Set(candidates) == Set(ids))
        // Too short to name anything by its end or start.
        #expect(AgentRefs.resolvePast(String(ShortID.of(ids[0]).suffix(5)), sessions: sessions) == .none)
    }

    @Test func theOldStartStillNamesAChatWhenItsTheOnlyOne() {
        var random = Seeded(state: 7)
        let lone = Self.uuid7(ms: 1_796_400_000_000, &random)
        let other = Self.uuid7(ms: 1_796_500_000_000, &random)
        let sessions = [lone, other].map { (id: $0, title: "Chat", archived: false) }
        #expect(AgentRefs.resolvePast(String(lone.prefix(8)), sessions: sessions) == .session(lone))
        #expect(AgentRefs.resolvePast(ShortID.of(lone), sessions: sessions) == .session(lone))
    }

    @Test func twoTheSameAtTheEndAreLengthenedUntilEachIsItsOwn() {
        let a = "019a2f00-0000-7000-8000-0000deadbeef"
        let b = "019a2f00-0000-7000-8000-1111deadbeef"
        #expect(ShortID.of(a) == ShortID.of(b))
        let shorts = ShortID.each([a, b])
        #expect(shorts == ["0000deadbeef", "1111deadbeef"])
        #expect(ShortID.matches(shorts[0], in: [a, b]) == [a])
        #expect(AgentRefs.short(a, among: [a, b]) == "0000deadbeef")
    }

    @Test func otherIdsKeepTheirFirstEight() {
        let claude = "5e55f00d-1111-4222-8333-444455556666"
        #expect(!ShortID.isTimeOrdered(claude))
        #expect(ShortID.of(claude) == "5e55f00d" && AgentRefs.short(claude) == "5e55f00d")
        #expect(ShortID.of("SCRIPTED-codex-1") == "scripted")
        #expect(!ShortID.isTimeOrdered("scripted-codex-1"))
        // A Claude id's end never names it: only its start does.
        #expect(!ShortID.names("55556666", claude))
        #expect(ShortID.names("5e55f0", claude))
    }

    @Test func aLiveChatNamedByIdTakesTheNewShortIdAndTheOld() {
        var random = Seeded(state: 11)
        let ids = (0..<3).map { _ in Self.uuid7(ms: 1_796_400_000_000, &random) }
        let chats = ids.map { (id: $0, title: "Box chat") }
        for id in ids {
            #expect(AgentRefs.resolveID(ShortID.of(id), chats: chats) == .chat(id))
            #expect(AgentRefs.resolve(ShortID.of(id), chats: chats, own: nil) == .chat(id))
        }
        #expect(AgentRefs.resolveID(String(ids[0].prefix(8)), chats: chats) == .ambiguous(ids))
    }

    /// One helper makes every short id (Verifier via Kore-main, 2026-12-03): a first-8 cut written
    /// inline anywhere in Sources fails here. A random token (`UUID().uuidString`) is fine; any other
    /// `prefix(8)` that isn't an id says so on its line (`// not a short id`, or `old start` where
    /// a storyline types the old form on purpose).
    @Test func noShortIdIsCutInlineOutsideTheHelper() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let walk = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var inline: [String] = []
        var read = 0
        for case let file as URL in walk where file.pathExtension == "swift" && file.lastPathComponent != "ShortID.swift" {
            read += 1
            let text = try String(contentsOf: file, encoding: .utf8)
            for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                guard line.contains("prefix(8)") || line.contains("prefix(ShortID.length)") else { continue }
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                if line.contains("UUID().uuidString") || line.contains("not a short id") || line.contains("old start") { continue }
                inline.append("\(file.path.replacingOccurrences(of: sources.path + "/", with: "")):\(n + 1)")
            }
        }
        #expect(read > 100, "Sources not found at \(sources.path)")
        #expect(inline.isEmpty, "short ids cut inline, use ShortID.of / Chat.shortID: \(inline)")
    }
}
