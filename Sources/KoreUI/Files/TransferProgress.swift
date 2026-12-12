import AppKit
import HostClient
import SwiftUI

@MainActor @Observable
final class TransferProgress {
    static let shared = TransferProgress()

    enum State: Equatable {
        case running
        case paused
        case waiting
        case done
        case failed(String)
    }

    struct Item: Identifiable, Equatable {
        let id: UUID
        var title: String
        var doneTitle: String
        var place: FilePlace?
        var window: String?
        var bytes: Int64 = 0
        var total: Int64 = 0
        var state = State.running
        var shown = false
        var rate: Double = 0
        var sampled: Date
        var sampledBytes: Int64 = 0
        var peer: String?
        var moved = Date()
        var stalled = false
        var resuming = false
        var pausable = false
        var resumable = false
        var note: String?

        var fraction: Double? { total > 0 ? min(1, Double(bytes) / Double(total)) : nil }
        var running: Bool { state == .running }
        var live: Bool { state == .running || state == .waiting || state == .paused }

        static func == (a: Item, b: Item) -> Bool {
            a.id == b.id && a.title == b.title && a.bytes == b.bytes && a.total == b.total && a.state == b.state && a.shown == b.shown
                && a.rate == b.rate && a.stalled == b.stalled && a.resuming == b.resuming && a.resumable == b.resumable && a.note == b.note
        }
    }

    private(set) var items: [Item] = []
    var storyExpanded = false
    @ObservationIgnored private var cancels: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored private var retries: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored private var pauses: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored private var resumes: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored var showAfter: Duration = .milliseconds(500)
    @ObservationIgnored var doneHold: Duration = .seconds(2)
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored var stallAfter: TimeInterval = 30
    @ObservationIgnored var stallCheck: Duration = .seconds(5)
    @ObservationIgnored private var watching = false

    @discardableResult
    func begin(
        _ title: String, done: String, id: UUID = UUID(), place: FilePlace? = nil, window: String? = nil, total: Int64 = 0, peer: String? = nil,
        shown: Bool = false, resuming: Bool = false, cancel: (@MainActor () -> Void)? = nil, retry: (@MainActor () -> Void)? = nil,
        pause: (@MainActor () -> Void)? = nil, resume: (@MainActor () -> Void)? = nil
    ) -> UUID {
        let started = now()
        var item = Item(id: id, title: title, doneTitle: done, place: place, window: window, total: total, sampled: started, peer: peer, moved: started)
        item.shown = shown
        item.resuming = resuming
        item.pausable = pause != nil
        items.append(item)
        cancels[id] = cancel
        retries[id] = retry
        pauses[id] = pause
        resumes[id] = resume
        if peer != nil { watchStalls() }
        if !shown {
            Task { [weak self] in
                guard let delay = self?.showAfter else { return }
                try? await Task.sleep(for: delay)
                self?.edit(id) { if $0.live { $0.shown = true } }
            }
        }
        return id
    }

    func update(_ id: UUID, bytes: Int64, total: Int64? = nil) {
        let time = now()
        edit(id) { item in
            if let total { item.total = total }
            let seconds = time.timeIntervalSince(item.sampled)
            if seconds >= 0.5 {
                let instant = Double(max(0, bytes - item.sampledBytes)) / seconds
                item.rate = item.rate == 0 ? instant : item.rate * 0.7 + instant * 0.3
                item.sampled = time
                item.sampledBytes = bytes
            }
            if bytes > item.bytes {
                item.moved = time
                item.stalled = false
                item.note = nil
                if item.bytes > 0 { item.resuming = false }
            }
            item.bytes = bytes
        }
    }

    func note(_ id: UUID, _ text: String?) {
        edit(id) { if $0.note != text { $0.note = text } }
    }

    func running(_ id: UUID) {
        let time = now()
        edit(id) {
            if $0.state != .running, $0.bytes > 0 { $0.resuming = true }
            $0.state = .running
            $0.rate = 0
            $0.sampled = time
            $0.sampledBytes = $0.bytes
            $0.moved = time
            $0.stalled = false
        }
        if items.contains(where: { $0.id == id && $0.peer != nil }) { watchStalls() }
    }

    func paused(_ id: UUID) {
        edit(id) {
            $0.state = .paused
            $0.shown = true
            $0.rate = 0
            $0.resuming = false
        }
    }

    func waiting(_ id: UUID) {
        edit(id) {
            $0.state = .waiting
            $0.shown = true
            $0.rate = 0
        }
    }

