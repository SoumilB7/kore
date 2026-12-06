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

/// A box chat's chats on the Mac (the owner, 2026-12-06): a box chat in ~/Onfinance opened two
/// chats with place mac, and they went into the front-most Mac window, an unrelated one minimised
/// since days. Now the window is picked on purpose (its folder named, synced, named in the
/// message, or sharing the box folder's name) or the call is refused with the Mac's windows; the
/// answer says where it went; a minimised window is listed and its chats reached like any; and a
/// card only the owner approves says where they approve it.
extension AgentChannelTests {
    @MainActor
    @Suite("agent channel, a box chat's place on the Mac", .serialized)
    struct MacPlaceTests {
        /// A window minimised to the Dock, as AppKit tells it.
        final class MinimisedWindow: NSWindow {
            override var isMiniaturized: Bool { true }
            override var isVisible: Bool { false }
        }

        @MainActor
        final class Rig {
            let root: String
            let box: Workspace
            let boxChat: Chat
            let connection: HostConnection
            let provider: ProviderDescriptor
            var macs: [Workspace] = []

            init(_ cli: String, boxFolder: String = "/home/me/Onfinance") throws {
                _ = AgentChannelTests.reset()
                AgentGrants.setEnabled(true)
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

            /// A Mac window on `folder` (under the rig's root), with one chat; minimised or not.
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

            func json(_ result: BoxToolResult) -> [String: Any] {
                (try? JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any]) ?? [:]
            }

            func chats(_ window: Workspace) -> [Chat] { window.tabs.compactMap(\.chat) }

            func finish() {
                AgentGrants.stopAll()
                box.window = nil
                for mac in macs { mac.window = nil }
            }
        }

        /// The incident: only an unrelated, minimised window open on the Mac. Refused, with the
        /// Mac's windows named; nothing opened there.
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

        /// The window whose folder has the box folder's name (any case), the answer naming it.
        @Test(arguments: ["claude", "codex"])
        func theSameNamedFolderAndTheAnswerSaysWhere(cli: String) async throws {
            let rig = try Rig(cli)
            defer { rig.finish() }
            let olmicro = rig.mac("Olmicro", minimised: true)
            let onfinance = rig.mac("Code/OnFinance")
            let result = await rig.call("kore_new_chat", ["place": .string("mac")])
            #expect(result.ok, "\(result.text)")
            #expect(rig.chats(onfinance).count == 2 && rig.chats(olmicro).count == 1)
            #expect(rig.json(result)["message"] as? String == "Opened a \(rig.provider.name) chat in OnFinance (\(rig.root)/Code/OnFinance).")
        }

        /// A folder the caller names (its path, or its window's name); a minimised one said so;
        /// one not open refused.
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

        /// A path the caller's message names: the open window whose folder holds it, the deepest;
        /// none when two different windows are named.
        @Test func aPathTheMessageNames() throws {
            let rig = try Rig("claude")
            defer { rig.finish() }
            let code = rig.mac("Code")
            let onfinance = rig.mac("Code/OnFinance")
            let open = [code, onfinance]
            #expect(Workspace.macWindow(in: "from the COS repo under \(rig.root)/Code/OnFinance/cos, please", open) === onfinance)
            #expect(Workspace.macWindow(in: "look in `\(rig.root)/Code/notes.md`.", open) === code)
            #expect(Workspace.macWindow(in: "\(rig.root)/Code/a and \(rig.root)/Code/OnFinance/b", open) == nil)
            #expect(Workspace.macWindow(in: "no paths here", open) == nil)
            #expect(Workspace.macWindow(named: "\(rig.root)/Code/OnFinance/", in: open) === onfinance)
        }

