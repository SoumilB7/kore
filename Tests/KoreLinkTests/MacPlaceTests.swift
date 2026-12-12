import AgentTools
import AppKit
import Foundation
import HostClient
import KoreCore
@testable import LinkProtocol
@testable import src
import Testing

@testable import KoreLink
@testable import KoreUI

extension AgentChannelTests {
    @MainActor
    @Suite("agent channel, a box chat's place on the Mac", .serialized)
    struct MacPlaceTests {
        final class MinimisedWindow: NSWindow {
            override var isMiniaturized: Bool { true }
            override var isVisible: Bool { false }
        }

        struct Said {
            var ok: Bool
            var code: String?
            var text: String
            var data: [String: Any]? = nil
        }

        @MainActor
        final class Rig {
            let root: String
            let box: Workspace
            let boxChat: Chat
            let connection: HostConnection
            let provider: ProviderDescriptor
            var macs: [Workspace] = []
            let asks = DeviceAsks()
            private let keptAsks = AgentChannel.serviceAsks

            init(_ cli: String, boxFolder: String = "/home/me/Onfinance") throws {
                _ = AgentChannelTests.reset()
                AgentGrants.setEnabled(true)
                asks.present = { _, answer in answer(false) }
                asks.dismiss = {}
                asks.schedule = { _, _ in {} }
                let asks = asks
                AgentChannel.serviceAsks = { asks }
                DeviceCardPanel.refusedInTests = []
                let alias = "kmp-\(UUID().uuidString.prefix(6))"
                root = "/tmp/\(alias)"
                connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: URL(fileURLWithPath: root + "-cache")))
                HostConnection.adopt(connection)
                provider = try #require(Registry.provider(cli))
                let binding = BoxBinding(alias: alias, folder: boxFolder)
                box = Workspace(folder: binding.folderURL, restore: false, box: binding)
                boxChat = Chat(
                    provider: provider, folder: box.folder, modeMemory: ModeMemory(defaults: nil), compactMemory: AutoCompactMemory(defaults: nil),
                    services: BoxChatServices(binding: binding, chatId: "bc1"))
                box.tabs[0].chat = boxChat
                show(box)
                AgentGrants.set(.device, chat: boxChat.id.uuidString)
            }

            @discardableResult
            func mac(_ folder: String, minimised: Bool = false) -> Workspace {
                let workspace = Workspace(folder: URL(fileURLWithPath: root + "/" + folder), restore: false)
                workspace.tabs[0].chat = Chat(provider: provider, folder: workspace.folder)
                show(workspace, minimised: minimised)
                macs.append(workspace)
                return workspace
            }

