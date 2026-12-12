import AgentTools
import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

extension HostToolTests {
    nonisolated func kore(_ arguments: [String], _ env: [String: String]) async -> Int32 {
        await Task.detached { HostCommand.run(arguments, environment: env) }.value
    }

    @Test func aBoxChatHasKoreOnItsPath() async throws {
        let made = Made()
        let (rig, grant, hc) = try rig(made)
        defer { rig.finish() }
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await send(client, hc, "one", arsenal: "watch").ok)
        let server = try #require(made.backends.first?.options.agentServer)
        let folder = try #require(server.pathFolder)
        #expect(folder == rig.paths.runtime.appendingPathComponent("bin").path)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folder + "/kore") == rig.host.mcpCommand.path)
        #expect((try FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? Int) == 0o700)
        try FileManager.default.removeItem(atPath: folder + "/kore")
        try FileManager.default.createSymbolicLink(atPath: folder + "/kore", withDestinationPath: "/nowhere")
        #expect(rig.host.koreFolder() == folder)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folder + "/kore") == rig.host.mcpCommand.path)
    }

    @Test func koreArgumentsAreTheMacs() async throws {
        #expect(await kore(["help"], [:]) == 0)
        #expect(await kore(["show"], [:]) == 2)
        #expect(await kore(["fast", "maybe"], [:]) == 2)
        #expect(await kore(["new", "--place"], [:]) == 2)
        #expect(await kore(["logs"], [:]) == 2)
        #expect(await kore(["."], [:]) == 2)
        #expect(await kore(["ls"], [:]) == 5)
        let env = ["KORE_AGENT_SOCKET": "/tmp/none.sock", KoreReach.chatVariable: "c1", "KORE_AGENT_PASS": "p"]
        #expect(await kore(["log", ".", "-f"], env) == 1)
        #expect(throws: AgentFailure.self) { try HostCommandClient(env).run("tx.follow", ["chat": "."]) }
        #expect(await kore(["ls"], env) == 5)
        let commands = Set(AgentTools.tools(box: true).map(\.command))
        for command in ["agent.whoami", "agent.caps", "chats.list", "chat.show", "tx.read", "cards.list", "history.list", "chat.options", "chat.new", "chat.fork",
            "chat.wait", "chat.send", "chat.stop", "tab.show", "chat.open", "chat.close", "chat.archive", "chat.unarchive", "chat.ask", "chat.reply", "file.fetch", "cards.answer"]
            + AgentTools.ownCommands + AgentTools.remindCommands + ["reminders.list"]
        {
            #expect(commands.contains(command), "\(command)")
        }
    }

    @Test func aKoreCommandGoesToTheMacAsItsTool() async throws {
        let made = Made()
        let (rig, grant, hc) = try rig(made)
        defer { rig.finish() }
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await send(client, hc, "one", arsenal: "drive").ok)
        let env = ["KORE_AGENT_SOCKET": rig.paths.agentSocket.path, KoreReach.chatVariable: hc.id, "KORE_AGENT_PASS": try #require(hc.chat?.agentPass)]

        async let opened = kore(["new", "--codex", "--place", "mac", "hi"], env)
        try await until { !calls(client).isEmpty }
        let call = try #require(calls(client).first)
        #expect(call.chatId == hc.id && call.tool == "kore_new_chat")
        #expect(call.args?["provider"]?.string == "codex" && call.args?["place"]?.string == "mac" && call.args?["text"]?.string == "hi")
        client.send(BoxToolResult(id: call.id, ok: true, text: #"{"chat":"c2","message":"Opened a Codex chat. Sent.","short":"c2"}"#))
        #expect(await opened == 0)

        rig.host.arsenalSaid("device", until: Int64((Date().timeIntervalSince1970 + 3600) * 1000), hc)
        async let refused = kore(["send", "c2", "go"], env)
        try await until { calls(client).count == 2 }
        #expect(calls(client)[1].tool == "kore_send")
        client.send(BoxToolResult(id: calls(client)[1].id, ok: false, code: "tier", text: "This needs Arsenal's Workspace tier."))
        #expect(await refused == 5)

        let reading = Task.detached { () -> String? in
            let data = try? HostCommandClient(env).run("chats.list", [:])
            return ((data?["chats"] as? [[String: Any]])?.last?["short"]) as? String
        }
        try await until { calls(client).count == 3 }
        client.send(BoxToolResult(id: calls(client)[2].id, ok: true, text: #"{"chats":[{"id":"c2","short":"c2"}]}"#))
        #expect(await reading.value == "c2")
    }

    @Test func aBoxChatsReminderGoesToTheMac() async throws {
        let made = Made()
        let (rig, grant, hc) = try rig(made)
        defer { rig.finish() }
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await send(client, hc, "one", arsenal: "own").ok)
        let env = ["KORE_AGENT_SOCKET": rig.paths.agentSocket.path, KoreReach.chatVariable: hc.id, "KORE_AGENT_PASS": try #require(hc.chat?.agentPass)]
        async let set = kore(["remind", "--in", "45m", "--note", "check"], env)
        try await until { !calls(client).isEmpty }
        let call = try #require(calls(client).first)
        #expect(call.chatId == hc.id && call.tool == "kore_remind")
        #expect(call.args?["chat"]?.string == "." && call.args?["after"]?.string == "45m" && call.args?["note"]?.string == "check")
        client.send(BoxToolResult(id: call.id, ok: true, text: #"{"chat":"c1","message":"Reminder on “one” for 18:45 (in 45 min): check."}"#))
        #expect(await set == 0)
        async let listed = kore(["remind"], env)
        try await until { calls(client).count == 2 }
        #expect(calls(client)[1].tool == "kore_reminders")
        client.send(BoxToolResult(id: calls(client)[1].id, ok: true, text: #"{"reminders":[]}"#))
        #expect(await listed == 0)
        #expect(try await send(client, hc, "two", arsenal: nil).ok)
        async let cleared = kore(["remind", "--clear"], env)
        try await until { calls(client).count == 3 }
        #expect(calls(client)[2].tool == "kore_remind_clear" && calls(client)[2].args?["chat"]?.string == ".")
        client.send(BoxToolResult(id: calls(client)[2].id, ok: true, text: #"{"chat":"c1","message":"“one” has no reminder."}"#))
        #expect(await cleared == 0)
    }
}
