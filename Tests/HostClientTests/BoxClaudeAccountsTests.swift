import Foundation
import HostClient
import KoreCore
import KoreHost
import LinkProtocol
import Testing

@testable import src

@MainActor
@Suite(.serialized)
struct BoxClaudeAccountsTests {
    func rig() throws -> BoxRig {
        let rig = try BoxRig()
        let accounts = rig.root.appendingPathComponent(".config/claude-accounts")
        for name in ["ajinkya", "work"] {
            try FileManager.default.createDirectory(at: accounts.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        rig.host.sessionEnv = ["HOME": rig.root.path]
        rig.host.accounts.status = { folder in
            switch folder?.lastPathComponent {
            case nil: ["loggedIn": true, "email": "me@example.com"]
            case "ajinkya": ["loggedIn": true, "email": "ajinkya@onfinance.in", "subscriptionType": "max"]
            default: ["loggedIn": false]
            }
        }
        rig.host.accounts.usage = { folder in
            PlanReading(account: .init(plan: "Claude Max", email: folder?.lastPathComponent == "ajinkya" ? "ajinkya@onfinance.in" : "me@example.com", access: .plan), limits: nil)
        }
        return rig
    }

    @Test func theMacListsSwitchesAndReadsTheBoxsAccounts() async throws {
        let rig = try rig()
        defer { rig.finish() }
        let connection = rig.connection()
        connection.retain()
        #expect(await until { connection.isOnline })
        let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let accounts = connection.accounts
        accounts.viewing = (hc.id, rig.folder.path)

        #expect(await accounts.listClaude())
        #expect(accounts.claude.map(\.id) == ["main", "ajinkya", "work"])
        #expect(accounts.claude.map(\.signedIn) == [true, true, false])
        #expect(accounts.viewedLogin == "main")

        #expect(await accounts.switchClaude(to: "ajinkya") == nil)
        #expect(accounts.viewedLogin == "ajinkya" && hc.record.account == "ajinkya")
        #expect(rig.host.accounts.folderDefault(rig.folder.path) == "ajinkya")
        #expect(await accounts.switchClaude(to: "nobody") != nil)
        #expect(hc.record.account == "ajinkya")

        #expect(try await accounts.usage("claude", "ajinkya").account.email == "ajinkya@onfinance.in")
        let said = await connection.command { HostWire.refresh(id: $0, provider: "claude", chatId: hc.id) }
        #expect(said.account?.email == "ajinkya@onfinance.in")
    }
}
