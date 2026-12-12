import Foundation

package enum TailnetChooser {
    package enum Installed: Equatable, Sendable {
        case missing(LocalAPIEndpoint.Missing)
        case state(BackendState)
    }

    package enum Choice: Equatable, Sendable {
        case installed
        case sidecar
        case beside
        case stopped
        case signedOut

        package var startsSidecar: Bool { self == .sidecar || self == .beside }
    }

    package static func choose(_ installed: Installed) -> Choice {
        switch installed {
        case .missing(.notRunning): .stopped
        case .missing: .sidecar
        case .state(let state):
            switch state {
            case .running, .starting, .unknown: .installed
            case .needsMachineAuth: .signedOut
            case .stopped: .stopped
            case .needsLogin, .noState, .inUseOtherUser: .signedOut
            }
        }
    }

    package static func chooseBeside(_ installed: Installed) -> Choice {
        switch choose(installed) {
        case .stopped, .signedOut: .beside
        case let other: other
        }
    }

    package static func fallback(_ installed: Installed) -> Choice {
        switch installed {
        case .state(.needsLogin), .state(.noState), .state(.inUseOtherUser): .signedOut
        default: .stopped
        }
    }

    package static func installed(_ api: LocalAPIClient) -> (Installed, (any Tailnet)?) {
        switch api.current {
        case .unavailable(.notRunning): return (.state(.stopped), TailnetLocal(api: api))
        case .unavailable(let why): return (.missing(why), nil)
        default: break
        }
        let local = TailnetLocal(api: api)
        guard let status = try? local.status() else {
            if case .unavailable(let why) = api.current, why != .notRunning { return (.missing(why), nil) }
            return (.state(.stopped), local)
        }
        return (.state(status.backendState), local)
    }

    package static func follow(_ initial: Installed, events: AsyncStream<TailnetEvent>) -> AsyncStream<Choice> {
        AsyncStream { continuation in
            let first = choose(initial)
            continuation.yield(first)
            let task = Task {
                var last = first
                for await event in events {
                    let state: BackendState
                    switch event {
                    case .state(let s): state = s
                    case .status(let status): state = status.backendState
                    case .peer, .error, .loginFinished, .peersChanged: continue
                    }
                    let next = choose(.state(state))
                    if next != last {
                        last = next
                        continuation.yield(next)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
