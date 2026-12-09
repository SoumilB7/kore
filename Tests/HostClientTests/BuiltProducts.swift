import Foundation

enum BuiltProducts {
    static let folder: URL? = {
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { return nil }
        var url = URL(fileURLWithPath: String(cString: name)).resolvingSymlinksInPath()
        for _ in 0..<4 { url.deleteLastPathComponent() }
        return url
    }()

    static func path(_ name: String) -> String? {
        guard let path = folder?.appendingPathComponent(name).path, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }
}