    func finish(_ id: UUID, failure: String? = nil, cancelled: Bool = false, resumable: Bool = false) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        if !resumable || failure == nil { cancels[id] = nil }
        if cancelled || (failure == nil && !item.shown) { return remove(id) }
        if let failure {
            edit(id) {
                $0.state = .failed(failure)
                $0.shown = true
                $0.resumable = resumable
                $0.resuming = false
            }
            return
        }
        retries[id] = nil
        edit(id) {
            $0.state = .done
            if $0.total > 0 { $0.bytes = $0.total }
        }
        Task { [weak self] in
            guard let hold = self?.doneHold else { return }
            try? await Task.sleep(for: hold)
            self?.remove(id)
        }
    }

    func cancel(_ id: UUID) { cancels[id]?() }

    func pause(_ id: UUID) { pauses[id]?() }

    func resume(_ id: UUID) { resumes[id]?() }

    func canResume(_ id: UUID) -> Bool { resumes[id] != nil }

    private(set) var asking: UUID?
    @ObservationIgnored private var askedAt = Date.distantPast
    @ObservationIgnored var armAfter: TimeInterval = 0.5

    func askCancel(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        guard item.pausable || item.resumable else {
            asking = nil
            return cancel(id)
        }
        asking = id
        askedAt = now()
    }

    func keepPartial(_ id: UUID) {
        if asking == id { asking = nil }
        guard let item = items.first(where: { $0.id == id }) else { return }
        if item.state == .running || item.state == .waiting { pause(id) }
    }

    @discardableResult
    func removePartial(_ id: UUID) -> Bool {
        guard asking == id, now().timeIntervalSince(askedAt) >= armAfter else { return false }
        asking = nil
        cancel(id)
        return true
    }

    func checkStalls() {
        let time = now()
        for item in items where item.running && item.peer != nil {
            let stalled = time.timeIntervalSince(item.moved) >= stallAfter
            if stalled != item.stalled { edit(item.id) { $0.stalled = stalled } }
        }
    }

    private func watchStalls() {
        guard !watching else { return }
        watching = true
        Task { [weak self] in
            while let every = self?.stallCheck, self?.items.contains(where: { $0.running && $0.peer != nil }) == true {
                try? await Task.sleep(for: every)
                self?.checkStalls()
            }
            self?.watching = false
        }
    }

    func retry(_ id: UUID) {
        let again = retries[id]
        if items.first(where: { $0.id == id })?.resumable != true { remove(id) }
        again?()
    }

    func dismiss(_ id: UUID) { remove(id) }

    func shown(under root: FilePlace?, window: String?) -> [Item] {
        items.filter { item in
            item.shown && ((root.map { item.place?.within($0) ?? false } ?? false) || (window != nil && item.window == window))
        }
    }

    func remove(_ id: UUID) {
        if asking == id { asking = nil }
        cancels[id] = nil
        retries[id] = nil
        pauses[id] = nil
        resumes[id] = nil
        items.removeAll { $0.id == id }
    }

    private func edit(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items[index]
        change(&item)
        if item != items[index] { items[index] = item }
    }

    static func size(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 KB" }
        guard bytes >= 1000 else { return "\(bytes) bytes" }
        return figures(Double(bytes), digits: 3)
    }

    static func speed(_ rate: Double) -> String {
        rate < 1000 ? "\(Int(rate.rounded())) bytes/s" : figures(rate, digits: 2) + "/s"
    }

    private static func figures(_ value: Double, digits: Int) -> String {
        let units = ["KB", "MB", "GB", "TB", "PB"]
        var amount = value / 1000
        var unit = 0
        while true {
            let decimals = max(0, digits - 1 - (amount >= 1 ? Int(log10(amount).rounded(.down)) : 0))
            let scale = pow(10, Double(decimals))
            let rounded = (amount * scale).rounded() / scale
            if rounded >= 1000, unit < units.count - 1 {
                amount /= 1000
                unit += 1
                continue
            }
            var text = String(format: "%.\(decimals)f", rounded)
            if text.contains(".") {
                while text.hasSuffix("0") { text.removeLast() }
                if text.hasSuffix(".") { text.removeLast() }
            }
            return text + " " + units[unit]
        }
    }

    static func left(remaining: Int64, rate: Double) -> String? {
        guard rate > 0, remaining > 0 else { return nil }
        let seconds = Double(remaining) / rate
        if seconds < 5 { return "a few seconds left" }
        if seconds < 60 { return "\(max(5, Int((seconds / 5).rounded()) * 5)) s left" }
        if seconds < 3600 { return "\(max(1, Int((seconds / 60).rounded()))) min left" }
        let hours = seconds / 3600
        return "\(hours < 10 ? String(format: "%.1f", hours) : String(Int(hours.rounded()))) h left"
    }

    static func head(_ item: Item) -> String {
        switch item.state {
        case .done: return item.doneTitle + (item.total > 0 ? " · " + size(item.total) : "")
        case .running where item.resuming:
            let rest = item.title.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? item.title
            return "Resuming " + rest + "…"
        case .running where item.total == 0 && !item.stalled: return item.title + "…"
        default: return item.title
        }
    }

    static func details(_ item: Item) -> [String] {
        let amount = item.total > 0 ? "\(size(item.bytes)) of \(size(item.total))" : nil
        let waitingFor = item.peer.map { "waiting for \($0)" } ?? "waiting"
        switch item.state {
        case .done: return []
        case .failed(let why): return [why]
        case .paused: return [[amount, "Paused"].compactMap { $0 }.joined(separator: " · ")]
        case .waiting: return [[amount, "Paused · " + (item.note ?? waitingFor)].compactMap { $0 }.joined(separator: " · ")]
        case .running:
            if let note = item.note { return [[amount, note].compactMap { $0 }.joined(separator: " · ")] }
            guard let amount else { return item.stalled ? [waitingFor] : [] }
            if item.stalled { return [amount + " · " + waitingFor, amount] }
            guard item.rate > 0, item.bytes > 0, item.bytes < item.total, !item.resuming else { return [amount] }
            let rate = speed(item.rate)
            guard let left = left(remaining: item.total - item.bytes, rate: item.rate) else { return [amount + " · " + rate, amount] }
            return [amount + " · " + rate + " · " + left, amount + " · " + left, amount]
        }
    }

    static func line(_ item: Item) -> String {
        ([head(item)] + details(item).prefix(1)).joined(separator: " · ")
    }

    static func stacked(_ items: [Item]) -> String {
        let total = items.reduce(Int64(0)) { $0 + $1.total }
        let bytes = items.reduce(Int64(0)) { $0 + min($1.bytes, $1.total) }
        let head = "\(items.count) transfers"
        guard total > 0 else { return head }
        return head + " · \(Int(Double(bytes) / Double(total) * 100))%"
    }

    static func fraction(_ items: [Item]) -> Double? {
        let total = items.reduce(Int64(0)) { $0 + $1.total }
        guard total > 0 else { return nil }
        return min(1, Double(items.reduce(Int64(0)) { $0 + min($1.bytes, $1.total) }) / Double(total))
    }
}

