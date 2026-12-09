#if canImport(Darwin)
import Foundation

package struct KernelSpecInfo: Identifiable, Hashable, Sendable {
    package let name: String
    package let displayName: String
    package let language: String
    package var interpreter: String?
    package var id: String { name }

    package init(name: String, displayName: String, language: String, interpreter: String? = nil) {
        self.name = name
        self.displayName = displayName
        self.language = language
        self.interpreter = interpreter
    }
}

package struct RunningKernelInfo: Identifiable, Hashable, Sendable {
    package let id: String
    package let specName: String
    package let notebookPath: String?
    package let state: KernelState
    package let lastActivity: Date?
}

package enum KernelState: Hashable, Sendable {
    case starting
    case idle
    case busy
    case restarting
    case disconnected(String?)
    case dead(String?)

    package var isLive: Bool { self == .idle || self == .busy }
}

package enum KernelEvent: Hashable, Sendable {
    case started(executionCount: Int?)
    case output(NotebookOutput)
    case updateDisplay(id: String, MimeBundle, metadata: [String: NotebookJSON])
    case clearOutput(wait: Bool)
    case inputRequest(prompt: String, password: Bool)
    case finished(ExecutionStatus, executionCount: Int?)
}

package enum ExecutionStatus: String, Hashable, Sendable {
    case ok, error
    case aborted
}

package struct KernelVariable: Identifiable, Hashable, Sendable {
    package let name: String
    package let type: String
    package let size: String?
    package let value: String
    package let isDataFrame: Bool
    package var id: String { name }

    package init(name: String, type: String, size: String?, value: String, isDataFrame: Bool = false) {
        self.name = name
        self.type = type
        self.size = size
        self.value = value
        self.isDataFrame = isDataFrame
    }
}

@MainActor
package protocol KernelSession: AnyObject {
    var id: String { get }
    var spec: KernelSpecInfo { get }
    var state: KernelState { get }
    var onStateChange: ((KernelState) -> Void)? { get set }
    var widgets: WidgetStore { get }

    func execute(_ code: String) -> AsyncStream<KernelEvent>
    func reply(input: String)
    func interrupt() async throws
    func restart() async throws
    func variables() async throws -> [KernelVariable]
    func csv(of name: String) async throws -> String
    func shutdown() async
}

package enum JupyterAvailability: Hashable, Sendable {
    case ready(python: String, jupyterServer: String, ipykernel: String)
    case missing(python: String, pythonVersion: String, installCommand: String)
    case noPython
}

@MainActor
package protocol NotebookEngine: AnyObject {
    var server: URL? { get }
    func availability() async -> JupyterAvailability
    func kernelSpecs() async throws -> [KernelSpecInfo]
    func runningKernels() async throws -> [RunningKernelInfo]
    func open(notebook path: URL, spec: String) async throws -> any KernelSession
    func open(notebook path: URL, running kernelID: String) async throws -> any KernelSession
    func close(_ session: any KernelSession) async
    func install() async throws
    // An untrusted folder's own or parent venvs must never be run to probe them; only the home's.
    func otherKernels(near folder: URL?, trusted: Bool) async -> [KernelSpecInfo]

    func connect(server address: String, token: String?, remember: Bool) async throws -> any NotebookEngine
    func knownServers() -> [URL]
    func forget(server: URL)
}

extension NotebookEngine {
    package func warning(connecting address: String) async -> String? { await JupyterAddress.plainWarning(address) }
}

struct NotebookEngineError: Error, Hashable, Sendable, CustomStringConvertible {
    package let description: String
    package init(_ description: String) { self.description = description }
}
#endif
