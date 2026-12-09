import Foundation

package struct Attachment: Identifiable {
    package typealias Kind = AttachmentKind

    package let id = UUID()
    package let name: String
    package let kind: Kind
    package let url: URL?
    package let imageData: Data?
    package let look: AnyObject?

    package init(name: String, kind: Kind, url: URL?, imageData: Data?, look: AnyObject?) {
        self.name = name
        self.kind = kind
        self.url = url
        self.imageData = imageData
        self.look = look
    }
}

extension Attachments {
    package static func files(_ attachments: [Attachment]) -> [File] {
        attachments.compactMap { a in a.url.map { File(url: $0, name: a.name, kind: a.kind) } }
    }
}
