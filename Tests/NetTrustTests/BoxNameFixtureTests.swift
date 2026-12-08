import Foundation
import KoreTrust
import Testing

/// `box-named.json`, as the phone reads it too (S5): the Mac's push names the box, the box's word
/// of a new name decodes, and a name the box wouldn't keep (blank, a control character) is none.
@Suite("box name fixture")
struct BoxNameFixtureTests {
    func frame(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value) }

    @Test func theFramesRead() throws {
        let fixture = try TestKit.fixture("box-named.json")
        let set = try #require(DevicesWire.decode(DevicesWire.Set.self, try frame(fixture["set"]!)))
        #expect(set.name == "build box" && set.merge == true)
        let told = try #require(DevicesWire.decode(BoxName.Told.self, try frame(fixture["told"]!)))
        #expect(told.t == BoxName.told && BoxName.clean(told.name) == "lab box")
        for refused in try #require(fixture["refused"] as? [[String: Any]]) {
            #expect(BoxName.clean(DevicesWire.decode(BoxName.Told.self, try frame(refused))?.name) == nil)
        }
        #expect(BoxName.clean("  build box ") == "build box" && BoxName.clean(String(repeating: "b", count: 80))?.count == BoxName.most)
    }
}
