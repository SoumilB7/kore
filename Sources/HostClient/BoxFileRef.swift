import Foundation

package enum BoxFileRef {
    package static let scheme = "kore-box"
    package static let dragType = "dev.kore.box-paths"

    package static func url(_ path: String) -> URL {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.path = path
        return parts.url ?? URL(fileURLWithPath: path)
    }

    package static func path(_ url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        let path = url.path(percentEncoded: false)
        return path.hasPrefix("/") ? path : nil
    }
}
