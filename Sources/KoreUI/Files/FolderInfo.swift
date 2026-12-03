import AppKit
import HostClient
import KoreCore
import SwiftUI

/// A folder's Info (the owner, 2026-12-04: "the ability to see its size"), from the explorer's
/// right-click: one popup in Kore's menu style, a line per fact. Its size on disk and what it
/// holds count up as they're found ("Counting…" until done; "at least" past the limit), then
/// its three biggest entries and when anything in it last changed. The Mac counts its own
/// folders off the main thread; a box counts its own (`fs.usage`) and the Mac only asks and
/// shows. Closing the popup stops the count.
@MainActor
final class FolderInfo {
    /// The popup's source (`OptionsMenu`).
    static let source = "folder-info"

    /// Who counts: this Mac's disk, or a box.
    enum Counter {
        case mac(String)
        case box(any BoxFileSource, String)
    }

    /// The one up now (one popup at a time).
    private(set) static var current: FolderInfo?

    private(set) var usage = FolderUsage()
    private(set) var failure: String?
    private let stop = FolderCountStop()
    private var box: BoxUsageRun?

    /// Opens it where the menu was, and starts counting.
    static func show(_ counter: Counter) {
        guard let place = OptionsMenu.shared.lastPlace else { return }
        let info = FolderInfo()
        current = info
        OptionsMenu.shared.show(info.lines, at: place.point, in: place.window, source: source, width: Layout.Options.infoWidth) { [weak info] in
            info?.close()
        }
        info.start(counter)
    }

    private func start(_ counter: Counter) {
        switch counter {
        case .mac(let path):
            let stop = stop
            let tell = UsageThrottle { [weak self] usage in Task { @MainActor in self?.said(usage) } }
            Task.detached(priority: .userInitiated) { [weak self] in
                let usage = FolderCounting.disk(path, cancelled: { stop.isStopped }, progress: { tell.said($0) })
                await MainActor.run {
                    guard !stop.isStopped else { return }
                    if let usage { self?.said(usage) } else { self?.failed("This folder can't be read.") }
                }
            }
        case .box(let source, let path):
            let run = BoxUsageRun { [weak self] usage in self?.said(usage) }
            box = run
            Task { [weak self] in
                let result = await source.usage(path, run: run)
                guard let self, !self.stop.isStopped else { return }
                switch result {
                case .success(let usage): self.said(usage)
                case .failure(let refusal): self.failed(refusal.message)
                }
            }
        }
    }

    private func said(_ usage: FolderUsage) {
        guard !stop.isStopped, !self.usage.done else { return }
        self.usage = usage
        OptionsMenu.shared.update(lines, source: Self.source)
    }

    private func failed(_ message: String) {
        failure = message
        OptionsMenu.shared.update(lines, source: Self.source)
    }

    /// The popup closed: the count stops, here or on the box.
    private func close() {
        stop.stop()
        box?.cancel()
        if Self.current === self { Self.current = nil }
    }

    var lines: [OptionItem] { Self.lines(usage, failure: failure) }

    /// One line per fact: size, what it holds, the three biggest, the newest change, and
    /// "Counting…" while it runs.
    static func lines(_ usage: FolderUsage, failure: String?, now: Date = Date()) -> [OptionItem] {
        if let failure { return [.fact(failure, tint: Theme.secondary)] }
        let size = bytes(usage.bytes)
        var lines: [OptionItem] = [
            .fact("Size", usage.limited ? "at least \(size)" : size),
            .fact("Holds", holds(usage)),
        ]
        if !usage.biggest.isEmpty {
            lines.append(.rule)
            lines += usage.biggest.map { .fact($0.name, bytes($0.bytes), glyph: $0.folder ? "folder" : "doc") }
        }
        if let modified = usage.modified {
            lines += [.rule, .fact("Modified", when(Date(timeIntervalSince1970: Double(modified) / 1000), now: now))]
        }
        if !usage.done { lines += [.rule, .fact("Counting…", tint: Theme.tertiary)] }
        return lines
    }

    static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

    /// "1,204 files · 88 folders"; "Nothing" when it's empty.
    static func holds(_ usage: FolderUsage) -> String {
        guard usage.files + usage.folders > 0 else { return usage.done ? "Nothing" : "—" }
        let at = usage.limited ? "at least " : ""
        func count(_ n: Int, _ one: String, _ many: String) -> String { "\(n.formatted()) \(n == 1 ? one : many)" }
        return at + count(usage.files, "file", "files") + " · " + count(usage.folders, "folder", "folders")
    }

    /// "Today at 14:02", "3 Dec 2026 at 09:40".
    static func when(_ date: Date, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }

    // MARK: Storylines

    /// The open Info's lines, "title value", and whether its count is done.
    package static var storyLines: [String] {
        OptionsMenu.shared.items.filter(\.fact).map { [$0.title, $0.key].compactMap { $0 }.joined(separator: " ") }
    }
    package static var storyDone: Bool { current?.usage.done == true || current?.failure != nil }
}

/// The Mac's count's totals to the main thread at most ten times a second (the last word goes
/// as the count ends).
final class UsageThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var said = Date.distantPast
    private let tell: @Sendable (FolderUsage) -> Void
    static let every: TimeInterval = 0.1

    init(_ tell: @escaping @Sendable (FolderUsage) -> Void) { self.tell = tell }

    func said(_ usage: FolderUsage) {
        let now = Date()
        let due = lock.withLock { () -> Bool in
            guard now.timeIntervalSince(said) >= Self.every else { return false }
            said = now
            return true
        }
        if due { tell(usage) }
    }
}

extension Workspace {
    /// Storylines: the open folder Info's lines ("Size 12 KB"), whether its count has ended, and
    /// whether one is up (closing it stops its count).
    package var storyFolderInfo: [String] { FolderInfo.storyLines }
    package var storyFolderInfoDone: Bool { FolderInfo.storyDone }
    package var storyFolderInfoOpen: Bool { FolderInfo.current != nil }
}
