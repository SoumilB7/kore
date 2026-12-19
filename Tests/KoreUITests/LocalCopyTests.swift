import Foundation
import KoreCore
import KoreModel
import Testing

@testable import KoreUI
@testable import src

@MainActor
@Suite("Continue on the local copy")
struct LocalCopyTests {
    private let folder = URL(fileURLWithPath: "/kore-local-copy-tests/app")

    @Test func theBoxWindowsChatsAndTheirGroupsBecomeTheRecord() {
        let (plan, notes, fix, again) = (UUID(), UUID(), UUID(), UUID())
        var groups = TabGroups()
        let group = TabGroup(name: "Trip", color: .teal)
        groups.add(group)
        groups.set(plan, to: group.id)
        groups.set(notes, to: group.id)
        let record = LocalCopyRecord.of(
            alias: "mybox", box: "/home/me/app", mac: folder.path,
            tabs: [(plan, "c1", "claude", "Plan the trip"), (notes, nil, nil, "notes.md"), (fix, "c2", "codex", "Fix it"), (again, "c1", "claude", "Plan the trip")],
            groups: groups)
        #expect(record.chats.map(\.id) == ["c1", "c2"])
        #expect(record.chats.map(\.provider) == ["claude", "codex"])
        #expect(record.groups?.members == [KeptTabGroups.Member(chat: "c1", group: group.id)])
        #expect(record.groups?.groups.map(\.name) == ["Trip"])
        var closed = record
        closed.closed = ["c1"]
        #expect(closed.shown.map(\.id) == ["c2"])
        let alone = LocalCopyRecord.of(alias: "mybox", box: "/home/me/app", mac: folder.path, tabs: [(fix, "c2", "codex", "Fix it")], groups: TabGroups())
        #expect(alone.groups == nil)
    }

    @Test func eachMacFolderKeepsOneRecord() throws {
        let defaults = try #require(UserDefaults(suiteName: "kore-local-copy-\(UUID().uuidString)"))
        let a = LocalCopyRecord(alias: "mybox", box: "/home/me/a", mac: "/Users/me/a")
        var b = LocalCopyRecord(alias: "mybox", box: "/home/me/b", mac: "/Users/me/b")
        LocalCopies.save(a, defaults)
        LocalCopies.save(b, defaults)
        b.closed = ["c9"]
        LocalCopies.save(b, defaults)
        #expect(LocalCopies.all(defaults).count == 2)
        #expect(LocalCopies.record(mac: "/Users/me/b", defaults)?.closed == ["c9"])
        LocalCopies.drop(mac: "/Users/me/a", defaults)
        LocalCopies.drop(mac: "/Users/me/b", defaults)
        #expect(LocalCopies.all(defaults).isEmpty)
        #expect(defaults.object(forKey: LocalCopies.key) == nil)
    }

    @Test func continueIsOfferedOnlyForALocalFolderThatIsThereAndKeysItByItsRealPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kore-local-copy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real/app")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real.deletingLastPathComponent())
        let canonical = AppModel.canonical(real).standardizedFileURL.path
        #expect(LocalCopy.localFolder(link.appendingPathComponent("app").path) == canonical)
        #expect(LocalCopy.localFolder(real.path) == canonical)
        #expect(LocalCopy.localFolder(root.appendingPathComponent("gone").path) == nil)
        let file = root.appendingPathComponent("file")
        try Data().write(to: file)
        #expect(LocalCopy.localFolder(file.path) == nil)
    }

    @Test func theCueSaysWhereTheWindowIsAndOffersResyncOnlyOnceTheBoxIsBack() {
        func said(_ cue: (lead: String, action: String?)) -> String { [cue.lead, cue.action].compactMap(\.self).joined(separator: " · ") }
        #expect(said(LocalCopy.cue(name: "mybox", back: false, resyncing: false, line: nil)) == "mybox can't be reached · local copy")
        #expect(said(LocalCopy.cue(name: "mybox", back: true, resyncing: false, line: nil)) == "mybox is back · Resync")
        #expect(said(LocalCopy.cue(name: "mybox", back: true, resyncing: true, line: nil)) == "Resyncing with mybox…")
        #expect(said(LocalCopy.cue(name: "mybox", back: true, resyncing: false, line: "Kept both: a (mybox).txt")) == "Kept both: a (mybox).txt · Resync")
        #expect(said(LocalCopy.cue(name: "mybox", back: false, resyncing: false, line: "Can't reach mybox · nothing changed")) == "Can't reach mybox · nothing changed")
        #expect(ReplicaLine.awayLine("mybox", back: false) == "on mybox · can't be reached now")
        #expect(ReplicaLine.awayLine("mybox", back: true) == "on mybox · Resync to use it")
    }

    @Test func onlyChatsStartedHereGoToTheBox() {
        func tab(_ chat: Chat?) -> ChatTab {
            let tab = ChatTab()
            tab.chat = chat
            return tab
        }
        func talked(_ chat: Chat, _ session: String) -> Chat {
            chat.status.apply(.sessionIdentified(session))
            chat.status.apply(.userMessage(text: "hello", attachments: []))
            return chat
        }
        let older = talked(Chat(provider: .claude, folder: folder), "0ld00000-0000-4000-8000-000000000000")
        let resumed = Chat(provider: .codex, folder: folder, resume: SessionSummary(id: "re5u0000-0000-4000-8000-000000000000", agent: .codex, title: "Old", updated: .now))
        let fresh = talked(Chat(provider: .claude, folder: folder), "f7e50000-0000-4000-8000-000000000000")
        let codex = talked(Chat(provider: .codex, folder: folder), "c0de0000-0000-4000-8000-000000000000")
        let empty = Chat(provider: .claude, folder: folder)
        let keptResumed = Chat(provider: .claude, folder: folder, resume: SessionSummary(id: "4e9t0000-0000-4000-8000-000000000000", agent: .claude, title: "Mine", updated: .now))
        let tabs = [tab(older), tab(resumed), tab(fresh), tab(codex), tab(empty), tab(keptResumed), tab(nil)]
        let started = LocalCopy.started(tabs, before: [ObjectIdentifier(older)], kept: ["4e9t0000-0000-4000-8000-000000000000"])
        #expect(started.compactMap(\.chat).map(ObjectIdentifier.init) == [fresh, codex, keptResumed].map(ObjectIdentifier.init))
    }
}
