import Foundation
@testable import HostClient
import KoreCore
import KoreNet
@testable import LinkProtocol
import Testing

extension NetLinkTests {
    @Test func aPictureLoadingWhileTheLinkMovesToKoreNetStillArrives() async throws {
        let rig = try await standbyRig("astra-f081")
        defer { finish(rig) }
        let (connection, box, ssh) = (rig.connection, rig.box, rig.ssh)
        let loading = Task { await connection.download(chatId: "c1", ref: "img1", most: 1_000) }
        #expect(await ssh.next("blob.get") != nil)
        rig.netUp.value = true
        connection.preferNet()
        #expect(await until(10) { box.commands("folders.list").count == 1 })
        let probe = try #require(box.commands("folders.list").first?["id"] as? String)
        box.reply(0, json: ["t": "result", "ok": true, "id": probe, "folders": [] as [Any]])
        #expect(await until(10) { connection.route == .net })
        #expect(await until(10) { !box.sent("blob.get", session: 0).isEmpty })
        let again = try #require(box.sent("blob.get", session: 0).first?["id"] as? String)
        box.reply(0, json: ["t": "blob.chunk", "id": again, "mime": "image/png", "offset": 0, "total": 3, "data": "YWJj"])
        #expect(await loading.value == Data("abc".utf8))
        #expect(connection.isOnline && connection.route == .net)
    }
}
