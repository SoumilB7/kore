#if canImport(Darwin)  // Kore's notebooks run on the Mac; kore-host (Linux) has none
import Foundation

// The notebook engine's interface: what the notebook tab (z-docs/design/notebook.html) builds on.
// Jupyter is the engine: `JupyterEngine` runs one `jupyter server` for the app while a notebook is
// open and talks to its kernels over REST and the kernel WebSocket (protocol 5.3). Tests and
// storylines use `FakeNotebookEngine` / `FakeKernel`, which need no Python.
//
//   engine (one per app)  ──open(path, spec)──▶  KernelSession (one per open notebook)
//   NotebookRunner (one per notebook tab): the document, its cells' run states, the queue,
//   outputs applied as Jupyter's front ends apply them, and save.

/// A kernel Jupyter can start (`jupyter kernelspec list`).
package struct KernelSpecInfo: Identifiable, Hashable, Sendable {
    /// The spec's name (`python3`, `sglang-mlx`): what a session starts.
    package let name: String
    package let displayName: String
    package let language: String
    /// The interpreter it runs (`argv[0]`), for the picker's second line; nil when unknown.
    package var interpreter: String?
    package var id: String { name }

    package init(name: String, displayName: String, language: String, interpreter: String? = nil) {
        self.name = name
        self.displayName = displayName
        self.language = language
        self.interpreter = interpreter
    }
}

/// A kernel already running on Kore's Jupyter server (the picker's "Running" rows).
package struct RunningKernelInfo: Identifiable, Hashable, Sendable {
    package let id: String
    package let specName: String
    /// The notebook it serves, when a session names one.
    package let notebookPath: String?
    package let state: KernelState
    package let lastActivity: Date?
}

/// The picker's dot: hollow idle, filled busy, red disconnected/dead.
package enum KernelState: Hashable, Sendable {
    case starting
    case idle
    case busy
    case restarting
    /// The socket dropped (the server went away); Restart starts a new kernel.
    case disconnected(String?)
    /// The kernel process died ("The kernel died, so its variables are gone.").
    case dead(String?)

    package var isLive: Bool { self == .idle || self == .busy }
}

/// What one execution sends, in order: `started`, any outputs, `finished`.
package enum KernelEvent: Hashable, Sendable {
    /// The kernel took the cell (`execute_input`), with the count it gives it.
    case started(executionCount: Int?)
    case output(NotebookOutput)
    /// `update_display_data`: replace every output shown under this display id (tqdm, handles).
    case updateDisplay(id: String, MimeBundle, metadata: [String: NotebookJSON])
    /// `clear_output`: with `wait`, clear only when the next output arrives (no flicker).
    case clearOutput(wait: Bool)
    /// `input()` or `getpass()` is waiting: answer with `KernelSession.reply(input:)`.
    case inputRequest(prompt: String, password: Bool)
    /// The cell is done (`execute_reply`, and the kernel idle again).
    case finished(ExecutionStatus, executionCount: Int?)
}

package enum ExecutionStatus: String, Hashable, Sendable {
    case ok, error
    /// Not run: an earlier cell failed or the kernel was interrupted, restarted or died.
    case aborted
}

