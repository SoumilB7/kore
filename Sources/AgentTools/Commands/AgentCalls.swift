import Foundation

package enum AgentFailure: Error {
    case unreachable
    case notKore
    case refused(code: String, message: String)
    case closed
    case timedOut
}

package protocol AgentCalls: AnyObject {
    func run(_ command: String, _ args: AgentTools.Object) throws(AgentFailure) -> AgentTools.Object
    func timeout(_ seconds: Int)
    func nextRaw() throws(AgentFailure) -> Data?
    var reports: [String] { get }
}

extension AgentCalls {
    func run(_ command: String) throws(AgentFailure) -> AgentTools.Object { try run(command, [:]) }
    package var reports: [String] { [] }
}
