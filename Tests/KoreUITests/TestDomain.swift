import Foundation

/// A named defaults domain of this clone's own. Named domains are shared by every process of this
/// user (cfprefsd): a fixed name was cleared or changed by another clone's test run at the same
/// moment (0.3.13's gates, "no_channel" under load). One per clone, the same every run, so no file
/// is left behind per run.
func testDomain(_ name: String, root: String = TestDomain.root) -> String { "\(name)-\(TestDomain.stable(root))" }

enum TestDomain {
    /// This clone's folder (three up from this file: Tests/<target>/).
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path

    /// FNV-1a: the same in every process (`hashValue` isn't).
    static func stable(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return String(hash, radix: 36)
    }
}
