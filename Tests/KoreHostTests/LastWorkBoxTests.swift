import Foundation
import Testing

@testable import KoreCore
@testable import KoreHost
@testable import LinkProtocol

/// `fs.work`: a box folder's last work, kept by the box (the Mac only asks): in its home or a
/// served folder only, never through a link out; none said as ok with no `work`.
@Suite("kore-host last work", .serialized)
struct LastWorkBoxTests {
    private struct Rig {
        let root: String
        let home: String
        let work: String
        let outside: String
        var files: HostFiles { HostFiles(home: home, served: [work]) }

        init() throws {
            root = "/tmp/klw-\(UUID().uuidString.prefix(8))"
            home = root + "/home"
            work = home + "/work"
            outside = root + "/secret"
            for folder in [work + "/src", outside] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
            try FileManager.default.createSymbolicLink(atPath: work + "/escape", withDestinationPath: outside)
        }

        func finish() { try? FileManager.default.removeItem(atPath: root) }
    }

    @Test func aServedFolderSaysItsLastWorkOrNone() throws {
        let rig = try Rig()
        defer { rig.finish() }
        let seen = LastWorkSeen(chat: "c_1", cli: "codex", title: "Fix the login", at: 1_700_000_000)
        var asked: [String] = []
        let result = rig.files.work(id: "1", path: rig.work + "/src") { asked.append($0); return $0 == rig.work + "/src" ? seen : nil }
        #expect(result.ok && result.work == seen && asked == [rig.work + "/src"])
        let none = rig.files.work(id: "2", path: rig.work) { _ in nil }
        #expect(none.ok && none.work == nil)
        // The wire carries it whole.
        let back = try JSONDecoder().decode(FilesResult.self, from: JSONEncoder().encode(result))
        #expect(back.work == seen)
    }

    @Test func outsideOrThroughALinkIsRefusedUnasked() throws {
        let rig = try Rig()
        defer { rig.finish() }
        var asked = 0
        let look: (String) -> LastWorkSeen? = { _ in asked += 1; return nil }
        #expect(rig.files.work(id: "1", path: rig.outside, look: look).code == .deniedPath)
        #expect(rig.files.work(id: "2", path: rig.work + "/escape", look: look).code == .deniedPath)
        #expect(asked == 0)
        #expect(LinkPolicy.checkBox(.fsWork, ControlArgs(path: rig.work), nil, control: .full) == .allow)
        #expect(LinkPolicy.checkBox(.fsWork, ControlArgs(path: rig.work), nil, control: .standard) != .allow)
        #expect(LinkPolicy.checkBox(.fsWork, ControlArgs(path: "work"), nil, control: .full) != .allow)
    }
}
