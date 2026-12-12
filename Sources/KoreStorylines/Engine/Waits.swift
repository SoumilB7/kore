import AppKit

@MainActor
final class Waits {
    private final class Once {
        var done = false
    }

    private struct Waiter {
        let once: Once
        let attempt: () -> Bool
        let deadline: ContinuousClock.Instant
        let expire: () -> Void
    }

    private var waiters: [Waiter] = []
    private var evaluating = false
    private var observer: CFRunLoopObserver?
    private var timer: Timer?
    private(set) var passes = 0
    private(set) var longestGap: Duration = .zero
    private var lastPass: ContinuousClock.Instant?

    func resetGap() {
        longestGap = .zero
        lastPass = ContinuousClock.now
    }

    static let scale: Double = Double(ProcessInfo.processInfo.environment["KORE_STORY_WAIT_SCALE"] ?? "").map { max(1, $0) } ?? 1

    func until<T>(_ label: String, timeout: Duration, _ check: @escaping @MainActor () throws -> T?) async throws -> T {
        if let value = try check() { return value }
        let deadline = ContinuousClock.now + timeout * Self.scale
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            waiters.append(Waiter(
                once: once,
                attempt: {
                    guard !once.done else { return true }
                    do {
                        guard let value = try check() else { return false }
                        guard !once.done else { return true }
                        once.done = true
                        continuation.resume(returning: value)
                    } catch {
                        guard !once.done else { return true }
                        once.done = true
                        continuation.resume(throwing: error)
                    }
                    return true
                },
                deadline: deadline,
                expire: {
                    guard !once.done else { return }
                    once.done = true
                    continuation.resume(throwing: StoryFailure.timedOut(label))
                }))
            start()
        }
    }

    func poke() { evaluate() }

    func polling(_ on: Bool) {
        if on {
            guard timer == nil, observer != nil else { return }
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.evaluate() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    func start() {
        guard observer == nil else { return }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) {
            [weak self] _, _ in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func evaluate() {
        passes += 1
        let pass = ContinuousClock.now
        if let lastPass { longestGap = max(longestGap, pass - lastPass) }
        lastPass = pass
        guard !waiters.isEmpty, !evaluating else { return }
        evaluating = true
        defer { evaluating = false }
        let now = ContinuousClock.now
        for waiter in waiters where !waiter.once.done {
            if !waiter.attempt(), now >= waiter.deadline { waiter.expire() }
        }
        waiters.removeAll { $0.once.done }
    }

    var pending: Int { waiters.filter { !$0.once.done }.count }
}
