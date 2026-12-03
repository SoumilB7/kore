#if canImport(Darwin)  // Kore's notebooks run on the Mac; kore-host (Linux) has none
import Foundation

/// One kernel on a Jupyter server (Kore's own or one the owner runs), over its channels WebSocket (URLSessionWebSocketTask,
/// JSON frames, protocol 5.3; no ZMQ). One task reads every frame for the socket's life
/// (`receive()` can't be cancelled), and the main actor routes each to the running cell, the
/// kernel's state or its widgets.
@MainActor
package final class JupyterKernel: KernelSession {
    package let id: String
    package let spec: KernelSpecInfo
    package private(set) var state: KernelState = .starting {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    package var onStateChange: ((KernelState) -> Void)?
    package let widgets = WidgetStore()

    private let api: JupyterAPI
    /// Whether Kore started this kernel (its session); a kernel Kore joined is never shut down.
    package let owned: Bool
    /// Whether the server process is still there (Kore's own); a remote server counts as alive.
    private let serverAlive: () -> Bool
    private let session = UUID().uuidString.lowercased()
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    /// The running cell.
    private var current: Execution?
    /// Requests waiting for their reply frame (kernel_info, variables).
    private var waiting: [String: CheckedContinuation<KernelProtocol.Frame?, Never>] = [:]
    private var lastInputRequest: String?

    private struct Execution {
        let id: String
        let continuation: AsyncStream<KernelEvent>.Continuation
        var reply: (ExecutionStatus, Int?)?
        var idle = false
    }

    init(id: String, spec: KernelSpecInfo, api: JupyterAPI, owned: Bool = true, serverAlive: @escaping () -> Bool = { true }) {
        self.id = id
        self.spec = spec
        self.api = api
        self.owned = owned
        self.serverAlive = serverAlive
    }

    // MARK: Connection

    /// Opens the socket and waits until the kernel answers `kernel_info_request` (REST says
    /// "starting" until a client connects, so the reply is the readiness signal).
    func connect(timeout: Double = 60) async throws {
        let socket = api.channels(id, session: session)
        self.socket = socket
        socket.resume()
        reader = Task.detached { [weak self] in
            while true {
                let message: URLSessionWebSocketTask.Message
                do { message = try await socket.receive() } catch {
                    await self?.socketEnded()
                    return
                }
                let data: Data
                switch message {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: continue
                }
                guard let frame = KernelProtocol.Frame(data) else { continue }
                await self?.handle(frame)
            }
        }
        try await waitForKernel(timeout: timeout)
    }

    private func waitForKernel(timeout: Double) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if case .dead = state { throw NotebookEngineError("The kernel died while starting.") }
            if try await request("kernel_info_request", content: [:], wait: 1.5)?.msgType == "kernel_info_reply" {
                state = .idle
                return
            }
        }
        throw NotebookEngineError("The kernel didn't start within \(Int(timeout)) seconds.")
    }

    /// The socket is closed (the tab closed, or Kore is stopping the server).
    func disconnect() {
        reader?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        finishCurrent(.aborted)
        for (_, w) in waiting { w.resume(returning: nil) }
        waiting = [:]
    }

    private func socketEnded() {
        guard socket != nil else { return }
        socket = nil
        finishCurrent(.error)
        for (_, w) in waiting { w.resume(returning: nil) }
        waiting = [:]
        state = serverAlive() ? .disconnected("Kore lost the connection to the kernel.") : .disconnected("Jupyter's server stopped.")
    }

    private func send(_ data: Data) {
        socket?.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }

    /// Sends a request and waits up to `wait` seconds for the frame that answers it.
    private func request(_ type: String, content: [String: NotebookJSON], channel: String = "shell", wait: Double) async throws -> KernelProtocol.Frame? {
        let (id, data) = KernelProtocol.request(type, content: content, channel: channel, session: session)
        return await withCheckedContinuation { c in
            waiting[id] = c
            send(data)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                self?.waiting.removeValue(forKey: id)?.resume(returning: nil)
            }
        }
    }

    // MARK: Frames

    private func handle(_ f: KernelProtocol.Frame) {
        if let parent = f.parentID, f.msgType.hasSuffix("_reply"), let w = waiting.removeValue(forKey: parent) {
            w.resume(returning: f)
            return
        }
        if let change = KernelProtocol.widgetChange(f) {
            KernelProtocol.apply(change, to: widgets)
            return
        }
        if f.channel == "iopub", let s = KernelProtocol.state(f) {
            switch s {
            case .dead: state = .dead("The kernel died, so its variables are gone."); finishCurrent(.error)
            case .restarting: state = .restarting
            case .busy, .idle: if state != .restarting || s == .idle { state = s }
            default: break
            }
        }
        guard var exec = current else { return }
        if f.msgType == "input_request" { lastInputRequest = f.msgID }
        for event in KernelProtocol.events(f, for: exec.id) { exec.continuation.yield(event) }
        if let reply = KernelProtocol.reply(f, for: exec.id) { exec.reply = reply }
        if KernelProtocol.isIdle(f, after: exec.id) { exec.idle = true }
        current = exec
        if let (status, count) = exec.reply, exec.idle {
            exec.continuation.yield(.finished(status, executionCount: count))
            exec.continuation.finish()
            current = nil
        }
    }

    private func finishCurrent(_ status: ExecutionStatus) {
        guard let exec = current else { return }
        exec.continuation.yield(.finished(status, executionCount: nil))
        exec.continuation.finish()
        current = nil
    }

    // MARK: KernelSession

    package func execute(_ code: String) -> AsyncStream<KernelEvent> {
        let (stream, continuation) = AsyncStream<KernelEvent>.makeStream()
        guard socket != nil, state.isLive else {
            continuation.yield(.finished(.aborted, executionCount: nil))
            continuation.finish()
            return stream
        }
        finishCurrent(.aborted)
        let (msgID, data) = KernelProtocol.execute(code, session: session)
        current = Execution(id: msgID, continuation: continuation)
        send(data)
        return stream
    }

    package func reply(input: String) {
        let (_, data) = KernelProtocol.request("input_reply", content: ["value": .string(input)], channel: "stdin",
                                                session: session, parentID: lastInputRequest)
        send(data)
        lastInputRequest = nil
    }

    package func interrupt() async throws { try await api.interrupt(id) }

    package func restart() async throws {
        finishCurrent(.aborted)
        widgets.removeAll()
        state = .restarting
        try await api.restart(id)
        try await waitForKernel(timeout: 60)
    }

    package func variables() async throws -> [KernelVariable] {
        guard isPython, state.isLive else { return [] }
        let frame = await silent(KernelProtocol.variablesSetup, expressions: ["rows": KernelProtocol.variablesExpression], wait: 10)
        return frame.flatMap(KernelProtocol.variables) ?? []
    }

    package func csv(of name: String) async throws -> String {
        guard isPython else { throw NotebookEngineError("Only Python kernels can open a table in the grid.") }
        guard state == .idle else { throw NotebookEngineError("The kernel is busy; try when the cell is done.") }
        guard let frame = await silent(KernelProtocol.csvSetup, expressions: ["csv": KernelProtocol.csvExpression(name)], wait: 30),
              let result = KernelProtocol.expressionString(frame, key: "csv") else {
            throw NotebookEngineError("The kernel didn't answer.")
        }
        return try result.get()
    }

    private var isPython: Bool { spec.language.lowercased() == "python" || spec.language.isEmpty }

    /// A silent execute (no count, no outputs) whose `user_expressions` come back in its reply.
    private func silent(_ code: String, expressions: [String: String], wait: Double) async -> KernelProtocol.Frame? {
        let (msgID, data) = KernelProtocol.execute(code, session: session, silent: true, userExpressions: expressions)
        return await withCheckedContinuation { c in
            waiting[msgID] = c
            send(data)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                self?.waiting.removeValue(forKey: msgID)?.resume(returning: nil)
            }
        }
    }

    /// Ends the kernel when Kore started it; a kernel Kore joined only loses this connection.
    package func shutdown() async {
        disconnect()
        if owned { try? await api.deleteKernel(id) }
        state = owned ? .dead(nil) : .disconnected(nil)
    }
}
#endif
