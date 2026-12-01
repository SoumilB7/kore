import Foundation

/// The package's built executables, beside the test bundle that's running: whatever scratch path
/// built it (`.build`, the gate's `.build-test`), its products are the bundle's neighbours.
enum BuiltProducts {
    /// The folder holding this test bundle (`…/debug` or `…/Products/Debug`), from the image this
    /// code is loaded from.
    static let folder: URL? = {
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { return nil }
        // …/<Products>/HostClientTests.xctest/Contents/MacOS/HostClientTests
        var url = URL(fileURLWithPath: String(cString: name)).resolvingSymlinksInPath()
        for _ in 0..<4 { url.deleteLastPathComponent() }
        return url
    }()

    /// `name` built beside this bundle, if it's there and runnable.
    static func path(_ name: String) -> String? {
        guard let path = folder?.appendingPathComponent(name).path, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }
}
