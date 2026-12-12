import AppKit
import Foundation
@testable import KoreUI
@testable import LinkProtocol
@testable import src
import Testing

@testable import KoreLink

extension MacNetTests {
    @Test func aPhonesFingerprintRaisesTheCLIToFullAccessNotArsenalsDevice() async throws {
        let rig = try MacRig()
        defer { rig.finish() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-d13-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let workspace = Workspace.forWindow(folder, restore: false)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        workspace.window = window
        defer { workspace.window = nil }
        let chat = try #require(workspace.startChatFromLink(provider: "claude"))
        chat.setMode("auto", remember: false)
        let id = chat.id.uuidString
        let pixel = Phone()
        try rig.allow(pixel)
        let phone = try rig.dial(pixel)
        await phone.next("attn.state")
        phone.send(#"{"t":"cmd","id":"u1","cmd":{"type":"chat.setMode","chatId":"\#(id)","modeId":"\#(ClaudeModes.fullAccess)"}}"#)
        let plain = await phone.next("result", id: "u1")
        #expect(plain["ok"] as? Bool == false && chat.controls.mode == "auto", "\(plain)")
        let first = try await challenge(phone, id: "c1", chatId: id, modeId: ClaudeModes.fullAccess)
        let raised = try await raise(phone, id: "r1", nonce: first, key: pixel.raise, chatId: id, modeId: ClaudeModes.fullAccess)
        #expect(raised["ok"] as? Bool == true && chat.controls.mode == ClaudeModes.fullAccess, "\(raised)")
        let second = try await challenge(phone, id: "c2", chatId: id, modeId: "arsenal.device")
        let device = try await raise(phone, id: "r2", nonce: second, key: pixel.raise, chatId: id, modeId: "arsenal.device")
        #expect(device["ok"] as? Bool == false && chat.arsenal != .device, "\(device)")
    }
}