        /// A minimised window is listed (marked, with its folder) even with no chat of it the caller
        /// may read, and its chats are reached as any: listed, stopped, sent to, closed.
        @Test(arguments: ["claude", "codex"])
        func aMinimisedWindowIsListedAndItsChatsReached(cli: String) async throws {
            let rig = try Rig(cli)
            defer { rig.finish() }
            let olmicro = rig.mac("Olmicro", minimised: true)
            let listed = await rig.call("kore_list_chats")
            let windows = try #require(rig.json(listed)["windows"] as? [[String: Any]])
            let shown = try #require(windows.first { $0["name"] as? String == "Olmicro" }, "\(windows)")
            #expect(shown["minimised"] as? Bool == true && shown["folder"] as? String == rig.root + "/Olmicro")
            #expect((shown["tabs"] as? [String])?.isEmpty == true)

            // One it opened there: listed, stopped, sent to and closed, the window minimised all along.
            let made = await rig.call("kore_new_chat", ["place": .string("mac"), "folder": .string("Olmicro"), "silent": .bool(true)])
            let chat = try #require(rig.json(made)["short"] as? String, "\(made.text)")
            let again = await rig.call("kore_list_chats")
            let ids = (rig.json(again)["chats"] as? [[String: Any]] ?? []).compactMap { $0["short"] as? String }
            #expect(ids.contains(chat))
            let stopped = await rig.call("kore_stop", ["chat": .string(chat)])
            #expect(stopped.ok, "\(stopped.text)")
            // Working: the message waits in Kore's queue, no CLI started for it.
            try #require(rig.chats(olmicro).last).status.setRunning(true)
            let sent = await rig.call("kore_send", ["chat": .string(chat), "text": .string("hello"), "when": .string("queue")])
            #expect(sent.code != "no_chat", "\(sent.text)")
            let closed = await rig.call("kore_close", ["chat": .string(chat)])
            #expect(closed.code != "no_chat", "\(closed.text)")
            #expect(olmicro.isMinimised)
        }

        /// Allowing a command in a chat it opened: only the owner does, and the answer says where.
        @Test(arguments: ["claude", "codex"])
        func onlyTheOwnerApprovesAndTheAnswerSaysWhere(cli: String) async throws {
            let rig = try Rig(cli)
            defer { rig.finish() }
            let onfinance = rig.mac("OnFinance")
            rig.boxChat.setMode(rig.provider.modes.last?.id ?? "auto", remember: false)
            let made = await rig.call("kore_new_chat", ["place": .string("mac"), "silent": .bool(true)])
            #expect(made.ok, "\(made.text)")
            let chat = try #require(rig.chats(onfinance).last)
            chat.approvals.apply(.approvalRequested(Approval(id: "r1", title: "Run ls", detail: nil, body: "ls", canAlwaysAllow: false, questions: [])))
            let answered = await rig.call("kore_answer", ["chat": .string(chat.id.uuidString), "card": .string("r1"), "allow": .bool(true)])
            #expect(!answered.ok && answered.code == "refused", "\(answered.text)")
            #expect(answered.text == Chat.startedLine + " " + Chat.approveWhereLine(chat: chat.title, window: onfinance.placeLine), "\(answered.text)")
            #expect(!chat.approvals.pending.isEmpty)
        }

        // MARK: Tiers across devices

