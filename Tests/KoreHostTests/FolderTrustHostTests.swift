import Foundation
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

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
        #expect(made?.restricted?() == true)
        trust.set(folder, .trusted)
        #expect(made?.restricted?() == false)
        #expect(!FolderTrust(file: root.appendingPathComponent("folder-trust.json")).isRestricted(folder))
    }

    @Test func theFoldersABoxServedBeforeTrustAreTrustedOnceAndANewOneIsnt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("khtrust-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = HostPaths(environment: ["HOME": root.path, "XDG_STATE_HOME": root.appendingPathComponent("s").path,
                                            "XDG_RUNTIME_DIR": root.appendingPathComponent("r").path, "XDG_CONFIG_HOME": root.appendingPathComponent("c").path])
        let (old, later) = (root.appendingPathComponent("old").path, root.appendingPathComponent("later").path)
        let unreadable = HostDaemon.folderTrust(paths, HostConfig(folders: [old], unreadable: "bad json"))
        #expect(unreadable.isNew && unreadable.isRestricted(URL(fileURLWithPath: old)))
        let first = HostDaemon.folderTrust(paths, HostConfig(folders: [old]))
        #expect(first.state(URL(fileURLWithPath: old)) == .trusted)
        let next = HostDaemon.folderTrust(paths, HostConfig(folders: [old, later]))
        #expect(!next.isRestricted(URL(fileURLWithPath: old)))
        #expect(next.state(URL(fileURLWithPath: later)) == nil && next.isRestricted(URL(fileURLWithPath: later)))
        let mode = try FileManager.default.attributesOfItem(atPath: next.file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }
}
