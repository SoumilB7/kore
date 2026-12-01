import AgentTools
import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// A box chat at Auto with Act unlimited stops and closes a box chat told Always allow, as a Mac
/// chat does (`TakeAwayReachTests`), while a message stays out of reach (the owner, 2026-11-28).
extension HostArsenalTests {
    @Test func aBoxChatStopsAndClosesAnAlwaysAllowedOneButDoesNotSend() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        let me = try caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        let mine = try #require(rig.host.live(hc))
        let theirs = try #require(rig.host.live(target))
        rig.host.arsenalSaid("drive", hc)
        mine.setMode("auto", remember: false)
        theirs.setMode("auto", remember: false)
        theirs.alwaysAllowed = true
        let short = AgentRefs.short(target.id)
        let sent = await ask("kore_send", me, socket: socket, ["chat": short, "text": "hello"])
        #expect(!sent.ok && sent.text.contains("That chat was told Always allow and this one wasn't: only you drive it."), "\(sent.text)")
        let stopped = await ask("kore_stop", me, socket: socket, ["chat": short])
        #expect(stopped.ok, "\(stopped.text)")
        // A lower mode reaches it; a raise back to the caller's own mode doesn't.
        let lowered = await ask("kore_lower_mode", me, socket: socket, ["chat": short, "to": "default"])
        #expect(lowered.ok, "\(lowered.text)")
        for _ in 0..<5000 where theirs.controls.activeMode.id != "default" { await Task.yield() }
        #expect(theirs.controls.activeMode.id == "default")
        let raised = await ask("kore_lower_mode", me, socket: socket, ["chat": short, "to": "auto"])
        #expect(!raised.ok && raised.text.contains("That chat was told Always allow and this one wasn't: only you drive it."), "\(raised.text)")
        let closed = await ask("kore_close", me, socket: socket, ["chat": target.id])
        #expect(closed.ok && (Self.data(closed.text)["message"] as? String ?? closed.text).hasPrefix("Closed"), "\(closed.text)")
    }
}
