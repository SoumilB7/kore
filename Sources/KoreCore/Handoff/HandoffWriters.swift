import Foundation

public protocol HandoffWriter: Sendable {
    var id: String { get }
    var product: String { get }
    var company: String { get }
    var instructionFiles: [String] { get }
    func window(model: String?) -> Int
    var overhead: Int { get }
    func write(_ plan: HandoffPlan, into target: HandoffTarget) async throws -> HandoffWritten
}

public struct HandoffTarget: Sendable {
    public let folder: URL
    public let title: String
    public let model: String?
    public let effort: String?
    public let mode: String
    public let planMode: Bool
    public let instructions: URL?
    public var untrusted = false

    public init(folder: URL, title: String, model: String?, effort: String?, mode: String, planMode: Bool, instructions: URL?) {
        self.folder = folder
        self.title = title
        self.model = model
        self.effort = effort
        self.mode = mode
        self.planMode = planMode
        self.instructions = instructions
    }
}

public struct HandoffWritten: Sendable {
    public let session: String
    public let rows: [String]

    public init(session: String, rows: [String] = []) {
        self.session = session
        self.rows = rows
    }
}

public enum HandoffWriters {
    public static let all: [any HandoffWriter] = [ClaudeHandoffWriter(), CodexHandoffWriter()]

    package static let standIns = HostSetting<[String: any HandoffWriter]>([:])

    public static func writer(_ id: String) -> (any HandoffWriter)? {
        standIns.value[id] ?? all.first { $0.id == id }
    }

    public static func instructions(for writer: any HandoffWriter, in folder: URL) -> URL? {
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }
        guard !writer.instructionFiles.contains(where: exists) else { return nil }
        let others = all.filter { $0.id != writer.id }.flatMap(\.instructionFiles)
        return others.first(where: exists).map { folder.appendingPathComponent($0) }
    }

    public static func instructionText(_ file: URL) -> String? {
        guard let data = try? Data(contentsOf: file), !data.isEmpty else { return nil }
        return "Project instructions from \(file.lastPathComponent) in this folder:\n\n" + String(decoding: data.prefix(64 << 10), as: UTF8.self)
    }
}
