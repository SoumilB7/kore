import CoreFoundation
import Foundation
import KoreTestDefaults
import Testing

/// Kore's `.standard` writes land in this test process's own domain (`KoreTestDefaults`), never the
/// test runner's, which every test process on the Mac shares: bundles running side by side wiped
/// and wrote over each other's settings mid-test.
@Test func standardDefaultsAreThisProcesssOwn() {
    let key = "kore-own-defaults-\(UUID().uuidString)"
    UserDefaults.standard.set("set", forKey: key)
    defer { UserDefaults.standard.removeObject(forKey: key) }
    #expect(UserDefaults.standard.string(forKey: key) == "set")
    #expect(CFPreferencesCopyAppValue(key as CFString, kCFPreferencesCurrentApplication) == nil, "written to the shared domain")
    #expect(String(cString: kore_test_defaults()).hasPrefix("kore-tests-"))
}
