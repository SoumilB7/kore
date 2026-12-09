import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14 S6d on the box: a phone says `layout-authority` in its KoreNet hello, and lays out a
/// box's windows as a Mac does once the box keeps its own layout (D4 C), its chats' reminders
/// too (D9); a phone that doesn't say it is told to update (D17).
extension NetPhoneHostTests {
    @Test func aPhoneThatSaysItLaysOutABoxsWindowsAndSetsItsReminders() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let host = rig.rig.host
        let phone = Device("pixel", kind: .phone)
        try rig.store.book.update { $0.append(phoneRecord(rig, phone, raise: SoftwareIdentity())) }
        let a = try #require(host.newChat(folder: rig.rig.folder.path, provider: "claude", modelId: nil))
        let b = try #require(host.newChat(folder: rig.rig.folder.path, provider: "claude", modelId: nil))
        let made = LayoutExport(export: "e1", dryRun: false, windows: [LayoutWindow(folder: rig.rig.folder.path, chatIds: [a.id, b.id], editedAt: 1)])
        #expect(host.layoutImport(made, id: "1").ok)
        func order() -> [String] { host.windows.first { $0.path == rig.rig.folder.path }?.tabs.map(\.id) ?? [] }
        #expect(order() == [LayoutWindow.chatTab(a.id), LayoutWindow.chatTab(b.id)])

        let d = try dial(rig, phone, linkCaps: ["deflate", LayoutExport.authorityCap])
        try await d.next("attn.state")
        d.send(#"{"t":"cmd","id":"m1","cmd":{"type":"tab.move","tabId":"\#(LayoutWindow.chatTab(b.id))","index":0}}"#)
        let moved = try await d.next("result", id: "m1")
        #expect(moved["ok"] as? Bool == true, "\(moved.fields)")
        #expect(order() == [LayoutWindow.chatTab(b.id), LayoutWindow.chatTab(a.id)])
        d.send(#"{"t":"cmd","id":"g1","cmd":{"type":"group.set","tabId":"\#(LayoutWindow.chatTab(a.id))","groupId":"new"}}"#)
        let grouped = try await d.next("result", id: "g1")
        #expect(grouped["ok"] as? Bool == true && host.windows.first { $0.path == rig.rig.folder.path }?.groups?.count == 1, "\(grouped.fields)")
        d.send(#"{"t":"cmd","id":"r1","cmd":{"type":"chat.reminder","chatId":"\#(a.id)","reminder":{"at":4000000000000,"zone":"Asia/Kolkata"}}}"#)
        let reminded = try await d.next("result", id: "r1")
        #expect(reminded["ok"] as? Bool == true && a.record.reminder?.at == 4_000_000_000_000 && a.record.reminder?.zone == "Asia/Kolkata", "\(reminded.fields)")
        d.send(#"{"t":"cmd","id":"r2","cmd":{"type":"chat.reminder","chatId":"\#(a.id)"}}"#)
        #expect(try await d.next("result", id: "r2")["ok"] as? Bool == true && a.record.reminder == nil)

        // A phone that doesn't say it: told to update, the layout as it was.
        let older = Device("old pixel", kind: .phone)
        try rig.store.book.update { $0.append(phoneRecord(rig, older, raise: SoftwareIdentity())) }
        let o = try dial(rig, older, linkCaps: ["deflate"])
        try await o.next("attn.state")
        o.send(#"{"t":"cmd","id":"m2","cmd":{"type":"tab.move","tabId":"\#(LayoutWindow.chatTab(a.id))","index":0}}"#)
        let refused = try await o.next("result", id: "m2")
        #expect(refused["ok"] as? Bool == false && refused["message"] as? String == LayoutResult.updateKore, "\(refused.fields)")
        #expect(order() == [LayoutWindow.chatTab(b.id), LayoutWindow.chatTab(a.id)])
    }
}
