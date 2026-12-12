import AppKit
import IOKit.ps
import KoreCore
import Observation
import src

@MainActor @Observable
final class StayAwake {
    enum Mode: String, CaseIterable, Identifiable {
        case whileAgentsWork = "agents", always, hour = "1h", fourHours = "4h"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .whileAgentsWork: "While Agents Work"
            case .always: "Always"
            case .hour: "For 1 Hour"
            case .fourHours: "For 4 Hours"
            }
        }

        var length: TimeInterval? {
            switch self {
            case .hour: 3600
            case .fourHours: 4 * 3600
            default: nil
            }
        }
    }

    enum State: Equatable {
        case off
        case holding
        case waiting
        case paused(Int)

        var name: String {
            switch self {
            case .off: "off"
            case .holding: "holding"
            case .waiting: "waiting"
            case .paused: "paused"
            }
        }
    }

    private(set) static var current: StayAwake?

    private(set) var isOn = false
    private(set) var mode = Mode.whileAgentsWork
    private(set) var endsAt: Date?
    private(set) var working = 0
    private(set) var continuesAt: Date?
    private(set) var idleUntil: Date?
    private(set) var phones = 0
    private(set) var battery = PowerState(onBattery: false, percent: nil)

    var grace: TimeInterval = 120
    static let batteryFloor = 20

    @ObservationIgnored let hold: any AwakeHold
    @ObservationIgnored let clock: any AwakeClock
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var held: String?
    @ObservationIgnored private var timer: AwakeTimer?
    @ObservationIgnored private var idleTimer: AwakeTimer?
    @ObservationIgnored private(set) var slept: (from: Date, woke: Date?)?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var power: (any PowerSource)?
    @ObservationIgnored private var tracking = 0

    private static let onKey = "stayAwake.on"
    private static let modeKey = "stayAwake.mode"

    init(hold: any AwakeHold, clock: any AwakeClock = SystemClock(), power: (any PowerSource)? = nil, defaults: UserDefaults? = nil) {
        self.hold = hold
        self.clock = clock
        self.defaults = defaults
        self.power = power
        if let saved = defaults?.string(forKey: Self.modeKey).flatMap(Mode.init(rawValue:)), saved.length == nil { mode = saved }
        isOn = defaults?.bool(forKey: Self.onKey) ?? false
        if let power {
            battery = power.state
            power.watch { [weak self] in
                guard let self, let power = self.power else { return }
                self.battery = power.state
                self.apply()
            }
        }
        apply()
    }

    static func start() {
        guard current == nil else { return }
        let dev = StoryHost.installed || KoreReach.isDevRun(ProcessInfo.processInfo.environment)
        let awake =
            StoryHost.installed
            ? StayAwake(hold: RecordedHold(), defaults: nil)
            : StayAwake(hold: ActivityHold(), power: BatteryWatch(), defaults: dev ? nil : .standard)
        current = awake
        awake.watchSleep()
        awake.track()
    }

    func toggle() {
        if isOn { turnOff() } else { choose(mode) }
    }

    func choose(_ picked: Mode) {
        mode = picked
        isOn = true
        endsAt = picked.length.map { clock.now.addingTimeInterval($0) }
        timer = endsAt.map { end in clock.at(end) { [weak self] in self?.timerEnded() } }
        idleUntil = nil
        save()
        apply()
        logChange("on")
    }

    func turnOff() {
        guard isOn else { return }
        isOn = false
        if mode.length != nil { mode = .whileAgentsWork }
        endsAt = nil
        timer = nil
        idleUntil = nil
        idleTimer = nil
        save()
        apply()
        logChange("off")
        for chat in Self.chats.compactMap(\.chat) { chat.cancelContinue() }
    }

    private func logChange(_ action: String) {
        UILog.event("awake", ["action": action, "mode": mode.rawValue, "state": state.name])
    }

    func othersContinue(besides chat: Chat) -> Bool {
        Self.chats.contains { $0.chat !== chat && $0.chat?.continuesAt != nil }
    }

    private func timerEnded() {
        guard isOn, let end = endsAt, end <= clock.now.addingTimeInterval(1) else { return }
        turnOff()
    }

    private func save() {
        let timed = mode.length != nil
        defaults?.set(isOn && !timed, forKey: Self.onKey)
        defaults?.set(timed ? Mode.whileAgentsWork.rawValue : mode.rawValue, forKey: Self.modeKey)
    }

    func update(working: Int, continuesAt: Date?) {
        let ended = self.working > 0 && working == 0
        self.working = working
        self.continuesAt = continuesAt
        if working > 0 {
            idleUntil = nil
            idleTimer = nil
        } else if ended, isOn, mode == .whileAgentsWork {
            let until = clock.now.addingTimeInterval(grace)
            idleUntil = until
            idleTimer = clock.at(until) { [weak self] in
                guard let self, self.idleUntil == until else { return }
                self.idleUntil = nil
                self.apply()
            }
        }
        apply()
    }

    func phonesConnected(_ count: Int) {
        guard count != phones else { return }
        phones = max(0, count)
        apply()
    }

    var paused: Bool {
        guard battery.onBattery, let percent = battery.percent else { return false }
        return percent < Self.batteryFloor
    }

    var state: State {
        guard isOn else { return .off }
        if paused { return .paused(battery.percent ?? 0) }
        return reason == nil ? .waiting : .holding
    }

    var reason: String? {
        guard isOn, !paused else { return nil }
        switch mode {
        case .always: return "Kore: Stay awake is on"
        case .hour, .fourHours: return "Kore: Stay awake \(mode == .hour ? "for 1 hour" : "for 4 hours")"
        case .whileAgentsWork:
            if working > 0 { return "Kore: \(Self.agents(working)) working" }
            if continuesAt != nil { return "Kore: a chat continues when its limit resets" }
            if idleUntil != nil { return "Kore: agents just finished" }
            if phones > 0 { return "Kore: \(phones == 1 ? "a phone is" : "\(phones) phones are") connected" }
            return nil
        }
    }

    var line: String {
        let now = clock.now
        switch state {
        case .off: return "Stay awake"
        case .paused(let percent): return "Paused · battery \(percent)%"
        case .waiting: return "Awake while agents work"
        case .holding:
            switch mode {
            case .always: return "Awake until turned off"
            case .hour, .fourHours: return "Awake · " + Self.left(until: endsAt ?? now, now: now)
            case .whileAgentsWork:
                if working > 0 { return "Keeping awake · \(Self.agents(working))" }
                if let at = continuesAt { return "Keeping awake · continues \(Self.time(at, now: now))" }
                if idleUntil == nil, phones > 0 { return "Keeping awake · \(phones == 1 ? "phone" : "\(phones) phones") connected" }
                return "Keeping awake · ends in \(Self.minutes(until: idleUntil ?? now, now: now))m"
            }
        }
    }

    var timeLeft: String? {
        guard isOn, let endsAt else { return nil }
        return Self.left(until: endsAt, now: clock.now)
    }

    nonisolated static func agents(_ count: Int) -> String { count == 1 ? "1 agent" : "\(count) agents" }

    nonisolated static func left(until end: Date, now: Date) -> String {
        let minutes = minutes(until: end, now: now)
        guard minutes >= 60 else { return "\(minutes)m left" }
        return minutes % 60 == 0 ? "\(minutes / 60)h left" : "\(minutes / 60)h \(minutes % 60)m left"
    }

    nonisolated static func minutes(until end: Date, now: Date) -> Int {
        max(1, Int((end.timeIntervalSince(now) / 60).rounded(.up)))
    }

    nonisolated static func time(_ date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let clock = date.formatted(.dateTime.hour().minute().locale(locale))
        guard !calendar.isDate(date, inSameDayAs: now) else { return clock }
        return date.formatted(.dateTime.weekday(.abbreviated).locale(locale)) + " " + clock
    }

    private func apply() {
        let want = reason
        if want != held {
            held = want
            hold.hold(want)
            UILog.event("awake-hold", ["reason": holdKind, "state": state.name])
        }
    }

    var holdKind: String {
        guard reason != nil else { return "none" }
        guard mode == .whileAgentsWork else { return mode.rawValue }
        if working > 0 { return "agents" }
        if continuesAt != nil { return "continue" }
        if idleUntil != nil { return "grace" }
        return "phones"
    }

    private struct WeakChat {
        weak var chat: Chat?
    }

    private static var chats: [WeakChat] = []

    static func register(_ chat: Chat) {
        chats.removeAll { $0.chat == nil }
        chats.append(WeakChat(chat: chat))
        current?.track()
    }

    private func track() {
        tracking &+= 1
        let generation = tracking
        let chats = Self.chats.compactMap(\.chat)
        let (working, next) = withObservationTracking {
            (chats.reduce(0) { $0 + $1.awakeWork }, chats.compactMap(\.continuesAt).min())
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.tracking == generation else { return }
                self.track()
            }
        }
        if working != self.working || next != continuesAt { update(working: working, continuesAt: next) }
    }

    private func watchSleep() {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        })
    }

    func willSleep() { slept = (clock.now, nil) }

    func didWake() {
        if let from = slept?.from { slept = (from, clock.now) }
        if let endsAt, endsAt <= clock.now { turnOff() }
        if let idleUntil, idleUntil <= clock.now { self.idleUntil = nil }
        apply()
    }

    static let wakeSettle: TimeInterval = 60

    func sleptThrough(since start: Date) -> Bool {
        guard let slept, slept.from >= start else { return false }
        guard let woke = slept.woke else { return true }
        return clock.now.timeIntervalSince(woke) <= Self.wakeSettle
    }
}

