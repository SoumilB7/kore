import Foundation
import HostClient
import Testing

@testable import KoreUI

@MainActor
@Suite("welcome names a rekeyed box")
struct WelcomeTitleTests {
    @Test func aRekeyedBoxIsMyboxOnTheWelcomeAndInChatLines() {
        let device = UUID()
        let id = device.uuidString.lowercased()
        NodeDirectory.shared.upsert(.init(device: device, name: "mybox", ssh: "mybox-cf", nodeKey: "nodekey:b", identityKey: Data([1]), enrolled: true, rekeyed: true))
        defer { NodeDirectory.shared.forget(id) }
        #expect(WelcomeView.title(id) == "mybox")
        #expect(WelcomeView.title(nil) == "Kore")
        #expect(WelcomeView.title("plainbox") == "plainbox")
        let spot = ChatSpot.box(alias: id, folder: "/home/me/kore")
        #expect(spot.shown == "kore on mybox" && spot.destination == "mybox")
    }
}
