import AppKit
import KoreCore

@MainActor
package enum UILog {
    package static func event(_ name: String, _ fields: KeyValuePairs<String, String?> = [:]) {
        event(.info, name, fields)
    }

    package static func event(_ level: KoreLog.Level, _ name: String, _ fields: KeyValuePairs<String, String?> = [:]) {
        lastEvent = name
        tap?(name, fields.reduce(into: [:]) { out, field in if let value = field.value { out[field.key] = value } })
        log.write(level, name, fields)
    }

    package static var tap: (@MainActor (_ name: String, _ fields: [String: String]) -> Void)?

    private(set) static var lastEvent: String?

    private static let log = KoreLog.named("ui")
    private static var started = false

    static let debugEvents: Set<String> = ["window-key", "window-unkey", "app-active", "app-inactive"]
    static let throttledEvents: Set<String> = ["window-occlusion", "screens-changed"]

    private static func note(_ name: String, _ fields: KeyValuePairs<String, String?> = [:]) {
        if throttledEvents.contains(name) {
            lastEvent = name
            log.throttled(name, fields)
        } else {
            event(debugEvents.contains(name) ? .debug : .info, name, fields)
        }
    }

    static func start() {
        guard !started, log.enabled else { return }
        started = true
        event("launch", ["version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String])
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { UILog.event("quit") }
            KoreLog.syncAll()
        }
        let app: [(Notification.Name, String)] = [
            (NSApplication.didBecomeActiveNotification, "app-active"),
            (NSApplication.didResignActiveNotification, "app-inactive"),
            (NSApplication.didChangeScreenParametersNotification, "screens-changed"),
        ]
        for (name, event) in app {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { UILog.note(event) }
            }
        }
        let windows: [(Notification.Name, String)] = [
            (NSWindow.didBecomeKeyNotification, "window-key"),
            (NSWindow.didResignKeyNotification, "window-unkey"),
            (NSWindow.didMiniaturizeNotification, "window-minimised"),
            (NSWindow.didDeminiaturizeNotification, "window-restored"),
            (NSWindow.didEnterFullScreenNotification, "window-fullscreen"),
            (NSWindow.didExitFullScreenNotification, "window-windowed"),
            (NSWindow.didEndLiveResizeNotification, "window-resized"),
            (NSWindow.didChangeOcclusionStateNotification, "window-occlusion"),
        ]
        for (name, event) in windows {
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                nonisolated(unsafe) let object = note.object
                MainActor.assumeIsolated {
                    guard let window = object as? NSWindow, window.isVisible || event == "window-minimised" else { return }
                    var visible: String?
                    if event == "window-occlusion" { visible = window.occlusionState.contains(.visible) ? "yes" : "no" }
                    var size: String?
                    if event == "window-resized" { size = "\(Int(window.frame.width))x\(Int(window.frame.height))" }
                    UILog.note(event, ["folder": window.title.isEmpty ? nil : window.title, "visible": visible, "size": size])
                }
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for (name, event) in [(NSWorkspace.willSleepNotification, "mac-sleep"), (NSWorkspace.didWakeNotification, "mac-wake")] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { UILog.event(event) }
            }
        }
        watchStalls()
        watchMemory()
    }

    nonisolated private static let peakStep: UInt64 = 200 << 20
    nonisolated(unsafe) private static var memoryTimer: DispatchSourceTimer?

    private static func watchMemory() {
        let peaks = MemoryPeaks(logged: footprint()?.peak ?? 0)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "kore.memory-peaks", qos: .utility))
        timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(10))
        timer.setEventHandler(handler: { @Sendable in
            guard let fields = peaks.rose() else { return }
            Task { @MainActor in memoryPeak(fields) }
        })
        timer.resume()
        memoryTimer = timer
    }

    private final class MemoryPeaks: @unchecked Sendable {
        private var logged: UInt64
        init(logged: UInt64) { self.logged = logged }

        func rose() -> [String: String]? {
            guard let (now, peak) = UILog.footprint(), peak >= logged + UILog.peakStep else { return nil }
            logged = peak
            let parts = MemoryMap.parts()
            return [
                "mb": String(peak >> 20), "now": String(now >> 20), "layers": String(parts.layers >> 20),
                "images": String(parts.images >> 20), "heap": String(parts.heap >> 20),
            ]
        }
    }

    private static func memoryPeak(_ fields: [String: String]) {
        UILog.event("mem-peak", [
            "mb": fields["mb"], "now": fields["now"], "layers": fields["layers"], "images": fields["images"], "heap": fields["heap"],
        ])
    }

    nonisolated private static func footprint() -> (now: UInt64, peak: UInt64)? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (info.phys_footprint, UInt64(info.ledger_phys_footprint_peak))
    }

    private static let stallAfter: Double = 0.25

    private static func watchStalls() {
        let stacks = StallStacks.shared
        stacks.start()
        NotificationCenter.default.addObserver(forName: NSApplication.willBecomeActiveNotification, object: nil, queue: .main) { _ in
            stacks.quicken(for: 3)
        }
        var began = 0.0, last = 0.0, worst = 0.0
        let steps: CFRunLoopActivity = [.afterWaiting, .beforeTimers, .beforeSources, .beforeWaiting]
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, steps.rawValue, true, CFIndex.max) { _, activity in
            let now = CACurrentMediaTime()
            if activity == .beforeWaiting { stacks.idle() } else { stacks.step(now) }
            if activity == .afterWaiting {
                (began, last, worst) = (now, now, 0)
                return
            }
            guard last > 0 else { return }
            worst = max(worst, now - last)
            last = now
            guard activity == .beforeWaiting else { return }
            last = 0
            guard worst > stallAfter else { return }
            let (ms, busy) = (Int(worst * 1000), Int((now - began) * 1000))
            MainActor.assumeIsolated {
                let shown = NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) }
                log.write(.warn, "stall", [
                    "ms": String(ms), "busy": String(busy), "tab": Workspace.frontTab, "last_event": lastEvent, "active": NSApp.isActive ? "yes" : "no",
                    "shown": shown ? "yes" : "no",
                ])
                if let frames = stacks.take() {
                    log.write(.warn, "stall-stack", [
                        "frames": frames.prefix(10).joined(separator: " < "), "frames2": frames.dropFirst(10).prefix(10).joined(separator: " < "),
                        "frames3": frames.dropFirst(20).joined(separator: " < "),
                    ])
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
}
