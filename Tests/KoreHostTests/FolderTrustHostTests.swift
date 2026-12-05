import Foundation
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// A box folder's trust is the Mac's to decide (`folder.trust`, a full grant only); the box keeps
/// it, and its chats' launches there read it. A folder no Mac decided is restricted, as on the
/// Mac; the folders a box served before trust are trusted, once.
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
        let trust = FolderTrust(file: root.appendingPathComponent("folder-trust.json"))
        services.folderTrust = trust
        var made: BackendOptions?
        services.backend = { provider, options in
            made = options
            return provider.makeBackend(options)
        }
        let folder = root.appendingPathComponent("app")
        _ = services.makeBackend(.claude, BackendOptions(folder: folder, mode: "default"))
        // Undecided on the box: restricted, as on the Mac.
        #expect(made?.restricted?() == true)
        trust.set(folder, .trusted)
        // Read at each launch: the change is taken by the next one.
        #expect(made?.restricted?() == false)
        #expect(!FolderTrust(file: root.appendingPathComponent("folder-trust.json")).isRestricted(folder))
    }

    @Test func theFoldersABoxServedBeforeTrustAreTrustedOnceAndANewOneIsnt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("khtrust-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = HostPaths(environment: ["HOME": root.path, "XDG_STATE_HOME": root.appendingPathComponent("s").path,
                                            "XDG_RUNTIME_DIR": root.appendingPathComponent("r").path, "XDG_CONFIG_HOME": root.appendingPathComponent("c").path])
        let (old, later) = (root.appendingPathComponent("old").path, root.appendingPathComponent("later").path)
        // A config that can't be read: nothing seeded yet, the folders taken at the start that reads it.
        let unreadable = HostDaemon.folderTrust(paths, HostConfig(folders: [old], unreadable: "bad json"))
        #expect(unreadable.isNew && unreadable.isRestricted(URL(fileURLWithPath: old)))
        // The first start with trust: the folders it served are trusted.
        let first = HostDaemon.folderTrust(paths, HostConfig(folders: [old]))
        #expect(first.state(URL(fileURLWithPath: old)) == .trusted)
        // A later start: a folder added since is undecided, so restricted until a Mac decides.
        let next = HostDaemon.folderTrust(paths, HostConfig(folders: [old, later]))
        #expect(!next.isRestricted(URL(fileURLWithPath: old)))
        #expect(next.state(URL(fileURLWithPath: later)) == nil && next.isRestricted(URL(fileURLWithPath: later)))
        // The record is the box's own, 0600.
        let mode = try FileManager.default.attributesOfItem(atPath: next.file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
}
