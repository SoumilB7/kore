import Foundation
import Testing

@testable import KoreUI

@Suite("rename chooses the name")
struct NameSelectionTests {
    static func chosen(_ name: String, stem: Bool) -> String {
        (name as NSString).substring(with: NameSelection.range(name, stem: stem))
    }

    @Test(arguments: [
        ("notes.md", "notes"), ("archive.tar.gz", "archive.tar"), ("Makefile", "Makefile"), (".env", ".env"),
        (".config.json", ".config"), ("trailing.", "trailing."), ("a.b", "a"), ("名前.txt", "名前"), ("", ""),
    ])
    func aFileKeepsItsExtension(_ name: String, _ expected: String) {
        #expect(Self.chosen(name, stem: true) == expected)
    }

    @Test(arguments: ["docs", "v1.2", ".git", "My Chat · draft"])
    func anyOtherNameIsChosenWhole(_ name: String) {
        #expect(Self.chosen(name, stem: false) == name)
    }
}
