import AppKit
import KoreUI

struct WriteFiles: Step {
    let files: [(path: String, text: String)]
    package var label: String { "Write \(files.map(\.path).joined(separator: ", "))" }
    package init(_ files: [(path: String, text: String)]) { self.files = files }

    package func run(_ story: StoryContext) async throws {
        for file in files {
            let url = story.folder.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.text.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

struct RunGit: Step {
    let folder: String
    let args: [String]
    package var label: String { "Run git \(args.joined(separator: " ")) in \(folder.isEmpty ? "the folder" : folder)" }
    package init(in folder: String = "", _ args: String...) {
        self.folder = folder
        self.args = args
    }

    package func run(_ story: StoryContext) async throws {
        let directory = folder.isEmpty ? story.folder : story.folder.appendingPathComponent(folder)
        let config = ["user.name=x", "user.email=x@y", "commit.gpgsign=false", "core.hooksPath=/dev/null"]
        let args = config.flatMap { ["-c", $0] } + args
        let status = await Task.detached { () -> Int32 in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = args
            process.currentDirectoryURL = directory
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch { return -1 }
            process.waitUntilExit()
            return process.terminationStatus
        }.value
        guard status == 0 else { throw StoryFailure.other("\(label) exited \(status)") }
    }
}

struct WaitForFocus: Step {
    let target: Locator
    package var label: String { "Wait for focus in \(target)" }
    package init(_ target: Locator) { self.target = target }

    package func run(_ story: StoryContext) async throws {
        let element = try await story.element(target)
        do {
            try await story.until("\(target) to have focus") {
                guard let responder = element.window?.firstResponder as? NSView, responder.window != nil, let frame = element.frame
                else { return false }
                if let view = element.registeredView, responder.isDescendant(of: view) { return true }
                guard responder is NSTextView else { return false }
                let inside = responder.convert(responder.visibleRect, to: nil)
                return frame.insetBy(dx: -1, dy: -1).contains(CGPoint(x: inside.midX, y: inside.midY))
            }
        } catch StoryFailure.timedOut {
            let focus = element.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing"
            throw StoryFailure.expectation("\(target) to have focus (\(focus) has it)")
        }
    }
}

extension Expect {
    package static func editor(_ what: String, _ check: @escaping @MainActor (StoryEditor) -> Bool) -> Expect {
        Expect(what, found: { story in story.app.workspace?.storyEditor.map { "\($0)" } ?? "no text file in the active tab" }) { story in
            story.app.workspace?.storyEditor.map(check) ?? false
        }
    }

    static func fileTabs(_ what: String, _ check: @escaping @MainActor ([StoryFileTab]) -> Bool) -> Expect {
        Expect(what, found: { story in story.app.workspace.map { "\($0.storyFileTabs)" } }) { story in
            story.app.workspace.map { check($0.storyFileTabs) } ?? false
        }
    }

    package static func search(_ what: String, _ check: @escaping @MainActor (StorySearch) -> Bool) -> Expect {
        Expect(what, found: { story in story.app.workspace?.storySearch.map { "\($0)" } ?? "Search never shown" }) { story in
            guard let search = story.app.workspace?.storySearch, search.finished else { return false }
            return check(search)
        }
    }

    package static func disk(_ path: String, _ text: String) -> Expect {
        let read = { @MainActor (story: StoryContext) in
            try? String(contentsOf: story.folder.appendingPathComponent(path), encoding: .utf8)
        }
        return Expect("\(path) on disk to hold the saved text", found: { read($0).map { "“\($0)”" } ?? "no file" }) { read($0) == text }
    }
}
