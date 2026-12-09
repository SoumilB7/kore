import AppKit

/// Condition waits: each is checked again after every pass of the main run loop (after Core
/// Animation's commit, so a layout's results are in) and every 50 ms, for changes the run loop
/// doesn't see (files on disk, a CLI's process). No step sleeps.
@MainActor
final class Waits {
    /// A wait's continuation resumes once: whichever of its check and its deadline ends it first.
    private final class Once {
        var done = false
    }

    private struct Waiter {
        let once: Once
        /// Checks the condition; true once the wait is over (met or failed).
        let attempt: () -> Bool
        let deadline: ContinuousClock.Instant
        let expire: () -> Void
    }

    private var waiters: [Waiter] = []
    /// A pass is going: a check that turns the run loop or pokes (an event it sends) starts no
    /// pass inside it, which would end a wait the outer pass then ends again.
    private var evaluating = false
    private var observer: CFRunLoopObserver?
    private var timer: Timer?
    /// Main run-loop passes so far; `StoryContext.idle` counts them.
    private(set) var passes = 0
    /// The longest time between two passes since `resetGap`: a step that took long because the
    /// main run loop didn't turn (the process stalled), not because its event was slow.
    private(set) var longestGap: Duration = .zero
    private var lastPass: ContinuousClock.Instant?

    func resetGap() {
        longestGap = .zero
        lastPass = ContinuousClock.now
    }

    /// How much longer every wait may run (`KORE_STORY_WAIT_SCALE`, 1 by default): a gate running
    /// its storylines side by side on a busy Mac gives them more time. A wait ends at its event
    /// either way; only one that fails takes longer to say so.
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
                        // The check may have turned the run loop, and the deadline ended it meanwhile.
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

    /// Something changed that a wait might be watching (an event arrived).
    func poke() { evaluate() }

    /// The 50 ms poll off (an energy reading: twenty wakeups a second that are the harness's,
    /// not Kore's) or back on. Waits still run after every run-loop pass and every event.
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
        // Resuming can add waiters (a step's next wait); check the ones that were here and
        // haven't ended since the pass began.
        for waiter in waiters where !waiter.once.done {
            if !waiter.attempt(), now >= waiter.deadline { waiter.expire() }
        }
        waiters.removeAll { $0.once.done }
    }

    /// Waits not ended yet.
    var pending: Int { waiters.filter { !$0.once.done }.count }
}
