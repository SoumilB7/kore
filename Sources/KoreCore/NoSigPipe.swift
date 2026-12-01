#if canImport(Darwin)
import Darwin
#endif
import Foundation

extension FileHandle {
    /// A write after the reader went (a child that ended, a closed peer) fails with EPIPE instead
    /// of SIGPIPE ending the whole process. Darwin only: Linux has no per-descriptor switch, and
    /// kore-host ignores SIGPIPE in main. Kore ignores it at launch too; this is each pipe's own.
    @discardableResult
    package func noSigPipe() -> FileHandle {
        #if canImport(Darwin)
        _ = fcntl(fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif
        return self
    }
}
