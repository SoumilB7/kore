import AgentTools
import Foundation
import Testing

/// `kore send`'s arguments: what it always sent for an open chat, `folder` only when given, and
/// the wait for a woken chat's CLI.
@Suite("kore send arguments")
struct KoreSendArgumentsTests {
    final class Recorder: AgentCalls {
        var calls: [(String, AgentTools.Object)] = []
        var waits: [Int] = []
        func run(_ command: String, _ args: AgentTools.Object) throws(AgentFailure) -> AgentTools.Object {
            calls.append((command, args))
            return ["chat": "c", "message": "Sent."]
        }
        func timeout(_ seconds: Int) { waits.append(seconds) }
        func nextRaw() throws(AgentFailure) -> Data? { nil }
    }

    @Test func sendTakesAFolder() {
        let open = Recorder()
        #expect(Reads.run("send", ["work", "hi"], unreachable: "") { open } == 0)
        #expect(open.calls.count == 1 && open.calls[0].0 == "chat.send")
        #expect(open.calls[0].1.keys.sorted() == ["chat", "text"] && open.calls[0].1["chat"] as? String == "work")
        #expect(open.waits == [AgentTools.answerWait("chat.send")] && AgentTools.answerWait("chat.send") == 60)
        let scoped = Recorder()
        #expect(Reads.run("send", ["work", "hi", "--folder", "mybox:~/x"], unreachable: "") { scoped } == 0)
        #expect(scoped.calls[0].1["folder"] as? String == "mybox:~/x")
        // Usage: a chat and a message, one each.
        #expect(Reads.run("send", ["work"], unreachable: "") { Recorder() } == 2)
        #expect(Reads.run("send", ["work", "hi", "--folder"], unreachable: "") { Recorder() } == 2)
        // The helper's ground rule has no opt-out: --no-rules is no option, nothing sent.
        // Deleting a chat for good is the owner's alone (History): no `kore` verb does it.
        let deleting = Recorder()
        #expect(Reads.run("delete", ["5e55d0a1"], unreachable: "") { deleting } == 2 && deleting.calls.isEmpty)
        let unruled = Recorder()
        #expect(Reads.run("send", ["work", "hi", "--no-rules"], unreachable: "") { unruled } == 2 && unruled.calls.isEmpty)
        // The tool takes the same, and passes folder through.
        let tool = AgentTools.tool("kore_send")!
        #expect(tool.args.map { $0.0 } == ["chat", "text", "folder", "silent", "report", "when"] && tool.required == ["chat", "text"])
        #expect(AgentTools.arguments(tool, ["chat": "x", "text": "y", "folder": "z", "other": 1]).keys.sorted() == ["chat", "folder", "text"])
        #expect(AgentTools.arguments(tool, ["chat": "x", "text": "y", "report": false])["report"] as? Bool == false)
        #expect(AgentTools.tool("kore_send", box: true)!.args.map { $0.0 } == ["chat", "text", "folder", "silent", "report", "when"])
    }

    /// `kore group fold|open <group>`: kore_arrange's fold, the same on the Mac and a box; anything
    /// else is its usage, nothing sent. The tool says any group folds, the user's too.
    @Test func groupFoldsAndOpensAGroup() {
        let fold = Recorder()
        #expect(Reads.run("group", ["fold", "Mine"], unreachable: "") { fold } == 0)
        #expect(fold.calls.count == 1 && fold.calls[0].0 == "tabs.arrange")
        #expect(fold.calls[0].1.keys.sorted() == ["fold", "group"] && fold.calls[0].1["group"] as? String == "Mine" && fold.calls[0].1["fold"] as? Bool == true)
        let open = Recorder()
        #expect(Reads.run("group", ["open", "@ab12cd34"], unreachable: "") { open } == 0)
        #expect(open.calls[0].1["group"] as? String == "@ab12cd34" && open.calls[0].1["fold"] as? Bool == false)
        for bad in [["fold"], ["close", "Mine"], ["fold", "Mine", "extra"], []] {
            let none = Recorder()
            #expect(Reads.run("group", bad, unreachable: "") { none } == 2 && none.calls.isEmpty, "\(bad)")
        }
        // A verb Kore answers, as `kore` on the Mac and kore-host's on a box both read it.
        #expect(Reads.names.contains("group") && Reads.usage.contains("kore group fold|open <group>"))
        let tool = AgentTools.tool("kore_arrange")!
        #expect(tool.description.contains("Any group folds or opens, the user's too"))
        #expect(AgentTools.tool("kore_arrange", box: true)?.description == tool.description)
    }

    /// `kore new --folder F --silent`, `kore open --silent` and `kore send --silent`: each sent only
    /// when given; without them, what each sent before.
    @Test func newOpenAndSendTakeSilentAndNewAFolder() {
        let plain = Recorder()
        #expect(Reads.run("new", ["hi"], unreachable: "") { plain } == 0)
        #expect(plain.calls[0].0 == "chat.new" && plain.calls[0].1.keys.sorted() == ["text"])
        let folder = Recorder()
        #expect(Reads.run("new", ["--folder", "~/work", "--codex", "--silent", "hi"], unreachable: "") { folder } == 0)
        let args = folder.calls[0].1
        #expect(args.keys.sorted() == ["folder", "provider", "silent", "text"])
        #expect(args["folder"] as? String == "~/work" && args["silent"] as? Bool == true && args["text"] as? String == "hi")
        let open = Recorder()
        #expect(Reads.run("open", ["abc123", "--silent"], unreachable: "") { open } == 0)
        #expect(open.calls[0].0 == "chat.open" && open.calls[0].1["silent"] as? Bool == true)
        let opened = Recorder()
        #expect(Reads.run("open", ["abc123"], unreachable: "") { opened } == 0)
        #expect(opened.calls[0].1.keys.sorted() == ["session"])
        let send = Recorder()
        #expect(Reads.run("send", ["work", "hi", "--silent"], unreachable: "") { send } == 0)
        #expect(send.calls[0].1["silent"] as? Bool == true)
        // Usage: --folder takes a folder; still one message at most.
        #expect(Reads.run("new", ["--folder"], unreachable: "") { Recorder() } == 2)
        #expect(Reads.run("new", ["--silent", "a", "b"], unreachable: "") { Recorder() } == 2)
        // The tools take the same.
        #expect(AgentTools.tool("kore_new_chat")!.args.map { $0.0 } == ["provider", "model", "mode", "text", "folder", "silent", "group", "to", "report"])
        #expect(AgentTools.tool("kore_new_chat", box: true)!.args.map { $0.0 } == ["provider", "model", "mode", "text", "folder", "silent", "group", "to", "report", "place"])
        #expect(AgentTools.tool("kore_open_chat")!.args.map { $0.0 } == ["session", "folder", "silent", "group", "to"])
        #expect(Reads.usage.contains("kore new [--claude|--codex] [--model M] [--mode X] [--folder F] [--silent]"))
    }
}
