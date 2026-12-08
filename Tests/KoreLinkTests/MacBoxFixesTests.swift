import AgentTools
import AppKit
import Foundation
@testable import HostClient
import KoreCore
import Testing

@testable import KoreHost
@testable import KoreLink
@testable import KoreUI
@testable import LinkProtocol
@testable import src

/// The Mac's side of today's box bugs (replica-eval SYNTHESIS §2): a box window against a
/// kore-host in this process, its chats' CLIs stand-ins (`LaunchRecorder`). Inside the agent
/// channel's suite: Stop all and the switch close the one channel and its grants, so these take
/// turns with its tests (a pass's check once failed with the socket closed under it).
extension AgentChannelTests {
    @MainActor
    @Suite("mac and box, today's fixes", .serialized)
    struct MacBoxFixesTests {
        @MainActor
        final class Rig {
            let root: URL
            let host: HostDaemon
            let paths: HostPaths
            let alias: String
            let connection: HostConnection
            let box: BoxBinding
            let window: Workspace
            var app: URL { root.appendingPathComponent("app") }

            init() async throws {
                root = URL(fileURLWithPath: "/tmp/kmb-\(UUID().uuidString.prefix(6))")
                try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
                paths = HostPaths(environment: [
                    "HOME": root.path, "XDG_STATE_HOME": root.appendingPathComponent(".state").path,
                    "XDG_RUNTIME_DIR": root.appendingPathComponent(".run").path, "XDG_CONFIG_HOME": root.appendingPathComponent(".config").path,
                ])
                try HostConfig(folders: [root.path, root.appendingPathComponent("app").path]).save(paths.config)
                host = HostDaemon.forTest(paths: paths)
                host.sessionEnv["HOME"] = root.path
                host.pastSessions = { _, _ in [] }
                host.services.backend = { _, options in LaunchRecorder(options) }
                // A chat's tool call from this process, known by its pass (its CLI's process stands in).
                host.callerChat = { [weak host] _, ask in
                    guard let chat = host?.chat(ask.chatId)?.chat, HostDaemon.same(chat.agentPass, ask.pass) else { return nil }
                    return chat.id.uuidString
                }
                try host.start()
                let grant = try GrantStore(paths.grants).allow("laptop", control: .full, socket: paths.socket)
                alias = "kmb-\(UUID().uuidString.prefix(6))"
                let socket = paths.socket.path
                connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: root.appendingPathComponent(".cache"))) {
                    MoveDaemonTransport(path: socket, grant: grant)
                }
                HostConnection.adopt(connection)
                box = BoxBinding(alias: alias, folder: root.appendingPathComponent("app").path)
                window = Workspace(folder: box.folderURL, restore: false, box: box)
                box.workspace = window
                box.windowOpened()
                try #require(await Self.soon { self.connection.isOnline })
            }

            func ids() -> [String] { window.tabs.compactMap { ($0.chat?.services as? BoxChatServices)?.chatId } }

            func finish() {
                box.windowClosed()
                HostConnection.forget(alias)
                host.stop()
                try? FileManager.default.removeItem(at: root)
            }

            static func soon(_ seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
                let end = Date().addingTimeInterval(seconds)
                while Date() < end {
                    if condition() { return true }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return condition()
            }
        }

        // MARK: T2

        /// A box's link as a Stop all sees it: answers as told.
        @MainActor final class FakeStop: BoxStopLink {
            var answers: [Bool]
            var asked = 0
            var spare: [[String]] = []
            var boxDevice: UUID?
            init(_ answers: [Bool]) { self.answers = answers }
            func stopArsenal(spare: [String], switchOff: Bool) async -> Bool {
                asked += 1
                self.spare.append(spare)
                return answers.isEmpty ? true : answers.removeFirst()
            }
            func switchArsenalOn(rev: Int?) async -> Bool { true }
        }

        /// T2: Stop all goes to every box; one not linked (or lost before it answered) is owed it, kept
        /// across a quit, and sent it when it links; a box owed nothing hears nothing.
        @Test func aStopAllIsOwedToABoxAwayUntilItLinks() async throws {
            let suite = "kore-stops-\(UUID().uuidString.prefix(6))"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let stops = BoxStops()
            stops.defaults = defaults
            let here = FakeStop([true]), lost = FakeStop([false])
            stops.boxes = { ["here", "lost", "away"] }
            stops.linked = { key in key == "here" ? here : key == "lost" ? lost : nil }
            stops.stopAll()
            #expect(await Rig.soon { here.asked == 1 && lost.asked == 1 && stops.owed == ["lost", "away"] })
            // Kept across a quit.
            let again = BoxStops()
            again.defaults = defaults
            #expect(again.owed == ["lost", "away"])
            // Turned on here while away (after the Stop all): spared; one turned off again isn't, nor
            // one at a box owed nothing (FC2-2: no clocks).
            again.raised("away", chat: "c1", on: true)
            again.raised("away", chat: "c2", on: true)
            again.raised("away", chat: "c2", on: false)
            again.raised("here", chat: "c3", on: true)
            let away = FakeStop([true])
            again.linkedUp("away", away)
            again.linkedUp("lost", lost)
            #expect(await Rig.soon { again.owed.isEmpty })
            again.linkedUp("here", here)
            try await Task.sleep(for: .milliseconds(50))
            #expect(here.asked == 1 && away.asked == 1 && lost.asked == 2)
            #expect(away.spare == [["c1"]] && lost.spare.last == [] && again.raisedAway.isEmpty)
            // A raise before a Stop all is stopped by it.
            again.owed = ["away"]
            again.raised("away", chat: "c4", on: true)
            again.linked = { _ in nil }
            again.boxes = { ["away"] }
            again.stopAll()
            #expect(again.raisedAway["away"] == nil)
        }

