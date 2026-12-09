import Foundation
import KoreCore
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

package enum AttachmentKind: String, Sendable, Codable { case image = "image", text = "text", pdf = "pdf", other = "other" }

package enum Attachments {
    private static let textMIMETypes: Set<String> = [
        "application/json", "application/xml", "application/javascript", "application/typescript",
        "application/x-javascript", "application/x-typescript", "application/x-yaml", "application/yaml",
        "application/x-sh", "application/x-shellscript", "application/sql", "application/graphql",
        "application/toml", "application/x-toml",
    ]

    private static let textExtensions: Set<String> = [
        "json", "yaml", "yml", "toml", "ini", "cfg", "conf", "config", "env", "properties", "js", "jsx", "ts", "tsx",
        "mjs", "cjs", "mts", "cts", "py", "pyw", "rb", "go", "rs", "java", "kt", "kts", "scala", "c", "h", "cpp", "hpp",
        "cc", "cxx", "cs", "fs", "fsx", "swift", "php", "pl", "pm", "lua", "r", "jl", "ex", "exs", "erl", "hrl", "clj",
        "cljs", "cljc", "elm", "hs", "ml", "mli", "v", "sv", "vhd", "vhdl", "asm", "s", "html", "htm", "xhtml", "xml",
        "svg", "css", "scss", "sass", "less", "vue", "svelte", "astro", "sh", "bash", "zsh", "fish", "ps1", "psm1",
        "psd1", "bat", "cmd", "csv", "tsv", "sql", "graphql", "gql", "prisma", "md", "mdx", "markdown", "rst", "txt",
        "text", "rtf", "tex", "latex", "org", "adoc", "asciidoc", "makefile", "cmake", "gradle", "dockerfile",
        "containerfile", "vagrantfile", "rakefile", "gemfile", "podfile", "fastfile", "brewfile", "procfile", "lock",
        "sum", "log", "diff", "patch", "gitignore", "gitattributes", "editorconfig", "prettierrc", "eslintrc",
        "babelrc", "npmrc", "nvmrc", "yarnrc",
    ]

    private static let textFileNames: Set<String> = [
        "license", "readme", "changelog", "authors", "contributors", "copying",
    ]

    package static func kind(of url: URL) -> AttachmentKind {
        if url.hasDirectoryPath { return .other }
        #if canImport(UniformTypeIdentifiers)
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .image) == true { return .image }
        if type?.conforms(to: .pdf) == true { return .pdf }
        let ext = url.pathExtension.lowercased()
        let name = url.lastPathComponent.lowercased()
        if type?.conforms(to: .text) == true || type?.preferredMIMEType.map(textMIMETypes.contains) == true
            || textExtensions.contains(ext) || textExtensions.contains(name) || textFileNames.contains(name)
        {
            return .text
        }
        return .other
        #else
        let ext = url.pathExtension.lowercased()
        let name = url.lastPathComponent.lowercased()
        if ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "svg"].contains(ext) { return .image }
        if ext == "pdf" { return .pdf }
        if textExtensions.contains(ext) || textExtensions.contains(name) || textFileNames.contains(name) { return .text }
        return .other
        #endif
    }

    package struct File: Sendable {
        package let url: URL
        package let name: String
        package let kind: AttachmentKind

        package init(url: URL, name: String, kind: AttachmentKind) {
            self.url = url
            self.name = name
            self.kind = kind
        }
    }

    package static func claudeContent(text: String, files: [File], folder: URL, media: [URL: AttachedMedia] = [:]) -> JSONValue {
        var blocks: [JSONValue] = []
        var references: [String] = []
        var notes: [String] = []
        for file in files {
            switch file.kind {
            case .image:
                if let (mediaType, data) = imagePayload(file.url) {
                    blocks.append([
                        "type": "image",
                        "source": ["type": "base64", "media_type": .string(mediaType), "data": .string(data.base64EncodedString())],
                    ])
                    continue
                }
            case .text:
                if let data = FileBytes.read(file.url, cap: maxTextBytes),
                    let contents = String(data: data, encoding: .utf8)
                {
                    blocks.append([
                        "type": "document", "title": .string(file.name),
                        "source": ["type": "text", "media_type": "text/plain", "data": .string(contents)],
                    ])
                    continue
                }
            case .pdf:
                if let data = FileBytes.read(file.url, cap: maxPDFBytes) {
                    blocks.append([
                        "type": "document", "title": .string(file.name),
                        "source": ["type": "base64", "media_type": "application/pdf", "data": .string(data.base64EncodedString())],
                    ])
                    continue
                }
            case .other:
                if let media = media[file.url] {
                    for frame in media.frames {
                        guard let (mediaType, data) = imagePayload(frame) else { continue }
                        blocks.append([
                            "type": "image",
                            "source": ["type": "base64", "media_type": .string(mediaType), "data": .string(data.base64EncodedString())],
                        ])
                    }
                    notes.append(media.note)
                    continue
                }
            }
            if isFolder(file.url) {
                references.append("@" + relativePath(file.url, in: folder))
            } else {
                notes.append("[file: \(file.url.path)]")
            }
        }
        let body = ([text] + (references.isEmpty ? [] : [references.joined(separator: " ")]) + notes)
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        if !body.isEmpty { blocks.append(["type": "text", "text": .string(body)]) }
        return .array(blocks)
    }

    package static func isFolder(_ url: URL) -> Bool {
        url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    package static func codexInput(text: String, files: [File], media: [URL: AttachedMedia] = [:]) -> JSONValue {
        var items: [JSONValue] = files.map { file in
            file.kind == .image
                ? ["type": "localImage", "path": .string(file.url.path)]
                : ["type": "mention", "name": .string(file.name), "path": .string(file.url.path)]
        }
        items += files.flatMap { media[$0.url]?.frames ?? [] }.map { ["type": "localImage", "path": .string($0.path)] }
        if !text.isEmpty { items.append(["type": "text", "text": .string(text), "text_elements": []]) }
        // Codex mention inputs never reach the model: attached file paths must be in the message text.
        let note = files.filter { $0.kind != .image }.map { media[$0.url]?.note ?? fileNote($0) }
        if !note.isEmpty { items.append(["type": "text", "text": .string(note.joined(separator: "\n\n")), "text_elements": []]) }
        return .array(items)
    }

    package static func fileNote(_ file: File) -> String {
        if file.kind == .text, let data = FileBytes.read(file.url, cap: maxCodexTextBytes),
            let contents = String(data: data, encoding: .utf8)
        {
            return "[file: \(file.url.path)]\n\(contents)\n[/file]"
        }
        return "[file: \(file.url.path)] (attached: open it with your tools)"
    }

    static func isFileNote(_ text: String) -> Bool {
        ["[file: /", "[video: /", "[audio: /"].contains { text.hasPrefix($0) }
    }

    private static let maxTextBytes = 2_000_000
    private static let maxCodexTextBytes = 100_000
    private static let maxPDFBytes = 32_000_000

    // Claude rejects images over 5 MB once base64-encoded.
    package static func imagePayload(_ url: URL) -> (String, Data)? {
        guard let data = FileBytes.read(url, cap: FileCap.image) else { return nil }
        let types = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"]
        return ImageFit.fit(data, mediaType: types[url.pathExtension.lowercased()]).map { ($0.mediaType, $0.data) }
    }

    package static func relativePath(_ url: URL, in folder: URL) -> String {
        let root = folder.path + "/"
        return url.path.hasPrefix(root) ? String(url.path.dropFirst(root.count)) : url.path
    }
}
