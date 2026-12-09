import AgentTools
import Foundation
import src

package enum HostAskHook {
    package static func run(_ arguments: [String] = []) -> Int32 { KoreAskList.runHook(arguments) }

    @MainActor package static func install() { ClaudeBackend.askHook = ClaudeBackend.quoted(HostService.executable()) + " hook pretool" }
}
