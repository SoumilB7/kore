import AgentTools
import Foundation
import KoreCore
import KoreModel
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14 S7: Arsenal's commands are written once (`ArsenalCommands`) and kore-host is one of its
/// hosts; a call goes by who owns what it names, never by whether a Mac is linked (INV-5).
@Suite("replica S7, one Arsenal on the box", .serialized, .ownClock, .timeLimit(.minutes(1)))
@MainActor
struct ArsenalHostS7Tests {
    let s6c = ReplicaS6cTests()

    /// Every command is the shared code's or one a host answers from its own model, never both
    /// and never neither: a new command fails here until it's placed.
    @Test func everyCommandIsSharedOrAHostsOwn() {
        let own = Set(ArsenalOwnCommand.allCases.map(\.command.name))
        let commands: [AgentCommand] = [
            .whoami, .caps, .chats, .cards, .show, .read, .options, .rename, .model, .effort, .mode, .fast, .planAllow, .compact, .autoCompact, .stop, .answer,
        ]
        let shared = Set(commands.map(\.name))
        #expect(own.isDisjoint(with: shared))
        #expect(own.union(shared) == Set(AgentCommand.all.map(\.name)), "\(Set(AgentCommand.all.map(\.name)).subtracting(own.union(shared)))")
    }

    /// Who answers is the same with a Mac linked or not: the box's chats here, another device's
    /// the Mac's, the chat list both. With no Mac, the Mac's are refused with why.
    @Test func aCallGoesByWhoOwnsItsTarget() async throws {
        let rig = try s6c.rig()
        defer { rig.finish() }
        let lead = try s6c.new(rig)
        let other = try s6c.new(rig)
        rig.host.arsenalSaid("device", until: Int64((Date().timeIntervalSince1970 + 3600) * 1000), lead)
        let short = AgentRefs.short(other.id)
        #expect(rig.host.owner(lead, "kore_whoami", [:]) == .here)
        #expect(rig.host.owner(lead, "kore_list_chats", [:]) == .both)
        #expect(rig.host.owner(lead, "kore_read_chat", ["chat": short]) == .here)
        #expect(rig.host.owner(lead, "kore_set_model", ["chat": short, "to": "haiku"]) == .here)
        #expect(rig.host.owner(lead, "kore_show_tab", ["chat": short]) == .mac)
        // A chat no box chat is, named by a Device caller: the Mac's; none linked, refused with why.
        #expect(rig.host.owner(lead, "kore_read_chat", ["chat": "zz99zz"]) == .mac)
        let refused = rig.host.unlinked(lead, "kore_read_chat", ["chat": "zz99zz"])
        #expect(refused.code == AgentCode.noChat.rawValue && refused.text.contains("Kore on the Mac isn't connected"), "\(refused.text)")
        #expect(rig.host.unlinked(lead, "kore_show_tab", ["chat": short]).text == HostDaemon.notConnected)
        // The list with no Mac: the box's part, answered here.
        let listed = await s6c.call(rig, lead, "kore_list_chats")
        let ids = (listed.data["chats"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        #expect(listed.ok && Set(ids) == [lead.id, other.id], "\(listed)")
    }

    /// At Off the Mac decides (its tier may be newer); with none linked, the box's own refusal,
    /// and a reminder on the chat itself is said plainly.
    @Test func atOffTheMacDecidesAndTheBoxRefusesWithoutIt() async throws {
        let rig = try s6c.rig()
        defer { rig.finish() }
        let lead = try s6c.new(rig)
        #expect(rig.host.owner(lead, "kore_list_chats", [:]) == .mac)
        let off = rig.host.unlinked(lead, "kore_list_chats", [:])
        #expect(off.code == AgentCode.denied.rawValue && off.text == AgentTools.offLine(box: true))
        #expect(rig.host.owner(lead, "kore_remind", ["after": "45m"]) == .mac, "before the box keeps reminders")
        #expect(rig.host.unlinked(lead, "kore_remind", ["after": "45m"]).text == HostDaemon.remindLine)
    }

    /// The chat list read across devices: the box's rows first, then the Mac's it hasn't, each
    /// once; the Mac's reports kept.
    @Test func theListIsTheBoxsThenTheMacsItHasnt() throws {
        let here: AgentTools.Object = [
            "chats": [["id": "b1", "title": "box one"], ["id": "b2", "title": "box two"]],
            "windows": [["name": "app", "folder": "box:~/app"]],
        ]
        let mac = AgentTools.withReports(
            AgentTools.text([
                "chats": [["id": "b1", "title": "stale"], ["id": "m1", "title": "mac one"]],
                "windows": [["name": "app", "folder": "box:~/app"], ["name": "kore", "folder": "~/kore"]],
            ]), ["“Lead” (abc123) ended its turn"])
        let merged = HostDaemon.merged(here, mac: mac)
        let object = try #require((try? JSONSerialization.jsonObject(with: Data(AgentTools.withoutReports(merged).utf8))) as? AgentTools.Object)
        let chats = (object["chats"] as? [AgentTools.Object] ?? []).map { "\($0["id"] ?? "") \($0["title"] ?? "")" }
        #expect(chats == ["b1 box one", "b2 box two", "m1 mac one"])
        #expect((object["windows"] as? [AgentTools.Object] ?? []).count == 2)
        #expect(AgentTools.reportLines(inNote: merged) == ["“Lead” (abc123) ended its turn"])
        // A Mac's answer that can't be read: the box's part alone.
        let alone = try #require((try? JSONSerialization.jsonObject(with: Data(HostDaemon.merged(here, mac: "no").utf8))) as? AgentTools.Object)
        #expect((alone["chats"] as? [AgentTools.Object])?.count == 2)
    }

    /// The box answers through the shared code: a change it runs keeps its record, as a client's
    /// change does (the host's part of `ArsenalCommands.change`).
    @Test func aSharedChangeKeepsTheBoxsRecord() async throws {
        let rig = try s6c.rig()
        defer { rig.finish() }
        let lead = try s6c.new(rig)
        rig.host.arsenalSaid("own", lead)
        let point = await s6c.call(rig, lead, "kore_set_compact", ["point": "70"])
        #expect(point.ok, "\(point.message)")
        #expect(lead.record.autoCompact == 70)
        let renamed = await s6c.call(rig, lead, "kore_rename", ["to": "Lead"])
        #expect(renamed.ok && lead.title == "Lead", "\(renamed.message)")
        let gone = await s6c.call(rig, lead, "kore_read_chat", ["chat": "nothing-like-it"])
        #expect(!gone.ok && gone.message == "No open chat matches \u{201C}nothing-like-it\u{201D}.")
    }
}
