import Foundation
import Testing

@testable import KoreUI

/// What the folder watcher's queue lets through to main (L12): an install's or git's churn
/// stays off it; what the window shows or has open always reaches it.
@Suite("files watcher filter")
struct FilesStoreWatchTests {
    static let root = "/r"

    @Test func anInstallsChurnNeverReachesMain() {
        let churn = (0..<20_000).map { "/r/node_modules/pkg\($0 % 400)/lib/f\($0).js" }
            + (0..<5_000).map { "/r/.git/objects/\(String(format: "%02x", $0 % 256))/obj\($0)" }
        let kept = FilesStore.worth(churn + ["/r/package-lock.json", "/r/package-lock.json"], root: Self.root, scope: ([Self.root], []))
        #expect(kept == ["/r/package-lock.json"])
    }

    /// A build's output (git-ignored, tens of thousands of paths) stays off main too: SwiftPM's,
    /// Cargo's, a bundler's, Next's, Xcode's; a source file named like one doesn't count, nor
    /// does the project's own place.
    @Test func buildOutputNeverReachesMain() {
        let churn = [".build/debug", "target/release", "dist", "build/out", ".next/cache", "DerivedData/Kore/Build"].flatMap { folder in
            (0..<9_000).map { "/r/\(folder)/obj\($0).o" }
        }
        let kept = FilesStore.worth(churn + ["/r/Sources/build.swift", "/r/README.md"], root: Self.root, scope: ([Self.root], []))
        #expect(kept == ["/r/Sources/build.swift", "/r/README.md"])
        // A project that itself lives under a folder named "build".
        #expect(FilesStore.worth(["/home/build/app/main.c"], root: "/home/build/app", scope: (["/home/build/app"], [])) == ["/home/build/app/main.c"])
        // Listed in the Explorer, or open: heard.
        #expect(FilesStore.worth(["/r/dist/app.js", "/r/target/x.log"], root: Self.root, scope: ([Self.root, "/r/dist"], ["/r/target/x.log"]))
            == ["/r/dist/app.js", "/r/target/x.log"])
    }

    @Test func gitsOwnMovesAreKept() {
        let paths = ["/r/.git/index", "/r/.git/HEAD", "/r/.git/refs/heads/main", "/r/.git/logs/HEAD.lock", "/r/.git/objects/ab/cd"]
        #expect(FilesStore.worth(paths, root: Self.root, scope: ([Self.root], [])) == ["/r/.git/index", "/r/.git/HEAD", "/r/.git/refs/heads/main"])
    }

    /// A listed `node_modules` folder, or a file open from one, still hears its changes.
    @Test func whatIsShownOrOpenIsKept() {
        let listed = "/r/node_modules/left-pad"
        let open = "/r/node_modules/deep/x/index.js"
        let paths = [listed + "/index.js", listed, open, "/r/node_modules/other/a.js"]
        #expect(FilesStore.worth(paths, root: Self.root, scope: ([Self.root, listed], [open])) == [listed + "/index.js", listed, open])
    }
}
