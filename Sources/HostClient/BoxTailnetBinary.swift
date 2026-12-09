import Foundation
import KoreCore
import Tailnet

package enum BoxTailnetBinary {
    package static func asset(_ platform: String) -> String {
        "kore-tailnet-" + platform + (platform.hasPrefix("linux-") ? ".xz" : "")
    }

    package static let releases = "https://github.com/SoumilB7/kore/releases"

    package static func bases(version: String?) -> [URL] {
        let own = version.map { "\(releases)/download/v\($0)" }
        return ([own].compactMap { $0 } + ["\(releases)/latest/download"]).compactMap(URL.init(string:))
    }

    package typealias Fetch = @Sendable (_ url: URL) async -> Data?

    @Sendable package static func download(_ url: URL) async -> Data? {
        guard let (data, response) = try? await URLSession.shared.data(from: url), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    package static func local(
        _ platform: String, override: String? = UserDefaults.standard.string(forKey: BoxBinary.overrideKey), helper: URL? = NetSidecar.helper(),
        build: BoxHostBuild = .here, fetch: Fetch = download, key: String = KoreReleaseKey.base64
    ) async -> (url: URL, temporary: Bool)? {
        let files = FileManager.default
        let name = "kore-tailnet-" + platform
        var found: URL?
        if let path = override, !path.isEmpty {
            let folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            found = [name, name + ".xz"].map { folder.appendingPathComponent($0) }.first { files.fileExists(atPath: $0.path) }
        }
        if found == nil, platform == "macos-arm64", let helper { found = helper }
        let kept = build.folder.appendingPathComponent("\(build.label)-\(name)")
        if found == nil, build.label != "dev", files.isExecutableFile(atPath: kept.path) { found = kept }
        if found == nil, let checkout = build.builtFrom {
            found = [name, name + ".xz"].map { checkout.appendingPathComponent("build/release/" + $0) }.first { files.fileExists(atPath: $0.path) }
        }
        if let found { return unpacked(found, name: name) }
        for base in bases(version: build.version) {
            guard let sums = await fetch(base.appendingPathComponent("SHA256SUMS")),
                  let signature = await fetch(base.appendingPathComponent("SHA256SUMS.sig")),
                  let manifest = try? ReleaseManifest.verified(sums: sums, signature: signature, key: key),
                  manifest.files[asset(platform)] != nil
            else { continue }
            return await take(manifest, from: base, platform: platform, build: build, fetch: fetch)
        }
        return nil
    }

    private static func take(_ manifest: ReleaseManifest, from base: URL, platform: String, build: BoxHostBuild, fetch: Fetch) async -> (url: URL, temporary: Bool)? {
        let files = FileManager.default
        let name = "kore-tailnet-" + platform
        guard let data = await fetch(base.appendingPathComponent(asset(platform))) else { return nil }
        let temp = files.temporaryDirectory.appendingPathComponent("\(asset(platform)).\(UUID().uuidString.prefix(8))")
        defer { try? files.removeItem(at: temp) }
        guard (try? data.write(to: temp)) != nil, (try? manifest.check(temp, as: asset(platform))) != nil,
              let plain = platform.hasPrefix("linux-") ? try? BoxBinary.unxz(data) : data
        else { return nil }
        let kept = build.folder.appendingPathComponent("\(build.label)-\(name)")
        if build.label != "dev", manifest.version == build.version, (try? files.createDirectory(at: build.folder, withIntermediateDirectories: true)) != nil,
           (try? plain.write(to: kept)) != nil, (try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kept.path)) != nil {
            return (kept, false)
        }
        let out = files.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))")
        guard (try? plain.write(to: out)) != nil, (try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: out.path)) != nil else { return nil }
        return (out, true)
    }

    private static func unpacked(_ file: URL, name: String) -> (url: URL, temporary: Bool)? {
        guard file.pathExtension == "xz" else { return (file, false) }
        guard let data = try? Data(contentsOf: file), let plain = try? BoxBinary.unxz(data) else { return nil }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))")
        guard (try? plain.write(to: temp)) != nil else { return nil }
        return (temp, true)
    }
}
