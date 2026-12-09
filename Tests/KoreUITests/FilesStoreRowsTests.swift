import Foundation
import Testing

@testable import KoreUI

/// The explorer finds the row showing a path through `FilesStore.places`, a chain's every folder
/// included: the row `Row.shows` names, first in order.
@MainActor
struct FilesStoreRowsTests {
    @Test func eachPathARowShowsFindsThatRow() {
        typealias Row = FilesStore.Row
        let rows = [
            Row(id: "/r/a/b/c", names: ["a", "b", "c"], depth: 0, isFolder: true, isOpen: true),
            Row(id: "/r/a/b/c/f.txt", names: ["f.txt"], depth: 1, isFolder: false, isOpen: false),
            Row(id: "/r/z", names: ["z"], depth: 0, isFolder: true, isOpen: false),
        ]
        let places = FilesStore.places(rows)
        for path in ["/r/a", "/r/a/b", "/r/a/b/c", "/r/a/b/c/f.txt", "/r/z", "/r/nothing"] {
            #expect(places[path] == rows.firstIndex { $0.shows(path) }, "\(path)")
        }
        #expect(places["/r/a/b"] == 0 && places["/r/z"] == 2)
    }
}
