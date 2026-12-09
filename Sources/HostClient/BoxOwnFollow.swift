import Foundation
import LinkProtocol
import Observation

@MainActor @Observable
package final class BoxOwnFollow {
    package static let shared = BoxOwnFollow()

    package private(set) var lines: [String: String] = [:]

    @ObservationIgnored private var following: [String: Follow] = [:]
    @ObservationIgnored package var schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void = { seconds, work in
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { work() }
        }
        return { task.cancel() }
    }

    private struct Follow {
        var name: String
        var open: @MainActor (URL) -> Void
        var opened = false
        var cancel: () -> Void = {}
    }

    nonisolated package static let wait: TimeInterval = 600
    nonisolated package static let shownFor: TimeInterval = 5

    package init() {}

    package func follow(_ key: String, name: String, own: NetNodeWire.Own?, open: @escaping @MainActor (URL) -> Void) {
        following[key]?.cancel()
        var follow = Follow(name: name, open: open)
        follow.cancel = schedule(Self.wait) { [weak self] in self?.end(key) }
        following[key] = follow
        heard([key], own: own)
    }

    package func heard(_ keys: [String], own: NetNodeWire.Own?) {
        guard let key = keys.first(where: { following[$0] != nil }), var follow = following[key], let own else { return }
        if own.signedIn {
            follow.cancel()
            follow.cancel = schedule(Self.shownFor) { [weak self] in self?.end(key) }
            following[key] = follow
            lines[key] = "Ready · " + own.line
            return
        }
        if let page = own.page, let url = URL(string: page), !follow.opened {
            follow.opened = true
            following[key] = follow
            follow.open(url)
        }
        lines[key] = follow.opened ? "Kore's tailnet on \(follow.name) · finish signing in, it's open in your browser" : "Kore's tailnet on \(follow.name)…"
    }

    package func line(_ key: String) -> String? { lines[key] }

    private func end(_ key: String) {
        following.removeValue(forKey: key)?.cancel()
        lines[key] = nil
    }
}