@MainActor
package enum StayAwakePhones {
    package static var onScreen: (@MainActor () -> Int)?

    package static func connected(_ count: Int) { StayAwake.current?.phonesConnected(onScreen?() ?? count) }
}

@MainActor
protocol AwakeHold: AnyObject {
    func hold(_ reason: String?)
}

final class ActivityHold: AwakeHold {
    private var activity: NSObjectProtocol?

    func hold(_ reason: String?) {
        let previous = activity
        activity = reason.map {
            ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .suddenTerminationDisabled, .automaticTerminationDisabled], reason: $0)
        }
        if let previous { ProcessInfo.processInfo.endActivity(previous) }
    }
}

package final class RecordedHold: AwakeHold {
    package private(set) var reasons: [String?] = []
    package var current: String? { reasons.last ?? nil }

    package init() {}

    func hold(_ reason: String?) { reasons.append(reason) }
}

struct PowerState: Equatable {
    var onBattery: Bool
    var percent: Int?
}

@MainActor
protocol PowerSource: AnyObject {
    var state: PowerState { get }
    func watch(_ changed: @escaping @MainActor () -> Void)
}

final class BatteryWatch: PowerSource {
    private var changed: (@MainActor () -> Void)?
    private var source: CFRunLoopSource?

    var state: PowerState {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return PowerState(onBattery: false, percent: nil) }
        let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        var percent: Int?
        let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
        for item in list {
            guard let description = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any],
                description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                let current = description[kIOPSCurrentCapacityKey] as? Int,
                let max = description[kIOPSMaxCapacityKey] as? Int, max > 0
            else { continue }
            percent = current * 100 / max
        }
        return PowerState(onBattery: providing == kIOPSBatteryPowerValue, percent: percent)
    }

    func watch(_ changed: @escaping @MainActor () -> Void) {
        self.changed = changed
        guard source == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard
            let made = IOPSNotificationCreateRunLoopSource(
                { context in
                    guard let context else { return }
                    let watch = Unmanaged<BatteryWatch>.fromOpaque(context).takeUnretainedValue()
                    MainActor.assumeIsolated { watch.changed?() }
                }, context)?.takeRetainedValue()
        else { return }
        source = made
        CFRunLoopAddSource(CFRunLoopGetMain(), made, .defaultMode)
    }
}
