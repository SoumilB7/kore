import Foundation

@MainActor func afterThisFrame(_ action: @escaping @MainActor () -> Void) {
    let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max) { _, _ in
        DispatchQueue.main.async { MainActor.assumeIsolated(action) }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
}
