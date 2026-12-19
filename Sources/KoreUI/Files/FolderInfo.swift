import AppKit
import HostClient
import KoreCore
import SwiftUI

@MainActor
final class FolderInfo {
    static let source = "folder-info"

    enum Counter {
        case mac(String)
        case box(any BoxFileSource, String)
    }

    private(set) static var current: FolderInfo?

    private(set) var usage = FolderUsage()
    private(set) var failure: String?
    private let stop = FolderCountStop()
    private var box: BoxUsageRun?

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

    private func close() {
        stop.stop()
        box?.cancel()
        if Self.current === self { Self.current = nil }
    }

    var lines: [OptionItem] { Self.lines(usage, failure: failure) }

    static func lines(_ usage: FolderUsage, failure: String?, now: Date = Date()) -> [OptionItem] {
        if let failure { return [.fact(failure, tint: Theme.secondary)] }
        if usage.unreadable { return [.fact(Self.unreadable, tint: Theme.secondary)] }
        let size = bytes(usage.bytes)
        var lines: [OptionItem] = [
            .fact("Size", usage.partial ? "at least \(size)" : size),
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

    static let unreadable = "Can't read this folder"

    static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

    static func holds(_ usage: FolderUsage) -> String {
        guard usage.files + usage.folders > 0 else { return usage.done ? "Nothing" : "—" }
        let at = usage.partial ? "at least " : ""
        func count(_ n: Int, _ one: String, _ many: String) -> String { "\(n.formatted()) \(n == 1 ? one : many)" }
        return at + count(usage.files, "file", "files") + " · " + count(usage.folders, "folder", "folders")
    }

    static func when(_ date: Date, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }

    static var storyLines: [String] {
        OptionsMenu.shared.items.filter(\.fact).map { [$0.title, $0.key].compactMap { $0 }.joined(separator: " ") }
    }
    static var storyDone: Bool { current?.usage.done == true || current?.failure != nil }
}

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
    package var storyFolderInfo: [String] { FolderInfo.storyLines }
    package var storyFolderInfoDone: Bool { FolderInfo.storyDone }
    package var storyFolderInfoOpen: Bool { FolderInfo.current != nil }
}
