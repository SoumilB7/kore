import Foundation

// Atomic saves rename a new file over the old; the vnode source must reopen after replace or delete.
public final class FileWatch: @unchecked Sendable {
    private let path: String
    private let handler: @MainActor () -> Void
    #if canImport(Darwin)
    private var source: DispatchSourceFileSystemObject?
    #else
    private var source: AnyObject?
    #endif

    public init(_ url: URL, handler: @escaping @MainActor () -> Void) {
        path = url.path
        self.handler = handler
        arm()
    }

    public func rearm() {
        if source == nil { arm() }
    }

    #if canImport(Darwin)
    private func arm() {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, let source = self.source else { return }
            let replaced = !source.data.isDisjoint(with: [.delete, .rename, .revoke])
            if replaced {
                source.cancel()
                self.source = nil
                self.arm()
            }
            MainActor.assumeIsolated { self.handler() }
        }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
    }
    #else
    private func arm() {}
    #endif

    public func stop() {
        #if canImport(Darwin)
        source?.cancel()
        #endif
        source = nil
    }

    deinit { stop() }
}

public struct Throttle: Sendable {
    public let interval: TimeInterval
    private var last: Date?

    public init(interval: TimeInterval) { self.interval = interval }

    public mutating func pass(at now: Date = Date()) -> Bool {
        if let last, now.timeIntervalSince(last) < interval { return false }
        last = now
        return true
    }
}
