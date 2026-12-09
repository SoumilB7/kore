#if canImport(Darwin)
import Darwin
#endif
import Foundation

extension FileHandle {
    // Linux has no per-descriptor SIGPIPE switch; kore-host ignores SIGPIPE in main instead.
    @discardableResult
    package func noSigPipe() -> FileHandle {
        #if canImport(Darwin)
        _ = fcntl(fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif
        return self
    }
}
