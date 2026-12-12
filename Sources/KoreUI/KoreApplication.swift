import AppKit

// An ObjC exception unwound out of a Swift job leaves a dangling job record and crashes later; end here.
package final class KoreApplication: NSApplication {
    package static func install() { _ = KoreApplication.shared }

    package static var reported: (@MainActor (NSException) -> Void)?

    nonisolated package override func reportException(_ exception: NSException) {
        if Self.leftAJob() {
            let thrown = exception.callStackSymbols.joined(separator: "\n")
            fatalError("Objective-C exception out of a Swift job: \(exception.name.rawValue): \(exception.reason ?? "")\n\(thrown)")
        }
        nonisolated(unsafe) let exception = exception
        MainActor.assumeIsolated {
            Self.reported?(exception)
            super.reportException(exception)
        }
    }

    nonisolated static func leftAJob() -> Bool {
        guard withUnsafeCurrentTask(body: { $0 != nil }) else { return false }
        return !Thread.callStackReturnAddresses.contains { address in
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: address.uintValue), &info) != 0, let path = info.dli_fname else { return false }
            return String(cString: path).hasSuffix("/libswift_Concurrency.dylib")
        }
    }
}
