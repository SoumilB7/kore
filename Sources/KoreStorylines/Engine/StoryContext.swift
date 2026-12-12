import AgentTools
import AppKit
import KoreUI
import src

@MainActor
package struct AppProbe {
    let folder: URL?

    package var workspace: Workspace? {
        guard let folder else { return nil }
        let path = folder.resolvingSymlinksInPath().path
        let matching = Workspace.all.allObjects.filter { $0.folder.resolvingSymlinksInPath().path == path }
        return matching.first { $0.window?.isVisible == true } ?? matching.first
    }

    package var tab: ChatTab? { workspace?.activeTab }
    package var chat: Chat? { tab?.chat }
}

package struct RunFlags: Sendable {
    var realInput = false
    package var drop = false
    var realInputDry = false
    var realKeys = false
    package var size: CGSize?
    package var replays: [String: (folder: URL, session: String)] = [:]
    package var cli: CLIModes.Mode = .scripted
    package var record = false
    var fakeCLI: URL?
    package var cassettes: URL?
}

@MainActor
package final class StoryContext {
    package let name: String
    package let flags: RunFlags
    package var variant: Variant?
    package let folder: URL
    package let outputs: URL
    package var timeout: Duration = .seconds(5)
    var windowSize = CGSize(width: 1000, height: 760)

    package var app: AppProbe { AppProbe(folder: folder) }
    package var window: NSWindow? { app.workspace?.window }

    package func stash<T: AnyObject>(_ type: T.Type, make: () -> T) -> T {
        if let held = stashed[ObjectIdentifier(type)] as? T { return held }
        let made = make()
        stashed[ObjectIdentifier(type)] = made
        return made
    }

    private var stashed: [ObjectIdentifier: AnyObject] = [:]

    func atFinish(_ back: @escaping @MainActor () -> Void) {
        stash(FinishActions.self) { FinishActions() }.actions.append(back)
    }

    private final class FinishActions: StoryFinishing {
        var actions: [@MainActor () -> Void] = []
        func finish() { for action in actions.reversed() { action() } }
    }

    func finish() {
        for object in stashed.values { (object as? StoryFinishing)?.finish() }
        stashed = [:]
    }
    private let waits: Waits
    private let started = ContinuousClock.now

    package private(set) var events: [(at: Duration, chat: UUID, event: ChatEvent)] = []
    private var lastEventPass = 0

    func record(_ chat: Chat, _ event: ChatEvent) {
        events.append((ContinuousClock.now - started, chat.id, event))
        lastEventPass = waits.passes
        waits.poke()
    }

    var eventLog: String {
        events.map { e in
            var text = String(describing: e.event)
            if text.count > 400 { text = String(text.prefix(400)) + "…" }
            let ms = Double(e.at.components.seconds) * 1000 + Double(e.at.components.attoseconds) / 1e15
            return String(format: "+%.0fms %@ %@", ms, ShortID.of(e.chat), text.replacingOccurrences(of: "\n", with: "⏎"))
        }.joined(separator: "\n")
    }

    init(name: String, flags: RunFlags, folder: URL, outputs: URL, waits: Waits) {
        self.name = name
        self.flags = flags
        self.folder = folder
        self.outputs = outputs
        self.waits = waits
    }

    package func wait<T>(_ label: String, timeout: Duration? = nil, _ check: @escaping @MainActor () throws -> T?) async throws -> T {
        try await waits.until(label, timeout: timeout ?? self.timeout, check)
    }

    package func until(_ label: String, timeout: Duration? = nil, _ condition: @escaping @MainActor () throws -> Bool) async throws {
        _ = try await wait(label, timeout: timeout) { try condition() ? true : nil }
    }

    var runLoopPasses: Int { waits.passes }

    package func polling(_ on: Bool) { waits.polling(on) }

    package func idle(timeout: Duration? = nil) async throws {
        try await until("the app to settle", timeout: timeout) { [unowned self] in waits.passes - lastEventPass >= 3 }
    }
}

protocol StoryFinishing: AnyObject {
    @MainActor func finish()
}
