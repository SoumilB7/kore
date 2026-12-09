import AgentTools
import Foundation
import Testing

@Suite("kore remind arguments")
struct KoreRemindArgumentsTests {
    typealias Recorder = KoreSendArgumentsTests.Recorder

    @Test func remindSetsClearsAndLists() {
        let set = Recorder()
        #expect(Reads.run("remind", ["--in", "45m", "--note", "check it"], unreachable: "") { set } == 0)
        #expect(set.calls.count == 1 && set.calls[0].0 == "chat.remind")
        #expect(set.calls[0].1.keys.sorted() == ["after", "chat", "note"] && set.calls[0].1["chat"] as? String == "." && set.calls[0].1["after"] as? String == "45m")
        let other = Recorder()
        #expect(Reads.run("remind", ["work", "--at", "17:30"], unreachable: "") { other } == 0)
        #expect(other.calls[0].1.keys.sorted() == ["at", "chat"] && other.calls[0].1["chat"] as? String == "work" && other.calls[0].1["at"] as? String == "17:30")
        let clear = Recorder()
        #expect(Reads.run("remind", ["work", "--clear"], unreachable: "") { clear } == 0)
        #expect(clear.calls[0].0 == "chat.unremind" && clear.calls[0].1["chat"] as? String == "work")
        let list = Recorder()
        #expect(Reads.run("remind", [], unreachable: "") { list } == 0)
        #expect(list.calls[0].0 == "reminders.list" && list.calls[0].1.isEmpty)
        for wrong in [["--note", "x"], ["--clear", "--in", "1h"], ["a", "b", "--in", "1h"], ["work"], ["--in"]] {
            #expect(Reads.run("remind", wrong, unreachable: "") { Recorder() } == 2, "\(wrong)")
        }
        #expect(Reads.usage.contains("kore remind [<chat>] --in 45m | --at 17:30 [--note \"…\"]"))
        #expect(Reads.names.contains("remind"))
        #expect(AgentTools.tool("kore_remind")!.args.map { $0.0 } == ["chat", "after", "at", "note"] && AgentTools.tool("kore_remind")!.required.isEmpty)
        #expect(AgentTools.tool("kore_remind_clear")!.args.map { $0.0 } == ["chat"])
        #expect(AgentTools.tool("kore_reminders")!.args.isEmpty)
        #expect(AgentTools.arguments(AgentTools.tool("kore_remind")!, ["after": "1h"])["chat"] as? String == ".")
        #expect(AgentTools.arguments(AgentTools.tool("kore_remind_clear")!, [:])["chat"] as? String == ".")
        #expect(AgentTools.tierNeeded("chat.remind") == "watch" && AgentTools.tierNeeded("chat.unremind") == "watch" && AgentTools.tierNeeded("reminders.list") == "watch")
    }
}