        /// Every command that acts on another chat, makes one or asks one, by tier, on the
        /// caller's own device (another chat in its box window) and on another (a Mac chat), opened
        /// by the caller or not: another device's chat is Device's, whatever else reaches it
        /// (the owner, 2026-12-06: a box chat at Workspace opened, set the mode of, sent to and
        /// stopped chats on the Mac). Only the tier is checked here: an allowed call may still be
        /// refused for other reasons (no CLI, nothing to stop), never with `tier`.
        @Test(arguments: ["claude", "codex"])
        func anotherDevicesChatIsDevicesWhateverReachesIt(cli: String) async throws {
            let commands: [(tool: String, command: String, args: (String) -> [String: JSONValue])] = [
                ("kore_send", "chat.send", { ["chat": .string($0), "text": .string("hi"), "when": .string("queue")] }),
                ("kore_stop", "chat.stop", { ["chat": .string($0)] }),
                ("kore_lower_mode", "chat.mode", { ["chat": .string($0), "to": .string("default")] }),
                ("kore_options", "chat.options", { ["chat": .string($0)] }),
                ("kore_set_model", "chat.model", { ["chat": .string($0), "to": .string("x")] }),
                ("kore_set_effort", "chat.effort", { ["chat": .string($0), "to": .string("low")] }),
                ("kore_compact", "chat.compact", { ["chat": .string($0)] }),
                ("kore_show_tab", "tab.show", { ["chat": .string($0)] }),
                ("kore_answer", "cards.answer", { ["chat": .string($0), "card": .string("r1"), "deny": .bool(true)] }),
                ("kore_remind", "chat.remind", { ["chat": .string($0), "after": .string("1h")] }),
                ("kore_ask", "chat.ask", { ["chat": .string($0), "text": .string("how far?")] }),
                ("kore_archive", "chat.archive", { ["chat": .string($0)] }),
                ("kore_close", "chat.close", { ["chat": .string($0)] }),
            ]
            var walked = 0
            for tier in [AgentTier.watch, .own, .drive, .device] {
                for opened in [false, true] {
                    let rig = try Rig(cli, boxFolder: "/home/me/app")
                    defer { rig.finish() }
                    let mac = rig.mac("app")
                    let macChat = try #require(rig.chats(mac).first)
                    let boxPeer = Chat(
                        provider: rig.provider, folder: rig.box.folder, modeMemory: ModeMemory(defaults: nil), compactMemory: AutoCompactMemory(defaults: nil),
                        services: BoxChatServices(binding: try #require(rig.box.box), chatId: "bc2"))
                    let tab = ChatTab()
                    tab.chat = boxPeer
                    rig.box.tabs.append(tab)
                    for target in [macChat, boxPeer] {
                        // Working: a message waits in Kore's queue, no CLI started for it.
                        target.status.setRunning(true)
                        if opened {
                            target.arsenalOrigins = Chat.origins(madeBy: rig.boxChat)
                            target.opener = ArsenalOpener(by: Workspace.openerKey(rig.boxChat), turn: nil)
                        } else {
                            // Readable to it either way: its own access is on.
                            AgentGrants.set(.watch, chat: target.id.uuidString)
                        }
                    }
                    AgentGrants.set(tier, chat: rig.boxChat.id.uuidString)
                    for (target, otherDevice) in [(boxPeer, false), (macChat, true)] {
                        for command in commands {
                            let result = await rig.call(command.tool, command.args(AgentReads.short(target.id.uuidString)))
                            // Another chat's reminder is Window's, though one's own is any tier's.
                            let floor = command.command == "chat.remind" ? AgentTier.own : .watch
                            let allowed = AgentCommand.allowed(tier).contains { $0.name == command.command } && tier >= floor && (!otherDevice || tier >= .device)
                            #expect(
                                (result.code == "tier") == !allowed,
                                "\(cli) \(tier) \(opened ? "opened" : "not opened") \(otherDevice ? "Mac" : "box") \(command.tool): \(result.code ?? "ok") \(result.text)")
                            // At Workspace the window is in reach: the device is why. (At Window the Mac chat's
                            // window is another window, said first.)
                            if !allowed, otherDevice, tier == .drive {
                                #expect(result.text == AgentTools.otherDeviceLine(has: tier.rawValue), "\(command.tool): \(result.text)")
                            }
                            walked += 1
                        }
                    }
                    // A new chat on the Mac from the box: Device's; on its own box, the tier's.
                    let onMac = await rig.call("kore_new_chat", ["place": .string("mac"), "silent": .bool(true)])
                    let mayNew = AgentCommand.allowed(tier).contains { $0.name == "chat.new" }
                    #expect((onMac.code == "tier") == !(mayNew && tier >= .device), "\(cli) \(tier) new on the Mac: \(onMac.code ?? "ok") \(onMac.text)")
                    let onBox = await rig.call("kore_new_chat", ["silent": .bool(true)])
                    #expect((onBox.code == "tier") == !mayNew, "\(cli) \(tier) new on the box: \(onBox.code ?? "ok") \(onBox.text)")
                }
            }
            #expect(walked == 4 * 2 * 2 * commands.count)
        }
    }
}