struct TransferBar: View {
    let root: FilePlace?
    var window: String?
    @StateObject private var hovered = Local(false)

    var body: some View {
        let items = TransferProgress.shared.shown(under: root, window: window)
        if !items.isEmpty {
            let progress = TransferProgress.shared
            let open = items.count == 1 || hovered.value || progress.storyExpanded || items.contains { $0.id == progress.asking }
            VStack(alignment: .leading, spacing: Space.sm) {
                if open {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in row(item, index).storyID(StoryID.Explorer.transferRow(index)) }
                } else {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        bar(TransferProgress.fraction(items), failed: false)
                        Text(TransferProgress.stacked(items)).font(Chrome.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                    .storyID(StoryID.Explorer.transferSummary)
                }
            }
            .padding(.horizontal, Layout.Explorer.headerInset)
            .padding(.vertical, Space.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .top) { Rectangle().fill(Theme.Tree.guide).frame(height: Stroke.hairline) }
            .contentShape(Rectangle())
            .onHover { hovered.value = $0 }
            .storyID(StoryID.Explorer.transferBar)
            .transaction { $0.animation = nil }
        }
    }

    @ViewBuilder private func row(_ item: TransferProgress.Item, _ index: Int) -> some View {
        let failed: Bool = if case .failed = item.state { true } else { false }
        let asking = TransferProgress.shared.asking == item.id
        let details = TransferProgress.details(item)
        VStack(alignment: .leading, spacing: Space.xxs) {
            if !failed { bar(item.state == .done ? 1 : item.fraction, failed: false) }
            HStack(spacing: Space.sm) {
                Text(TransferProgress.head(item))
                    .font(Chrome.caption).foregroundStyle(failed ? Theme.text : Theme.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if !asking { actions(item, index) }
            }
            if asking {
                choice(item, index)
            } else if failed, let why = details.first {
                Text(why).font(Chrome.caption).foregroundStyle(Theme.secondary).lineLimit(4).fixedSize(horizontal: false, vertical: true).tip(why)
            } else if !details.isEmpty {
                ViewThatFits(in: .horizontal) {
                    ForEach(details, id: \.self) { Text($0).lineLimit(1).fixedSize() }
                }
                .font(Chrome.caption).monospacedDigit().foregroundStyle(Theme.tertiary)
            }
        }
        .tip(failed || asking ? "" : TransferProgress.line(item))
    }

    @ViewBuilder private func actions(_ item: TransferProgress.Item, _ index: Int) -> some View {
        let progress = TransferProgress.shared
        switch item.state {
        case .running:
            if item.pausable { action("Pause", index) { progress.pause(item.id) } }
            action("Cancel", index) { progress.askCancel(item.id) }
        case .waiting:
            if progress.canResume(item.id) { action("Resume", index, tip: "Try now") { progress.resume(item.id) } }
            action("Cancel", index) { progress.askCancel(item.id) }
        case .paused:
            if progress.canResume(item.id) { action("Resume", index) { progress.resume(item.id) } }
            action("Cancel", index) { progress.askCancel(item.id) }
        case .failed:
            action("Retry", index) { progress.retry(item.id) }
            if item.resumable {
                action("Cancel", index) { progress.askCancel(item.id) }
            } else {
                Button { progress.dismiss(item.id) } label: { Image(systemName: "xmark").font(Chrome.caption) }
                    .buttonStyle(.plain).foregroundStyle(Theme.tertiary).tip("Dismiss").storyID(StoryID.Explorer.transferDismiss)
            }
        case .done:
            EmptyView()
        }
    }

    private func choice(_ item: TransferProgress.Item, _ index: Int) -> some View {
        let progress = TransferProgress.shared
        return HStack(spacing: Space.sm) {
            action("Remove partial", index, danger: true, tip: "Stop and delete what's copied so far") { progress.removePartial(item.id) }
            Spacer(minLength: 0)
            action("Keep partial", index, tip: "Stop and keep what's copied, to resume later") { progress.keepPartial(item.id) }
        }
    }

    private func action(_ title: String, _ index: Int, danger: Bool = false, tip: String? = nil, _ run: @escaping () -> Void) -> some View {
        Button(title, action: run).smallButton(danger: danger).tip(tip ?? "")
            .storyID(StoryID.Explorer.transfer(title, row: index))
    }

    @ViewBuilder private func bar(_ fraction: Double?, failed: Bool) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.Tree.guide)
                Capsule().fill(Theme.accent.opacity(0.8))
                    .frame(width: geometry.size.width * (fraction ?? 0.15))
                    .animation(.linear(duration: 0.25), value: fraction)
            }
        }
        .frame(height: 3)
    }
}

