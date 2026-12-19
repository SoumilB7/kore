import Foundation
import Testing

@testable import KoreUI

@Suite("Updates")
struct UpdaterTests {
    @Test func versionsCompareByNumberNotText() {
        #expect(Updater.newer("0.10.0", than: "0.9.3"))
        #expect(Updater.newer("0.3", than: "0.2.9"))
        #expect(!Updater.newer("0.2.3", than: "0.2.3"))
        #expect(!Updater.newer("0.2.3", than: "0.2.3.0"))
        #expect(!Updater.newer("0.2.2", than: "0.2.10"))
    }

    @Test func aReleaseIsItsTagWithoutTheV() {
        #expect(Updater.tag(Data(#"{"tag_name":"v0.3.0","name":"Kore 0.3.0"}"#.utf8)) == "0.3.0")
        #expect(Updater.tag(Data(#"{"tag_name":"0.3.0"}"#.utf8)) == "0.3.0")
        #expect(Updater.tag(Data(#"{"message":"Not Found"}"#.utf8)) == nil)
    }

    @Test func theInstallerIsPinnedToThePlainVersionFound() {
        let line = "set -o pipefail; curl -fsSL https://raw.githubusercontent.com/SoumilB7/kore/main/install.sh | bash"
        #expect(Updater.installLine("0.3.0") == line + " -s -- v0.3.0")
        #expect(Updater.installLine("0.3.0; rm -rf ~") == line)
        #expect(Updater.installLine("") == line)
    }

    @Test func anInstallThatFailedAfterTheQuitShowsItsReasonOnceOnTheCue() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("updater-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(Updater.takeFailure(in: folder) == nil)
        try "0.3.15\tCouldn't put the new Kore in place: the old one is back.\n".write(to: folder.appendingPathComponent("update-failed"), atomically: true, encoding: .utf8)
        #expect(Updater.takeFailure(in: folder) == .failed("0.3.15", "Couldn't put the new Kore in place: the old one is back."))
        #expect(Updater.takeFailure(in: folder) == nil, "read once")
        try "\tno version\n".write(to: folder.appendingPathComponent("update-failed"), atomically: true, encoding: .utf8)
        #expect(Updater.takeFailure(in: folder) == nil)
    }

    @Test func theReleaseCheckKeepsAFailureForThatRelease() {
        let failed = Updater.State.failed("0.3.15", "Not enough free space")
        #expect(Updater.state(after: failed, latest: "0.3.15", version: "0.3.14") == nil)
        #expect(Updater.state(after: failed, latest: "0.3.16", version: "0.3.14") == .available("0.3.16"))
        #expect(Updater.state(after: .installing("0.3.15", since: .distantPast), latest: "0.3.15", version: "0.3.14") == nil)
        #expect(Updater.state(after: .current, latest: "0.3.15", version: "0.3.14") == .available("0.3.15"))
        #expect(Updater.state(after: .available("0.3.15"), latest: "0.3.15", version: "0.3.15") == .current)
    }
}