/// A row of the Variables pane: name, type, size, value (one line).
package struct KernelVariable: Identifiable, Hashable, Sendable {
    package let name: String
    package let type: String
    /// Shape or length (`(52, 1)`, `13`); nil when it has none.
    package let size: String?
    package let value: String
    /// A pandas DataFrame: "Open in the grid" can show it.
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

/// One running kernel for one open notebook.
@MainActor
package protocol KernelSession: AnyObject {
    var id: String { get }
    var spec: KernelSpecInfo { get }
    var state: KernelState { get }
    /// Called on the main actor whenever `state` changes.
    var onStateChange: ((KernelState) -> Void)? { get set }
    /// ipywidgets models this kernel opened (tqdm.auto's bar).
    var widgets: WidgetStore { get }

    /// Runs code; the stream ends after `.finished` (or when the kernel dies or restarts).
    func execute(_ code: String) -> AsyncStream<KernelEvent>
    /// The answer to the pending `.inputRequest`.
    func reply(input: String)
    func interrupt() async throws
    /// A fresh kernel process; variables are gone. The session (and its id) stays.
    func restart() async throws
    /// The Variables pane's rows, read from the kernel (Python kernels; others answer []).
    func variables() async throws -> [KernelVariable]
    /// A DataFrame (or anything with `to_csv`) as CSV text, read silently (no count, no output),
    /// at most 10,000 rows: "Open in the grid" in the Variables pane.
    func csv(of name: String) async throws -> String
    /// Ends the kernel. The session can't be used after.
    func shutdown() async
}

/// Whether Jupyter can run here, for the picker and the "Install Jupyter" card.
package enum JupyterAvailability: Hashable, Sendable {
    case ready(python: String, jupyterServer: String, ipykernel: String)
    /// Python is there without Jupyter: the card offers `installCommand` (run only after Install).
    case missing(python: String, pythonVersion: String, installCommand: String)
    /// No Python 3 on the login shell's PATH.
    case noPython
}

/// Kore's notebook engine: one per app (`JupyterEngine.shared`), lazily started; or an existing
/// Jupyter server the owner runs (`connect(server:token:remember:)` → `RemoteJupyterEngine`).
@MainActor
package protocol NotebookEngine: AnyObject {
    /// Where this engine's kernels run: nil for Kore's own server, else the server's address
    /// (no token), for the picker's label.
    var server: URL? { get }
    /// Checks the login shell's Python for jupyter_server and ipykernel (~0.1 s). Starts nothing.
    func availability() async -> JupyterAvailability
    /// Jupyter's kernel specs. Reads them without starting the server when none runs.
    func kernelSpecs() async throws -> [KernelSpecInfo]
    /// Kernels running on Kore's server ([] when it isn't running).
    func runningKernels() async throws -> [RunningKernelInfo]
    /// A kernel for the notebook at `path`, starting the server first if needed. Returns once the
    /// kernel answers (state idle); throws with a one-line reason.
    func open(notebook path: URL, spec: String) async throws -> any KernelSession
    /// Joins a kernel already running on this engine's server (the picker's "Running" rows).
    /// Closing it only disconnects: Kore didn't start it, so it keeps running.
    func open(notebook path: URL, running kernelID: String) async throws -> any KernelSession
    /// The notebook's tab closed: a kernel Kore started shuts down (one it joined keeps running),
    /// and Kore's own server stops after the grace period when it was the last. A server Kore
    /// didn't start is never shut down.
    func close(_ session: any KernelSession) async
    /// Runs `.missing`'s install command (after the owner pressed Install on Kore's card). Throws
    /// a one-line reason; `availability()` reads `.ready` after it succeeds.
    func install() async throws
    /// "Select another kernel…": Python environments near the notebook (its folder's .venv/venv,
    /// ~/.venvs/*, conda envs) that have ipykernel, each startable with `open(notebook:spec:)`.
    /// Not `trusted` (`FolderTrust`): the folder's own and its parents' aren't run to find out,
    /// only the home's (~/.venvs, conda).
    func otherKernels(near folder: URL?, trusted: Bool) async -> [KernelSpecInfo]

    /// "Select another kernel… → Existing Jupyter server": an engine on the server at `address`
    /// (`http://host:8888`, or the whole `…/lab?token=…` link Jupyter prints). `token` nil or
    /// empty: the link's token, else the one Kore has for that server, else none. Checks the
    /// server answers and takes the token; throws a one-line reason. The token stays in memory;
    /// `remember` also keeps it in a 0600 file in Kore's Application Support (never the Keychain),
    /// so `knownServers()` offers it after a relaunch. The same server gives the same engine.
    func connect(server address: String, token: String?, remember: Bool) async throws -> any NotebookEngine
    /// Servers to offer again: connected this launch, then remembered ones. Addresses only.
    func knownServers() -> [URL]
    /// Drops a server from `knownServers()` and the token Kore kept for it.
    func forget(server: URL)
}

extension NotebookEngine {
    /// Before `connect(server:)`: the one plain line to show when `address` is plain http to a
    /// host that isn't this Mac or on the tailnet (the token and the code would cross the network
    /// unencrypted); nil when there's nothing to say.
    package func warning(connecting address: String) async -> String? { await JupyterAddress.plainWarning(address) }
}

/// An engine failure, said in one line for the notice bar.
package struct NotebookEngineError: Error, Hashable, Sendable, CustomStringConvertible {
    package let description: String
    package init(_ description: String) { self.description = description }
}
#endif