extension Workspace {
    package func storyFailedTransfer(_ title: String, retry: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        TransferProgress.shared.begin(title, done: title, id: id, place: .mac(folder.path), shown: true, retry: retry)
        TransferProgress.shared.finish(id, failure: "It stopped.", resumable: true)
        return id
    }

    package func storyRunningTransfer(
        _ title: String, pause: @escaping @MainActor () -> Void, resume: (@MainActor () -> Void)? = nil, cancel: @escaping @MainActor () -> Void
    ) -> UUID {
        TransferProgress.shared.begin(title, done: title, place: .mac(folder.path), total: 1_000_000, shown: true, cancel: cancel, pause: pause, resume: resume)
    }

    package func storyTransferArm(_ seconds: TimeInterval) { TransferProgress.shared.armAfter = seconds }

    package func storyForgetTransfer(_ id: UUID) { TransferProgress.shared.finish(id, cancelled: true) }

    package func storyTransfer(_ title: String, bytes: Int64, total: Int64, pausable: Bool = false) -> UUID {
        let progress = TransferProgress.shared
        var pause: (@MainActor () -> Void)?, resume: (@MainActor () -> Void)?
        if pausable { pause = {}; resume = {} }
        let id = progress.begin(title, done: title, place: .mac(folder.path), total: total, shown: true, cancel: {}, retry: {}, pause: pause, resume: resume)
        if total > 0 { progress.update(id, bytes: bytes) }
        return id
    }

    package func storyTransferTurns(_ id: UUID, to turn: String, why: String = "", resumable: Bool = false) {
        let progress = TransferProgress.shared
        withAnimation(Motion.fade) {
            switch turn {
            case "waiting": progress.waiting(id)
            case "paused": progress.paused(id)
            case "failed": progress.finish(id, failure: why, resumable: resumable)
            default: progress.remove(id)
            }
        }
    }

    package func storyTransferNote(_ id: UUID, _ text: String?) { TransferProgress.shared.note(id, text) }
    package func storyTransferBytes(_ id: UUID, _ bytes: Int64) { TransferProgress.shared.update(id, bytes: bytes) }
    package func storyTransferDone(_ id: UUID) { TransferProgress.shared.finish(id) }

    package func storyExpandTransfers(_ on: Bool) { TransferProgress.shared.storyExpanded = on }

    package var storyTransferLines: [String] {
        TransferProgress.shared.shown(under: .mac(folder.path), window: nil).map(TransferProgress.line)
    }
}
