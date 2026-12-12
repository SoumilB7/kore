import Foundation

package struct ModelListThrottle {
    package var interval: TimeInterval = 600
    private var last: [String: Date] = [:]
    private var reading: Set<String> = []

    package init(interval: TimeInterval = 600) { self.interval = interval }

    package mutating func turnEnded(_ cli: String, at now: Date) -> Bool {
        guard !reading.contains(cli) else { return false }
        if let last = last[cli], now.timeIntervalSince(last) < interval { return false }
        reading.insert(cli)
        last[cli] = now
        return true
    }

    package mutating func listed(_ cli: String, at now: Date) {
        reading.remove(cli)
        last[cli] = now
    }

    package mutating func failed(_ cli: String) {
        reading.remove(cli)
        last[cli] = nil
    }
}

@MainActor
package protocol ModelListHolder: AnyObject {
    var modelCLI: String { get }
    func listModels(_ models: [ModelOption])
}

@MainActor
package final class ModelCatalog {
    package static let shared = ModelCatalog()

    package var throttle = ModelListThrottle()
    package var now: () -> Date = Date.init
    package private(set) var lists: [String: [ModelOption]] = [:]
    private var chats: [WeakHolder] = []

    private struct WeakHolder { weak var chat: (any ModelListHolder)? }

    package func reset() {
        throttle = ModelListThrottle()
        now = Date.init
        lists = [:]
        chats = []
    }

    package func started(_ chat: any ModelListHolder, cli: String, models: [ModelOption]) {
        chats.removeAll { $0.chat == nil || $0.chat === chat }
        chats.append(WeakHolder(chat: chat))
        throttle.listed(cli, at: now())
        publish(cli, models, except: chat)
    }

    package func turnEnded(_ chat: any ModelListHolder, cli: String, read: @escaping () async -> [ModelOption]?) {
        guard throttle.turnEnded(cli, at: now()) else { return }
        Task { @MainActor in
            guard let models = await read(), !models.isEmpty else { return self.throttle.failed(cli) }
            self.throttle.listed(cli, at: self.now())
            self.publish(cli, models, except: nil)
        }
    }

    private func publish(_ cli: String, _ models: [ModelOption], except: (any ModelListHolder)?) {
        guard !models.isEmpty, lists[cli] != models else { return }
        lists[cli] = models
        chats.removeAll { $0.chat == nil }
        for case let chat? in chats.map(\.chat) where chat !== except && chat.modelCLI == cli {
            chat.listModels(models)
        }
    }

    package nonisolated static func merged(_ fresh: [ModelOption], into old: [ModelOption], current: String?) -> [ModelOption] {
        guard !fresh.isEmpty else { return old }
        guard let current, !fresh.contains(where: { $0.id == current }), let kept = old.first(where: { $0.id == current }) else { return fresh }
        return fresh + [kept]
    }
}
