#if canImport(Darwin)  // Kore's notebooks run on the Mac; kore-host (Linux) has none
import Foundation

/// A kernel with no Python, for tests and storylines: each cell's events come from `script`
/// (matched on the cell's code), else from `fallback`. It counts executions as a kernel does,
/// waits for `reply(input:)` after an `.inputRequest`, stops on interrupt, and can die on cue.
@MainActor
package final class FakeKernel: KernelSession {
    package let id: String
    package let spec: KernelSpecInfo
    package private(set) var state: KernelState = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    package var onStateChange: ((KernelState) -> Void)?
    package let widgets = WidgetStore()

    /// Events by code. `.finished` is added when a script leaves it out.
    package var script: [String: [KernelEvent]]
    /// For code with no script: a cell that prints nothing and returns nothing.
    package var fallback: (String) -> [KernelEvent]
    /// Time between events; 0 sends them at once (tests on a virtual clock use 0).
    package var pace: Duration
    package var variableRows: [KernelVariable] = []
    /// `csv(of:)` answers, by variable name.
    package var frames: [String: String] = [:]
    package private(set) var executionCount = 0
    /// Every code run, in order.
    package private(set) var executed: [String] = []
    package private(set) var inputsReceived: [String] = []

    private var running: (continuation: AsyncStream<KernelEvent>.Continuation, task: Task<Void, Never>)?
    private var inputWaiter: CheckedContinuation<String?, Never>?

    package init(spec: KernelSpecInfo = KernelSpecInfo(name: "python3", displayName: "Python 3 (ipykernel)", language: "python", interpreter: "python"),
                 script: [String: [KernelEvent]] = [:], pace: Duration = .zero,
                 fallback: @escaping (String) -> [KernelEvent] = { _ in [] }) {
        id = UUID().uuidString.lowercased()
        self.spec = spec
        self.script = script
        self.pace = pace
        self.fallback = fallback
    }

    package func execute(_ code: String) -> AsyncStream<KernelEvent> {
        let (stream, continuation) = AsyncStream<KernelEvent>.makeStream()
        guard state.isLive else {
            continuation.yield(.finished(.aborted, executionCount: nil))
            continuation.finish()
            return stream
        }
        executed.append(code)
        executionCount += 1
        let count = executionCount
        var events = script[code] ?? fallback(code)
        if !events.contains(where: { if case .finished = $0 { true } else { false } }) { events.append(.finished(.ok, executionCount: count)) }
        state = .busy
        let task = Task { [weak self] in
            continuation.yield(.started(executionCount: count))
            for event in events {
                guard let self, !Task.isCancelled else { break }
                if self.pace > .zero { try? await Task.sleep(for: self.pace) }
                if Task.isCancelled { break }
                switch event {
                case .inputRequest:
                    continuation.yield(event)
                    let answer = await withCheckedContinuation { self.inputWaiter = $0 }
                    guard let answer else { break }
                    self.inputsReceived.append(answer)
                case .finished(let status, _):
                    continuation.yield(.finished(status, executionCount: count))
                default:
                    continuation.yield(event)
                }
            }
            guard let self, !Task.isCancelled else { return }
            continuation.finish()
            self.running = nil
            if self.state == .busy { self.state = .idle }
        }
        running = (continuation, task)
        return stream
    }

    package func reply(input: String) {
        inputWaiter?.resume(returning: input)
        inputWaiter = nil
    }

    /// The running cell ends with KeyboardInterrupt, as ipykernel's does.
    package func interrupt() async throws {
        guard let running else { return }
        running.task.cancel()
        inputWaiter?.resume(returning: nil); inputWaiter = nil
        running.continuation.yield(.output(.error(name: "KeyboardInterrupt", value: "", traceback: ["\u{1B}[31mKeyboardInterrupt\u{1B}[39m: "])))
        running.continuation.yield(.finished(.error, executionCount: executionCount))
        running.continuation.finish()
        self.running = nil
        state = .idle
    }

    package func restart() async throws {
        end(.aborted)
        widgets.removeAll()
        state = .restarting
        executionCount = 0
        state = .idle
    }

    package func variables() async throws -> [KernelVariable] { variableRows }

    package func csv(of name: String) async throws -> String {
        guard let csv = frames[name] else { throw NotebookEngineError("\(name) isn't a table.") }
        return csv
    }

    package func shutdown() async {
        end(.aborted)
        state = .dead(nil)
    }

    /// The process dies (out of memory, a segfault): the running cell ends with ✗.
    package func die(_ reason: String = "The kernel died, so its variables are gone.") {
        end(.error)
        state = .dead(reason)
    }

    private func end(_ status: ExecutionStatus) {
        guard let running else { return }
        running.task.cancel()
        inputWaiter?.resume(returning: nil); inputWaiter = nil
        running.continuation.yield(.finished(status, executionCount: nil))
        running.continuation.finish()
        self.running = nil
    }
}

