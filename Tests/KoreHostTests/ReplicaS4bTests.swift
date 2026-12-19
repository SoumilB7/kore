import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("replica S4b on the box", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ReplicaS4bTests {
    func json(_ url: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func asides(_ rig: HostRig) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: rig.paths.state.path)) ?? []).filter { $0.contains(".bad-") }.sorted()
    }

    @Test func theBoxKeepsItsWindowsAndWhoLaysThemOutDormant() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let store = rig.host.layoutStore
        #expect(store.authority == BoxAuthority(mode: .legacy, generation: 0, writer: HostDaemon.version))
        #expect(rig.host.welcome(control: .full).caps.contains(LayoutExport.cap))
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let window = try #require(store.layout.windows.first)
        #expect(store.layout.version == BoxLayout.current && window.folder == rig.folder.path && window.chatIds == [a.id] && window.byBox == nil)
        let file = rig.paths.state.appendingPathComponent("windows.json")
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        let version = try json(file)["version"] as? Int
        #expect(mode == 0o600 && version == 1)
        #expect((try json(rig.paths.state.appendingPathComponent("authority.json")))["mode"] as? String == "legacy")
        let before = window.editedAt
        try await Task.sleep(for: .milliseconds(5))
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil))
        #expect(store.layout.windows.first?.chatIds == [a.id, b.id] && (store.layout.windows.first?.editedAt ?? 0) > before)
        let after = store.layout.windows.first?.editedAt
        a.setTitle("Renamed")
        rig.host.broadcast(windows: true, chats: [a])
        #expect(store.layout.windows.first?.editedAt == after)
        #expect(rig.host.chats.allSatisfy { $0.record.writer == HostDaemon.version })
    }

    @Test func unreadableStateIsKeptAsideRebuiltAndSaid() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        #expect(rig.host.layoutStore.note == nil && rig.host.switchExtras.stateNote == nil)
        rig.host.stop()
        try Data("{not json".utf8).write(to: rig.paths.state.appendingPathComponent("windows.json"))
        try Data(#"{"mode":"active","generation":"seven"}"#.utf8).write(to: rig.paths.state.appendingPathComponent("authority.json"))
        rig.restart()
        try rig.host.start()
        let store = rig.host.layoutStore
        #expect(store.authority.mode == .legacy && store.authority.generation == 0)
        #expect(store.layout.windows.first?.chatIds == [hc.id] && rig.host.chats.map(\.id) == [hc.id])
        #expect(asides(rig).count == 2 && asides(rig).allSatisfy { $0.hasPrefix("windows.json.bad-") || $0.hasPrefix("authority.json.bad-") })
        #expect(store.note != nil && rig.host.switchExtras.stateNote == store.note)
        rig.restart()
        try rig.host.start()
        #expect(rig.host.layoutStore.note == nil && asides(rig).count == 2)
    }

    @Test func aNewerBoxsFieldsAreKept() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try FileManager.default.createDirectory(at: rig.paths.state, withIntermediateDirectories: true)
        let authority = rig.paths.state.appendingPathComponent("authority.json")
        try Data(#"{"mode":"legacy","generation":3,"writer":"0.4.0","later":{"x":1}}"#.utf8).write(to: authority)
        let windows = rig.paths.state.appendingPathComponent("windows.json")
        let newer = #"{"version":2,"windows":[],"shape":"grid"}"#
        try Data(newer.utf8).write(to: windows)
        rig.restart()
        try rig.host.start()
        _ = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let kept = try json(authority)
        #expect(kept["later"] as? [String: Int] == ["x": 1] && kept["generation"] as? Int == 3 && kept["writer"] as? String == HostDaemon.version)
        #expect(try String(contentsOf: windows, encoding: .utf8) == newer)
    }

    @Test func anOlderBoxsWritesSinceForceAFreshDryRun() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        _ = rig.host.layoutImport(LayoutExport(export: "e1", windows: [LayoutWindow(folder: rig.folder.path, chatIds: [hc.id], editedAt: 1)]), id: "1")
        #expect(rig.host.layoutStore.authority.dryRun?.export == "e1")
        rig.restart()
        try rig.host.start()
        #expect(rig.host.layoutStore.authority.dryRun?.export == "e1")
        rig.host.stop()
        let meta = rig.paths.chats.appendingPathComponent(hc.id).appendingPathComponent("meta.json")
        var record = try json(meta)
        record["writer"] = nil
        try JSONSerialization.data(withJSONObject: record).write(to: meta)
        rig.restart()
        try rig.host.start()
        #expect(rig.host.layoutStore.authority.dryRun == nil)
        #expect(rig.host.chat(hc.id)?.record.writer == HostDaemon.version)
        let fresh = try HostRig()
        defer { fresh.finish() }
        try fresh.host.start()
        #expect(fresh.host.layoutStore.note == nil)
    }

    @Test func aDryRunSaysWhatItWouldTakeAndTakesNothing() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let layoutBefore = rig.host.layoutStore.layout
        let board = LayoutBoard(tabId: "b1", title: "Board", board: .init(sections: [.init(id: "s1", name: "Section 1", chatIds: [hc.id])]))
        let export = LayoutExport(
            export: "e2",
            windows: [
                LayoutWindow(folder: rig.folder.path, chatIds: [hc.id, "c-gone"], boards: [board], editedAt: 1),
                LayoutWindow(folder: "/nowhere", chatIds: [], editedAt: 1),
            ],
            reminders: [LayoutReminder(chatId: hc.id, reminder: LinkReminder(at: 1_900_000_000_000)), LayoutReminder(chatId: "c-gone", reminder: LinkReminder(at: 1))])
        let result = rig.host.layoutImport(export, id: "7")
        let items = try #require(result.receipt?.items)
        #expect(result.ok && result.receipt?.dryRun == true)
        try #require(items.map(\.outcome) == [.take, .take, .refuse, .take, .refuse])
        #expect(items[0].why == "1 of its chats aren't on the box." && items[1].ref == "b1" && items[2].ref == "/nowhere")
        let ran = try #require(rig.host.layoutStore.authority.dryRun)
        #expect(ran.export == "e2" && ran.taken == 3 && ran.refused == 2 && ran.writer == HostDaemon.version)
        #expect(rig.host.chats.map(\.id) == [hc.id] && rig.host.layoutStore.layout == layoutBefore && rig.host.layoutStore.authority.mode == .legacy)
        let many = LayoutExport(export: "e3", windows: (0...LayoutExport.windowsMax).map { LayoutWindow(folder: "/w\($0)", chatIds: [], editedAt: 1) })
        #expect(LinkPolicy.checkBox(.layoutImport, ControlArgs(layout: many), nil, control: .full) != .allow)
        #expect(LinkPolicy.checkBox(.layoutImport, ControlArgs(layout: export), nil, control: .standard) != .allow)
        #expect(LinkPolicy.checkBox(.layoutImport, ControlArgs(layout: export), nil, control: .full) == .allow)
        let wire = try JSONEncoder().encode(ControlArgs(chatId: "c", layout: export))
        #expect(try JSONDecoder().decode(ControlArgs.self, from: wire).layout == export)
    }

    @Test func aWindowCloseCutShortFinishesAtTheNextStart() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let store = rig.host.layoutStore
        #expect(store.begin(CloseBatch(folder: rig.folder.path, chatIds: [a.id, b.id], at: 1)))
        rig.host.close(a, prune: false)
        rig.restart()
        try rig.host.start()
        #expect(rig.host.chats.isEmpty && rig.host.closedChats.map(\.id).sorted() == [a.id, b.id].sorted())
        #expect(rig.host.isClosed(rig.folder.path) && rig.host.layoutStore.unfinished() == nil)
        let write = HostChat.write
        defer { HostChat.write = write }
        let mine = rig.root.lastPathComponent
        HostChat.write = { data, url in
            if url.lastPathComponent == "close-batch.json", url.path.contains(mine) { throw CocoaError(.fileWriteNoPermission) }
            try write(data, url)
        }
        #expect(!rig.host.layoutStore.begin(CloseBatch(folder: rig.folder.path, chatIds: [], at: 1)))
    }
}