            private func show(_ workspace: Workspace, minimised: Bool = false) {
                let rect = CGRect(x: 0, y: 0, width: 200, height: 100)
                let window =
                    minimised
                    ? MinimisedWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: true)
                    : NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                workspace.window = window
                held.append(window)
            }

            private var held: [NSWindow] = []

            func call(_ tool: String, _ args: [String: JSONValue] = [:]) async -> BoxToolResult {
                await AgentBoxCalls.answer(connection, BoxToolCall(id: "a1", chatId: "bc1", tool: tool, args: .object(args)))
            }

            func otherBox() throws -> (window: Workspace, chat: Chat) {
                let alias = "kmq-\(UUID().uuidString.prefix(6))"
                let link = HostConnection(alias: alias, cache: HostCache(alias: alias, root: URL(fileURLWithPath: root + "-" + alias)))
                HostConnection.adopt(link)
                let binding = BoxBinding(alias: alias, folder: "/home/me/other")
                let window = Workspace(folder: binding.folderURL, restore: false, box: binding)
                let chat = Chat(
                    provider: provider, folder: window.folder, modeMemory: ModeMemory(defaults: nil), compactMemory: AutoCompactMemory(defaults: nil),
                    services: BoxChatServices(binding: binding, chatId: "x1"))
                window.tabs[0].chat = chat
                show(window)
                macs.append(window)
                return (window, chat)
            }

            func boxChat(in window: Workspace, _ id: String) throws -> Chat {
                let chat = Chat(
                    provider: provider, folder: window.folder, modeMemory: ModeMemory(defaults: nil), compactMemory: AutoCompactMemory(defaults: nil),
                    services: BoxChatServices(binding: try #require(window.box), chatId: id))
                let tab = ChatTab()
                tab.chat = chat
                window.tabs.append(tab)
                return chat
            }

            func said(_ tool: String, _ args: [String: Any]) async -> Said {
                let result = await call(tool, args.mapValues { ($0 as? Bool).map(JSONValue.bool) ?? .string("\($0)") })
                return Said(ok: result.ok, code: result.code, text: result.text)
            }

            func said(_ chat: Chat, _ tool: String, _ args: [String: Any]) async -> Said {
                guard let channel = AgentChannel.current, let found = AgentTools.tool(tool) else { return Said(ok: false, code: "no_channel", text: tool) }
                let given = tool == "kore_new_chat" ? args : AgentTools.arguments(found, args)
                let line = await channel.boxCall(chat: chat.id.uuidString, found.command, given)
                let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
                let answer = AgentTools.answer(object, box: false)
                return Said(ok: answer.ok, code: answer.code, text: answer.text, data: object["data"] as? [String: Any])
            }

            func json(_ result: BoxToolResult) -> [String: Any] {
                (try? JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any]) ?? [:]
            }

            func chats(_ window: Workspace) -> [Chat] { window.tabs.compactMap(\.chat) }

            func finish() {
                AgentChannel.serviceAsks = keptAsks
                #expect(DeviceCardPanel.refusedInTests.isEmpty, "a test reached the real device card: \(DeviceCardPanel.refusedInTests)")
                DeviceCardPanel.refusedInTests = []
                AgentGrants.stopAll()
                ArsenalAsks.shared.reset()
                Workspace.syncPair = { SyncPairs.pair(alias: $0, box: $1) }
                box.window = nil
                for mac in macs { mac.window = nil }
            }
        }

        @Test(arguments: ["claude", "codex"])
        func noFolderMatchIsRefusedNeverTheFrontWindow(cli: String) async throws {
            let rig = try Rig(cli)
            defer { rig.finish() }
            let olmicro = rig.mac("Olmicro", minimised: true)
            let result = await rig.call("kore_new_chat", ["place": .string("mac")])
            #expect(!result.ok && result.code == "no_window", "\(result.text)")
            #expect(result.text == "No Mac window for \(rig.box.boxFolder ?? "") · name a folder: open on the Mac are \(rig.root)/Olmicro.", "\(result.text)")
            #expect(rig.chats(olmicro).count == 1)
        }

        @Test(arguments: ["claude", "codex"])
        func onlyTheSyncedFolderPicksAndTheAnswerSaysWhere(cli: String) async throws {
            let rig = try Rig(cli)
            defer { rig.finish() }
            let olmicro = rig.mac("Olmicro", minimised: true)
            let onfinance = rig.mac("Code/OnFinance")
            let quoted = await rig.call("kore_new_chat", ["place": .string("mac"), "text": .string("from the repo under \(rig.root)/Code/OnFinance/cos, please")])
            #expect(!quoted.ok && quoted.code == "no_window" && quoted.text.hasPrefix("No Mac window for "), "\(quoted.text)")
            #expect(rig.chats(onfinance).count == 1 && rig.chats(olmicro).count == 1)
            let (alias, box) = (rig.connection.alias, rig.box.box?.folder ?? "")
            Workspace.syncPair = { $0 == alias && $1 == box ? SyncPair(mac: rig.root + "/Code/OnFinance", alias: alias, box: box) : nil }
            let synced = await rig.call("kore_new_chat", ["place": .string("mac"), "silent": .bool(true)])
            #expect(synced.ok, "\(synced.text)")
            #expect(rig.chats(onfinance).count == 2 && rig.chats(olmicro).count == 1)
            #expect(rig.json(synced)["message"] as? String == "Opened a \(rig.provider.name) chat in OnFinance (\(rig.root)/Code/OnFinance).")
        }

        @Test(arguments: ["claude", "codex"])
        func aFolderTheCallerNames(cli: String) async throws {
            let rig = try Rig(cli)
            defer { rig.finish() }
            let olmicro = rig.mac("Olmicro", minimised: true)
            let other = rig.mac("Code/Other")
            let byName = await rig.call("kore_new_chat", ["place": .string("mac"), "folder": .string("olmicro")])
            #expect(byName.ok, "\(byName.text)")
            #expect(rig.json(byName)["message"] as? String == "Opened a \(rig.provider.name) chat in Olmicro (\(rig.root)/Olmicro), its window minimised.")
            let byPath = await rig.call("kore_new_chat", ["place": .string("mac"), "folder": .string(rig.root + "/Code/Other")])
            #expect(byPath.ok, "\(byPath.text)")
            #expect(rig.chats(olmicro).count == 2 && rig.chats(other).count == 2)
            let missing = await rig.call("kore_new_chat", ["place": .string("mac"), "folder": .string("/tmp/nowhere")])
            #expect(!missing.ok && missing.code == "no_window" && missing.text.hasPrefix("No Mac window for /tmp/nowhere · name a folder: open on the Mac are "))
        }

        @Test(arguments: ["claude", "codex"])
        func aMinimisedWindowIsListedAndItsChatsReached(cli: String) async throws {
            let rig = try Rig(cli)
            defer { rig.finish() }
            let olmicro = rig.mac("Olmicro", minimised: true)
            let listed = await rig.call("kore_list_chats")
            let windows = try #require(rig.json(listed)["windows"] as? [[String: Any]])
            let shown = try #require(windows.first { $0["name"] as? String == "Olmicro" }, "\(windows)")
            #expect(shown["minimised"] as? Bool == true && shown["folder"] as? String == rig.root + "/Olmicro")
            #expect((shown["tabs"] as? [String])?.count == 1)
            AgentGrants.set(.drive, chat: rig.boxChat.id.uuidString)
            let below = await rig.call("kore_list_chats")
            #expect(!below.text.contains("Olmicro") && !below.text.contains(rig.root), "\(below.text)")
            let home = rig.mac("Home")
            let macChat = try #require(rig.chats(home).first)
            AgentGrants.set(.own, chat: macChat.id.uuidString)
            let fromMac = await rig.said(macChat, "kore_list_chats", [:])
            let macWindows = fromMac.data?["windows"] as? [[String: Any]] ?? []
            let mine = try #require(macWindows.first { $0["name"] as? String == "Olmicro" }, "\(fromMac.text)")
            #expect(mine["minimised"] as? Bool == true && mine["folder"] as? String == rig.root + "/Olmicro" && (mine["tabs"] as? [String])?.isEmpty == true)
            AgentGrants.set(.drive, chat: rig.boxChat.id.uuidString)
            let rows = rig.json(await rig.call("kore_list_chats"))["chats"] as? [[String: Any]] ?? []
            let row = try #require(rows.first { $0["short"] as? String == AgentReads.short(macChat.id.uuidString) }, "\(rows)")
            #expect(row["folder"] == nil && row["window"] as? String == "Home", "\(row)")
            AgentGrants.set(.device, chat: rig.boxChat.id.uuidString)
            let all = rig.json(await rig.call("kore_list_chats"))["chats"] as? [[String: Any]] ?? []
            #expect(all.first { $0["short"] as? String == AgentReads.short(macChat.id.uuidString) }?["folder"] as? String == rig.root + "/Home")

            let made = await rig.call("kore_new_chat", ["place": .string("mac"), "folder": .string("Olmicro"), "silent": .bool(true)])
            let chat = try #require(rig.json(made)["short"] as? String, "\(made.text)")
            let again = await rig.call("kore_list_chats")
            let ids = (rig.json(again)["chats"] as? [[String: Any]] ?? []).compactMap { $0["short"] as? String }
            #expect(ids.contains(chat))
            let stopped = await rig.call("kore_stop", ["chat": .string(chat)])
            #expect(stopped.ok, "\(stopped.text)")
            try #require(rig.chats(olmicro).last).status.setRunning(true)
            let sent = await rig.call("kore_send", ["chat": .string(chat), "text": .string("hello"), "when": .string("queue")])
            #expect(sent.code != "no_chat", "\(sent.text)")
            let closed = await rig.call("kore_close", ["chat": .string(chat)])
            #expect(closed.code != "no_chat", "\(closed.text)")
            #expect(olmicro.isMinimised)
        }

        @Test(arguments: ["claude", "codex"])
        func itAllowsACommandInAChatItOpened(cli: String) async throws {
            let rig = try Rig(cli)
            defer { rig.finish() }
            let onfinance = rig.mac("OnFinance")
            let made = await rig.call("kore_new_chat", ["place": .string("mac"), "folder": .string("OnFinance"), "silent": .bool(true)])
            #expect(made.ok, "\(made.text)")
            let chat = try #require(rig.chats(onfinance).last)
            chat.approvals.apply(.approvalRequested(Approval(id: "r1", title: "Run ls", detail: nil, body: "ls", canAlwaysAllow: false, questions: [])))
            let answered = await rig.call("kore_answer", ["chat": .string(chat.id.uuidString), "card": .string("r1"), "allow": .bool(true)])
            #expect(answered.ok && chat.approvals.pending.isEmpty, "\(answered.text)")
            #expect(chat.transcript.entries.contains { $0.text.hasPrefix("Allowed by \u{201C}") && $0.text.hasSuffix(" · Run ls") })
        }

        enum Reach: String, CaseIterable { case opened, switchOn = "switch on", neither }

        struct Target {
            let name: String
            let chat: Chat
            let otherDevice: Bool
            let sameWindow: Bool
            @MainActor var window: Workspace? { AgentReads.workspace(of: chat) }
        }

        static let acts: [(tool: String, args: (String) -> [String: Any])] = [
            ("kore_send", { ["chat": $0, "text": "hi", "when": "queue"] }),
            ("kore_stop", { ["chat": $0] }),
            ("kore_lower_mode", { ["chat": $0, "to": "default"] }),
            ("kore_options", { ["chat": $0] }),
            ("kore_set_model", { ["chat": $0, "to": "x"] }),
            ("kore_set_effort", { ["chat": $0, "to": "low"] }),
            ("kore_compact", { ["chat": $0] }),
            ("kore_show_tab", { ["chat": $0] }),
            ("kore_answer", { ["chat": $0, "card": "r1", "deny": true] }),
            ("kore_remind", { ["chat": $0, "after": "1h"] }),
            ("kore_ask", { ["chat": $0, "text": "how far?"] }),
            ("kore_fork", { ["chat": $0] }),
            ("kore_archive", { ["chat": $0] }),
            ("kore_close", { ["chat": $0] }),
        ]

        static func soon(_ call: @escaping @MainActor () async -> Said) async -> Said? {
            final class Pending { var said: Said? }
            let pending = Pending()
            Task { @MainActor in pending.said = await call() }
            for _ in 0..<500 where pending.said == nil { await Task.yield() }
            return pending.said
        }

        static func byTier(_ command: String, _ tier: AgentTier) -> Bool { AgentCommand.allowed(tier).contains { $0.name == command } }

        static func command(_ tool: String) -> String { AgentTools.tool(tool)?.command ?? tool }

        static func walk(
            _ what: String, tier: AgentTier, reach: Reach, caller: Chat, targets: [Target], call answer: @escaping @MainActor (String, [String: Any]) async -> Said
        ) async -> Int {
            let call = { (tool: String, args: [String: Any]) in
                await soon { await answer(tool, args) } ?? Said(ok: false, code: "waiting", text: "waiting on the box, past every gate")
            }
            var walked = 0
            for target in targets {
                target.chat.status.setRunning(true)
                switch reach {
                case .opened:
                    target.chat.arsenalOrigins = Chat.origins(madeBy: caller)
                    target.chat.opener = ArsenalOpener(by: Workspace.openerKey(caller), turn: nil)
                case .switchOn: AgentGrants.set(.watch, chat: target.chat.id.uuidString)
                case .neither: break
                }
            }
            AgentGrants.set(tier, chat: caller.id.uuidString)
            for target in targets {
                AgentChannel.current?.limits = [:]
                AgentChannel.current?.sendBudgets = [:]
                let short = AgentReads.short(target.chat.id.uuidString)
                let row = "\(what) \(tier) \(reach.rawValue) \(target.name)"
                let seen = tier >= .device || target.sameWindow || reach != .neither
                let read = await call("kore_read_chat", ["chat": short])
                #expect(read.ok == seen, "\(row) read: \(read.code ?? "ok") \(read.text)")
                let listed = await call("kore_list_chats", [:])
                #expect(listed.text.contains(short) == seen, "\(row) listed")
                walked += 2

                for file in [false, true] {
                    let ask = ArsenalAsks.shared.open(
                        asker: target.chat.id.uuidString, askerName: target.name, target: caller.id.uuidString, targetName: "caller", question: "q")
                    var args: [String: Any] = ["ask": ask.id, "text": "a"]
                    if file { args["path"] = "notes.md" }
                    let said = await call("kore_reply", args)
                    let refused = !byTier("chat.reply", tier) || (!target.sameWindow && tier < .drive) || (file && target.otherDevice && tier < .device)
                    #expect((said.code == "tier") == refused, "\(row) reply\(file ? " with a file" : ""): \(said.code ?? "ok") \(said.text)")
                    walked += 1
                }

                for act in acts {
                    let command = command(act.tool)
                    let result = await call(act.tool, act.args(short))
                    let floor = command == "chat.remind" ? AgentTier.own : .watch
                    let byTier = byTier(command, tier) && tier >= floor
                    if !seen {
                        #expect(!result.ok && (byTier ? result.code != "tier" : true), "\(row) \(act.tool) unseen: \(result.code ?? "ok") \(result.text)")
                    } else {
                        let window = !target.sameWindow && tier < .drive && !(command == "chat.archive" && reach == .opened)
                        let refused = !byTier || window || (target.otherDevice && tier < .device)
                        #expect((result.code == "tier") == refused, "\(row) \(act.tool): \(result.code ?? "ok") \(result.text)")
                        if refused, target.otherDevice, tier == .drive {
                            #expect(result.text == AgentTools.otherDeviceLine(has: tier.rawValue), "\(row) \(act.tool): \(result.text)")
                        }
                    }
                    walked += 1
                }

                guard let window = target.window else { continue }
                let folder = window.boxFolder ?? LinkSnapshot.homeRelative(window.folder.path)
                let opened = await call("kore_open_chat", ["session": "nope", "folder": folder])
                let openRefused = !byTier("chat.open", tier) || (target.otherDevice && tier >= .drive && tier < .device)
                #expect((opened.code == "tier") == openRefused, "\(row) open: \(opened.code ?? "ok") \(opened.text)")
                let closed = await call("kore_close_window", ["window": folder])
                let closeRefused = !byTier("window.close", tier) || (target.otherDevice && tier < .device)
                #expect((closed.code == "tier") == closeRefused, "\(row) close window: \(closed.code ?? "ok") \(closed.text)")
                if closeRefused, target.otherDevice, byTier("window.close", tier) {
                    #expect(closed.text == AgentTools.otherDeviceLine(has: tier.rawValue) && !closed.text.contains(folder), "\(row) close window: \(closed.text)")
                }
                walked += 2
            }
            return walked
        }

        @Test(arguments: ["claude", "codex"])
        func aBoxChatReachesAnotherDevicesChatAtDeviceOnly(cli: String) async throws {
            var walked = 0
            for tier in [AgentTier.watch, .own, .drive, .device] {
                for reach in Reach.allCases {
                    let rig = try Rig(cli, boxFolder: "/home/me/app")
                    defer { rig.finish() }
                    let mac = rig.mac("app")
                    let macChat = try #require(rig.chats(mac).first)
                    let peer = try rig.boxChat(in: rig.box, "bc2")
                    let (_, otherBox) = try rig.otherBox()
                    let targets = [
                        Target(name: "box peer", chat: peer, otherDevice: false, sameWindow: true),
                        Target(name: "Mac chat", chat: macChat, otherDevice: true, sameWindow: false),
                        Target(name: "other box's chat", chat: otherBox, otherDevice: true, sameWindow: false),
                    ]
                    walked += await Self.walk("\(cli) box", tier: tier, reach: reach, caller: rig.boxChat, targets: targets) { await rig.said($0, $1) }
                    let mayNew = Self.byTier("chat.new", tier)
                    let onMac = await rig.call("kore_new_chat", ["place": .string("mac"), "folder": .string(mac.folder.path), "silent": .bool(true)])
                    #expect((onMac.code == "tier") == !(mayNew && tier >= .device), "\(cli) \(tier) new on the Mac: \(onMac.code ?? "ok") \(onMac.text)")
                    if tier < .device { #expect(!onMac.text.contains(rig.root), "\(onMac.text)") }
                    let onBox = await rig.call("kore_new_chat", ["silent": .bool(true)])
                    #expect((onBox.code == "tier") == !mayNew, "\(cli) \(tier) new on the box: \(onBox.code ?? "ok") \(onBox.text)")
                }
            }
            #expect(walked == 4 * 3 * 3 * (Self.acts.count + 6))
        }

        @Test(arguments: ["claude", "codex"])
        func aMacChatReachesABoxChatAtDeviceOnly(cli: String) async throws {
            var walked = 0
            for tier in [AgentTier.watch, .own, .drive, .device] {
                for reach in Reach.allCases {
                    let rig = try Rig(cli, boxFolder: "/home/me/app")
                    defer { rig.finish() }
                    AgentGrants.set(.off, chat: rig.boxChat.id.uuidString)
                    let home = rig.mac("home")
                    let caller = try #require(rig.chats(home).first)
                    let macPeer = try #require(rig.chats(rig.mac("app")).first)
                    let boxChat = try rig.boxChat(in: rig.box, "bc2")
                    let targets = [
                        Target(name: "another Mac window's chat", chat: macPeer, otherDevice: false, sameWindow: false),
                        Target(name: "box chat", chat: boxChat, otherDevice: true, sameWindow: false),
                    ]
                    walked += await Self.walk("\(cli) Mac", tier: tier, reach: reach, caller: caller, targets: targets) { await rig.said(caller, $0, $1) }
                    let mayNew = Self.byTier("chat.new", tier)
                    let own = await rig.said(caller, "kore_new_chat", ["silent": true])
                    #expect((own.code == "tier") == !mayNew, "\(cli) \(tier) new in its window: \(own.code ?? "ok") \(own.text)")
                    let onBox = await rig.said(caller, "kore_new_chat", ["folder": rig.box.boxFolder ?? "", "silent": true])
                    #expect((onBox.code == "tier") == !(mayNew && tier >= .device), "\(cli) \(tier) new on the box: \(onBox.code ?? "ok") \(onBox.text)")
                    let nowhere = await rig.said(caller, "kore_new_chat", ["place": "mac", "folder": "/tmp/nowhere", "silent": true])
                    if tier < .device {
                        #expect(nowhere.code == "tier" && !nowhere.text.contains(rig.root), "\(cli) \(tier) a folder not open: \(nowhere.code ?? "ok") \(nowhere.text)")
                    } else {
                        #expect(nowhere.code == "no_window" && nowhere.text.contains(rig.root + "/home"), "\(nowhere.text)")
                    }
                }
            }
            #expect(walked == 4 * 3 * 2 * (Self.acts.count + 6))
        }

        @Test(arguments: ["claude", "codex"])
        func aHeldAskIsWithdrawnWhenItsAskersTierIsLowered(cli: String) async throws {
            let rig = try Rig(cli, boxFolder: "/home/me/app")
            defer { rig.finish() }
            let macChat = try #require(rig.chats(rig.mac("app")).first)
            macChat.status.setRunning(true)
            AgentGrants.set(.drive, chat: macChat.id.uuidString)
            let asked = await rig.call("kore_ask", ["chat": .string(AgentReads.short(macChat.id.uuidString)), "text": .string("how far?")])
            #expect(asked.ok, "\(asked.text)")
            let ask = try #require(ArsenalAsks.shared.asks.values.first { $0.target == macChat.id.uuidString })
            #expect(!ask.delivered)
            AgentGrants.set(.drive, chat: rig.boxChat.id.uuidString)
            macChat.status.setRunning(false)
            ArsenalAsks.shared.deliverHeld()
            #expect(ArsenalAsks.shared.asks[ask.id]?.ended == .withdrawn)
            #expect(rig.boxChat.transcript.entries.contains { $0.text.hasPrefix("⊘ Not asked: this chat's Arsenal tier was lowered") })
            #expect(ArsenalAsks.shared.replyRefusal(ask.id, from: macChat.id.uuidString)?.contains("tier was lowered") == true)
        }
    }
}