/// An engine that hands out fake kernels: the notebook tab's storylines and tests.
@MainActor
package final class FakeNotebookEngine: NotebookEngine {
    package var specs: [KernelSpecInfo]
    package var available: JupyterAvailability
    /// Called for each kernel it makes, to script it.
    package var prepare: (FakeKernel) -> Void
    /// Seconds a kernel takes to start (the picker's "Starting python3…").
    package var startDelay: Duration
    package private(set) var open: [FakeKernel] = []
    /// What `install()` does: nil succeeds (and makes Jupyter ready), a reason fails with it.
    package var installFailure: String?
    package var others: [KernelSpecInfo] = []
    package private(set) var paths: [String: URL] = [:]
    /// nil: Kore's own server; else the existing server this fake stands for.
    package var server: URL?
    /// Existing servers `connect` reaches, by address as typed; with the token each wants ("" for none).
    package var servers: [String: (token: String, engine: FakeNotebookEngine)] = [:]
    package private(set) var known: [URL] = []
    /// Kernels `close` shut down (it never shuts down one it joined).
    package private(set) var shutDown: [String] = []
    private var joined: Set<ObjectIdentifier> = []

    package init(specs: [KernelSpecInfo] = [KernelSpecInfo(name: "python3", displayName: "Python 3 (ipykernel)", language: "python", interpreter: "python")],
                 available: JupyterAvailability = .ready(python: "python3", jupyterServer: "2.17.0", ipykernel: "7.1.0"),
                 startDelay: Duration = .zero, prepare: @escaping (FakeKernel) -> Void = { _ in }) {
        self.specs = specs
        self.available = available
        self.startDelay = startDelay
        self.prepare = prepare
    }

    package func availability() async -> JupyterAvailability { available }
    package func kernelSpecs() async throws -> [KernelSpecInfo] { specs }

    package func runningKernels() async throws -> [RunningKernelInfo] {
        open.map { RunningKernelInfo(id: $0.id, specName: $0.spec.name, notebookPath: paths[$0.id]?.path, state: $0.state, lastActivity: nil) }
    }

    package func open(notebook path: URL, spec: String) async throws -> any KernelSession {
        guard case .ready = available else { throw NotebookEngineError("Jupyter isn't installed.") }
        guard let s = (specs + others).first(where: { $0.name == spec }) else { throw NotebookEngineError("No kernel named \(spec).") }
        if startDelay > .zero { try await Task.sleep(for: startDelay) }
        let kernel = FakeKernel(spec: s)
        prepare(kernel)
        open.append(kernel)
        paths[kernel.id] = path
        return kernel
    }

    /// Joins a fake kernel this engine already runs.
    package func open(notebook path: URL, running kernelID: String) async throws -> any KernelSession {
        guard let kernel = open.first(where: { $0.id == kernelID }) else { throw NotebookEngineError("That kernel isn't running anymore.") }
        joined.insert(ObjectIdentifier(kernel))
        return kernel
    }

    package func connect(server address: String, token: String?, remember: Bool) async throws -> any NotebookEngine {
        guard let s = servers[address] else { throw NotebookEngineError("Kore can't reach \(address).") }
        guard (token ?? "") == s.token else { throw NotebookEngineError("The Jupyter server refused the token.") }
        s.engine.servers = servers
        if let url = s.engine.server, !known.contains(url) { known.insert(url, at: 0) }
        s.engine.known = known
        return s.engine
    }

    package func knownServers() -> [URL] { known }
    package func forget(server: URL) { known.removeAll { $0 == server } }

    package func install() async throws {
        if let installFailure { throw NotebookEngineError(installFailure) }
        available = .ready(python: "python3", jupyterServer: "2.17.0", ipykernel: "7.1.0")
    }

    package func otherKernels(near folder: URL?, trusted: Bool) async -> [KernelSpecInfo] {
        askedTrusted.append(trusted)
        return others
    }
    /// What each "Select another kernel…" said of the folder's trust (storylines).
    package private(set) var askedTrusted: [Bool] = []

    package func close(_ session: any KernelSession) async {
        if joined.remove(ObjectIdentifier(session)) != nil { return }
        await session.shutdown()
        shutDown.append(session.id)
        open.removeAll { $0 === session }
        paths[session.id] = nil
    }
}
#endif
