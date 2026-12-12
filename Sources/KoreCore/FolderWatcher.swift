import Foundation
#if canImport(Darwin)
import CoreServices

public final class FolderWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let handler: @MainActor ([String]) -> Void
    private let filter: (@Sendable ([String]) -> [String])?
    private let queue: DispatchQueue
    @MainActor public var rootChanged: (() -> Void)?

    public init(
        _ folder: URL, latency: TimeInterval = 0.2, filter: (@Sendable ([String]) -> [String])? = nil,
        handler: @escaping @MainActor ([String]) -> Void
    ) {
        self.handler = handler
        self.filter = filter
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
        if filter != nil { queue.sync {} }
    }

    deinit { stop() }
}
#endif

public func realPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return (path as NSString).standardizingPath }
    defer { free(resolved) }
    return String(cString: resolved)
}