        /// FC2-1: a Stop all owed to a box away still reaches it after it's rekeyed to its KoreNet id
        /// (its stores moved, the link known by the new key); a forgotten box is owed nothing.
        @Test func anOwedStopAllFollowsTheBoxThroughARekey() async throws {
            let suite = "kore-stops-\(UUID().uuidString.prefix(6))"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let stops = BoxStops()
            stops.defaults = defaults
            stops.boxes = { ["mine", "other", "gone"] }
            stops.linked = { _ in nil }
            stops.stopAll()
            #expect(stops.owed == ["mine", "other", "gone"])
            #expect(BoxChatStores.holds(defaults, "mine"))
            // The rekey moves the box's stores; forgetting one drops them.
            BoxChatStores.move(defaults, from: "mine", to: "n1")
            BoxChatStores.move(defaults, from: "gone", to: nil)
            #expect(stops.owed == ["n1", "other"])
            let rekeyed = FakeStop([true])
            stops.linkedUp("n1", rekeyed)
            #expect(await Rig.soon { rekeyed.asked == 1 && stops.owed == ["other"] })
        }

        /// T2: the Mac's Stop all, and its switch turned off, turn off Arsenal on a box chat this Mac
        /// has no tab for (in a folder no window here shows).
        @Test func stopAllAndTheSwitchReachABoxChatWithNoTabHere() async throws {
            let rig = try await Rig()
            defer { rig.finish() }
            let suite = "kore-stops-\(UUID().uuidString.prefix(6))"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let stops = BoxStops.shared
            let kept = (stops.defaults, stops.boxes, stops.linked)
            stops.defaults = defaults
            stops.boxes = { [rig.alias] }
            stops.linked = { $0 == rig.alias && rig.connection.isOnline ? rig.connection : nil }
            Arsenal.shared.reachBoxes()
            let wasAllowed = Arsenal.shared.allowed
            defer {
                (stops.defaults, stops.boxes, stops.linked) = kept
                Arsenal.shared.stopBoxes = {}
                Arsenal.shared.adopt(allowed: wasAllowed)
                AgentGrants.stopAll()
            }
            let home = try #require(rig.host.newChat(folder: rig.root.path, provider: "claude", modelId: nil))
            #expect(!rig.ids().contains(home.id))
            rig.host.arsenalSaid("drive", home)
            #expect(home.arsenal == "drive")
            Arsenal.shared.stopAll()
            #expect(await Rig.soon { home.arsenal == nil && stops.owed.isEmpty })
            // The switch turned off does the same.
            Arsenal.shared.adopt(allowed: true)
            rig.host.arsenalSaid("own", home)
            Arsenal.shared.setAllowed(false)
            #expect(await Rig.soon { home.arsenal == nil })
        }

        // MARK: T11

        /// T11: a chat closed (or archived) on the box, by a phone, another Mac or its own Arsenal,
        /// leaves its tab here too; nothing is closed back, and the others stay.
        @Test func aChatClosedOnTheBoxLeavesItsTabHere() async throws {
            let rig = try await Rig()
            defer { rig.finish() }
            let first = try #require(rig.host.newChat(folder: rig.app.path, provider: "claude", modelId: nil))
            let second = try #require(rig.host.newChat(folder: rig.app.path, provider: "claude", modelId: nil))
            #expect(await Rig.soon { rig.ids() == [first.id, second.id] })
            rig.host.close(second)
            #expect(await Rig.soon { rig.ids() == [first.id] }, "\(rig.ids())")
            #expect(rig.host.chat(first.id) != nil)
            // Archived on the box: the same.
            rig.host.close(first)
            #expect(await Rig.soon { rig.ids().isEmpty })
            #expect(!rig.box.canReopen)
        }

        // MARK: T20

        /// T20, the way production goes: a box chat's new chat, unplaced, is the box's own (the Mac
        /// never sees the call); this Mac's window takes it from the box's delta, as a tab at the end.
        @Test func aBoxChatsNewChatComesFromTheBoxAsATabAtTheEnd() async throws {
            let rig = try await Rig()
            defer { rig.finish() }
            let caller = try #require(rig.host.newChat(folder: rig.app.path, provider: "claude", modelId: nil))
            let other = try #require(rig.host.newChat(folder: rig.app.path, provider: "claude", modelId: nil))
            #expect(await Rig.soon { rig.ids() == [caller.id, other.id] })
            rig.host.arsenalSaid("drive", caller)
            let live = try #require(rig.host.live(caller))
            let env = ["KORE_AGENT_SOCKET": rig.paths.agentSocket.path, KoreReach.chatVariable: caller.id, "KORE_AGENT_PASS": live.agentPass]
            let text = await Task.detached {
                let result = HostToolServer.call("kore_new_chat", ["silent": true], env)
                return ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            }.value
            let made = (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["chat"] as? String
            let id = try #require(made, Comment(rawValue: text))
            #expect(rig.host.chat(id)?.arsenalOrigins.first == caller.id)
            #expect(await Rig.soon { rig.ids() == [caller.id, other.id, id] }, "\(rig.ids())")
        }
    }
}
