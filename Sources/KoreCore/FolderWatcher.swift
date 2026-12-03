import Foundation
#if canImport(Darwin)
import CoreServices

/// Reports changes anywhere under a folder: one FSEvents stream for the whole tree, coalesced
/// over `latency`, delivered on the main queue as the changed paths (files and folders). With a
/// `filter`, the stream runs on a queue of its own and the filter sorts each batch there: the
/// main queue hears only what it kept (nothing at all for a batch it emptied), so a tree churned
/// by an install or a build costs main nothing.
public final class FolderWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let handler: @MainActor ([String]) -> Void
    private let filter: (@Sendable ([String]) -> [String])?
    private let queue: DispatchQueue
    /// The watched folder itself was renamed, moved or deleted (FSEvents' root-changed flag).
    @MainActor public var rootChanged: (() -> Void)?

    public init(
        _ folder: URL, latency: TimeInterval = 0.2, filter: (@Sendable ([String]) -> [String])? = nil,
        handler: @escaping @MainActor ([String]) -> Void
    ) {
        self.handler = handler
        self.filter = filter
        // At the QoS the user waits on: a change on disk (a file saved elsewhere, a new file for
        // quick open) shows as soon as it would from main, while the sorting stays off it.
        queue = filter == nil ? .main : DispatchQueue(label: "kore.folder-watcher", qos: .userInitiated)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = Array((unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []).prefix(count))
            let rootFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
            let root = (0..<count).contains { flags[$0] & rootFlag != 0 }
            watcher.deliver(list, root: root)
        }
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        guard
            let stream = FSEventStreamCreate(
                nil, callback, &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                latency, flags)
        else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    /// On the stream's queue: straight to the handler without a filter (that queue is main),
    /// else what the filter keeps, then to main.
    private func deliver(_ paths: [String], root: Bool) {
        guard let filter else {
            MainActor.assumeIsolated {
                if root { rootChanged?() }
                handler(paths)
            }
            return
        }
        let kept = filter(paths)
        guard root || !kept.isEmpty else { return }
        let handler = handler
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                if root { self?.rootChanged?() }
                if !kept.isEmpty { handler(kept) }
            }
        }
    }

    public func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        // A batch the filter is sorting finishes before this watcher can go.
        if filter != nil { queue.sync {} }
    }

    deinit { stop() }
}
#endif

/// A path with every link resolved, as FSEvents and the CLIs report it (`/private/tmp`, not
/// Foundation's `/tmp`); the path itself when it doesn't exist.
public func realPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return (path as NSString).standardizingPath }
    defer { free(resolved) }
    return String(cString: resolved)
}
