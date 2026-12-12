import CoreFoundation
import Foundation
import KoreTestDefaults
import Testing

@Test func standardDefaultsAreThisProcesssOwn() {
    let key = "kore-own-defaults-\(UUID().uuidString)"
    UserDefaults.standard.set("set", forKey: key)
    defer { UserDefaults.standard.removeObject(forKey: key) }
    #expect(UserDefaults.standard.string(forKey: key) == "set")
    #expect(CFPreferencesCopyAppValue(key as CFString, kCFPreferencesCurrentApplication) == nil, "written to the shared domain")
    #expect(String(cString: kore_test_defaults()).hasPrefix("kore-tests-"))
}
