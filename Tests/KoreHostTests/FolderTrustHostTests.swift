import Foundation
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// A box folder's trust is the Mac's to decide (`folder.trust`, a full grant only); the box keeps
/// it, and its chats' launches there read it. A folder no Mac decided launches as before.
@Suite("kore-host folder trust", .serialized)
@MainActor
struct FolderTrustHostTests {
    @Test func onlyAMacsFullGrantDecidesAFoldersTrust() {
        let args = ControlArgs(on: true, path: "/home/u/app")
        #expect(LinkPolicy.checkBox(.folderTrust, args, nil, control: .full) == .allow)
        #expect(LinkPolicy.checkBox(.folderTrust, args, nil, control: .standard) == .deny(.deniedControl, "That needs a grant with full control."))
        #expect(LinkPolicy.checkBox(.folderTrust, ControlArgs(path: "/home/u/app"), nil, control: .full) == .deny(.invalid, "Name the folder and on or off."))
        #expect(LinkPolicy.checkBox(.folderTrust, ControlArgs(on: false, path: "relative"), nil, control: .full) == .deny(.invalid, "Name the folder and on or off."))
    }

    @Test func aBoxChatsLaunchReadsTheFoldersTrust() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("khtrust-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let services = HostServices()
        let trust = FolderTrust(file: root.appendingPathComponent("folder-trust.json"), undecided: .trusted)
        services.folderTrust = trust
        var made: BackendOptions?
        services.backend = { provider, options in
            made = options
            return provider.makeBackend(options)
        }
        let folder = root.appendingPathComponent("app")
        _ = services.makeBackend(.claude, BackendOptions(folder: folder, mode: "default"))
        // Undecided on the box: as before trust.
        #expect(made?.restricted?() == false)
        trust.set(folder, .restricted)
        // Read at each launch: the change is taken by the next one.
        #expect(made?.restricted?() == true)
        #expect(FolderTrust(file: root.appendingPathComponent("folder-trust.json"), undecided: .trusted).isRestricted(folder))
    }
}
