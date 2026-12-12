import Foundation
import LinkProtocol
import Testing

@testable import AgentTools
@testable import KoreHost

@Suite("chat.new's wait")
struct NewChatWaitTests {
    @Test func chatNewWithAFolderWaitsLonger() throws {
        #expect(AgentTools.answerWait("chat.new") == 10)
        #expect(AgentTools.answerWait("chat.new", ["folder": "mybox:~"]) == 60)
        #expect(HostToolServer.wait("kore_new_chat", .object(["folder": .string("mybox:~")])) == 80)
        #expect(HostToolServer.wait("kore_new_chat", .object([:])) == 30)
        final class Noted: AgentCalls {
            var waits: [Int] = []
            func run(_ command: String, _ args: AgentTools.Object) throws(AgentFailure) -> AgentTools.Object { ["message": "ok"] }
            func timeout(_ seconds: Int) { waits.append(seconds) }
            func nextRaw() throws(AgentFailure) -> Data? { nil }
        }
        let noted = Noted()
        try Drive.run("new", noted, Reads.Options(["--folder", "mybox:~"]))
        #expect(noted.waits == [60])
    }
}
