import Foundation

package enum ClaudeSettings {
    package static func userFile(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("settings.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    package static let managedFile = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")

    package static var keyFile: URL { keyFile(support: KoreFolders.support) }

    package static func keyFile(support: URL) -> URL {
        support.appendingPathComponent("secrets", isDirectory: true).appendingPathComponent("claude-api-key")
    }

    package static var keyHelper: String { keyHelper(file: keyFile) }

    package static func keyHelper(file: URL) -> String { "/bin/cat " + shellQuoted(file.path) }

    static func shellQuoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    package static let oldKeyHelper = "security find-generic-password -s dev.kore.claude.api-key -w"

    package static func awsAuthRefresh(files: [URL]) -> String? {
        for file in files {
            guard let document = try? SettingsFile.read(file), let command = document.string("awsAuthRefresh") else { continue }
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    package enum Platform: String, CaseIterable, Sendable {
        case bedrock, vertex, foundry

        package var provider: String { rawValue }

        package var name: String {
            switch self {
            case .bedrock: "Amazon Bedrock"
            case .vertex: "Google Vertex AI"
            case .foundry: "Microsoft Foundry"
            }
        }

        package var switchKey: String {
            switch self {
            case .bedrock: "CLAUDE_CODE_USE_BEDROCK"
            case .vertex: "CLAUDE_CODE_USE_VERTEX"
            case .foundry: "CLAUDE_CODE_USE_FOUNDRY"
            }
        }

        package var keys: [String] {
            switch self {
            case .bedrock:
                [switchKey, "AWS_REGION", "AWS_PROFILE", "AWS_BEARER_TOKEN_BEDROCK", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"]
            case .vertex: [switchKey, "ANTHROPIC_VERTEX_PROJECT_ID", "CLOUD_ML_REGION", "GOOGLE_APPLICATION_CREDENTIALS"]
            case .foundry: [switchKey, "ANTHROPIC_FOUNDRY_RESOURCE", "ANTHROPIC_FOUNDRY_API_KEY"]
            }
        }

        package init?(provider: String?) {
            guard let provider, let platform = Platform(rawValue: provider) else { return nil }
            self = platform
        }
    }

    package enum BedrockCredentials: String, CaseIterable, Sendable {
        case profile, apiKey, accessKey, environment
    }

    package enum VertexCredentials: String, CaseIterable, Sendable {
        case gcloud, keyFile, environment
    }

    package enum Setup: Equatable, Sendable {
        case bedrock(credentials: BedrockCredentials, region: String, profile: String?, apiKey: String?, accessKey: AccessKey?)
        case vertex(credentials: VertexCredentials, project: String, region: String, keyFile: String?)
        case foundry(resource: String, apiKey: String?)

        package var platform: Platform {
            switch self {
            case .bedrock: .bedrock
            case .vertex: .vertex
            case .foundry: .foundry
            }
        }

        package var env: [(String, String)] {
            switch self {
            case .bedrock(let credentials, let region, let profile, let apiKey, let accessKey):
                var pairs = [("CLAUDE_CODE_USE_BEDROCK", "1"), ("AWS_REGION", region)]
                switch credentials {
                case .profile: if let profile { pairs.append(("AWS_PROFILE", profile)) }
                case .apiKey: if let apiKey { pairs.append(("AWS_BEARER_TOKEN_BEDROCK", apiKey)) }
                case .accessKey:
                    if let accessKey {
                        pairs.append(("AWS_ACCESS_KEY_ID", accessKey.id))
                        pairs.append(("AWS_SECRET_ACCESS_KEY", accessKey.secret))
                        if let token = accessKey.token, !token.isEmpty { pairs.append(("AWS_SESSION_TOKEN", token)) }
                    }
                case .environment: break
                }
                return pairs
            case .vertex(let credentials, let project, let region, let keyFile):
                var pairs = [("CLAUDE_CODE_USE_VERTEX", "1"), ("ANTHROPIC_VERTEX_PROJECT_ID", project), ("CLOUD_ML_REGION", region)]
                if credentials == .keyFile, let keyFile { pairs.append(("GOOGLE_APPLICATION_CREDENTIALS", keyFile)) }
                return pairs
            case .foundry(let resource, let apiKey):
                var pairs = [("CLAUDE_CODE_USE_FOUNDRY", "1"), ("ANTHROPIC_FOUNDRY_RESOURCE", resource)]
                if let apiKey, !apiKey.isEmpty { pairs.append(("ANTHROPIC_FOUNDRY_API_KEY", apiKey)) }
                return pairs
            }
        }
    }

    package struct AccessKey: Equatable, Sendable {
        package let id: String
        package let secret: String
        package let token: String?

        package init(id: String, secret: String, token: String?) {
            self.id = id
            self.secret = secret
            self.token = token
        }
    }

    static func isPlatformKey(_ key: String) -> Bool {
        key.hasPrefix("CLAUDE_CODE_USE_") || Platform.allCases.contains { $0.keys.contains(key) }
    }

    package static func saving(_ setup: Setup, in document: SettingsDocument) -> SettingsDocument {
        var document = document
        var env = document.object("env")
        env.removeAll(where: isPlatformKey)
        for (key, value) in setup.env { env.set(key, string: value) }
        document.set("env", object: env)
        return document
    }

    package static func removing(_ platform: Platform, from document: SettingsDocument) -> SettingsDocument {
        var document = document
        guard document.text("env") != nil else { return document }
        var env = document.object("env")
        env.removeAll { platform.keys.contains($0) }
        if platform == .bedrock {
            for key in env.keys where key.hasPrefix("ANTHROPIC_DEFAULT_") && key.hasSuffix("_MODEL") {
                if let value = env.string(key), isBedrockModel(value) { env.remove(key) }
            }
        }
        if env.members.isEmpty { document.remove("env") } else { document.set("env", object: env) }
        return document
    }

    static func isBedrockModel(_ value: String) -> Bool {
        let value = value.lowercased()
        if value.hasPrefix("arn:aws:bedrock:") || value.hasPrefix("anthropic.") { return true }
        guard let dot = value.firstIndex(of: "."), value[value.index(after: dot)...].hasPrefix("anthropic.") else { return false }
        return value[..<dot].allSatisfy(\.isLetter)
    }

    package static func savingKey(in document: SettingsDocument) -> SettingsDocument {
        var document = document
        if document.text("env") != nil {
            var env = document.object("env")
            env.removeAll(where: isPlatformKey)
            if env.members.isEmpty { document.remove("env") } else { document.set("env", object: env) }
        }
        document.set("apiKeyHelper", string: keyHelper)
        return document
    }

    package static func removingKey(from document: SettingsDocument) -> SettingsDocument {
        var document = document
        if let helper = document.string("apiKeyHelper"), helper == keyHelper || helper == oldKeyHelper { document.remove("apiKeyHelper") }
        return document
    }

    package enum Saved: Equatable, Sendable {
        case platform(Platform, Summary)
        case key
        case oldKey
    }

    package struct Summary: Equatable, Sendable {
        package var region: String?
        package var profile: String?
        package var project: String?
        package var keyFile: String?
        package var resource: String?
        package var credentials: String

        package func caption(_ platform: Platform) -> String {
            switch platform {
            case .bedrock:
                let credential =
                    switch BedrockCredentials(rawValue: credentials) {
                    case .profile: "profile " + (profile ?? "default")
                    case .apiKey: "API key"
                    case .accessKey: "access key"
                    case .environment, nil: "environment"
                    }
                return [region ?? "us-east-1", credential].joined(separator: " · ")
            case .vertex:
                return [project, region, keyFile == nil ? nil : "key file"].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            case .foundry:
                return [resource ?? "", credentials == "apiKey" ? "API key" : "Azure sign-in"].filter { !$0.isEmpty }.joined(separator: " · ")
            }
        }
    }

    package static func saved(in document: SettingsDocument) -> Saved? {
        let env = document.object("env")
        for platform in Platform.allCases where isOn(env.string(platform.switchKey)) {
            return .platform(platform, summary(platform, env))
        }
        switch document.string("apiKeyHelper") {
        case keyHelper: return .key
        case oldKeyHelper: return .oldKey
        default: return nil
        }
    }

    package static func summary(_ platform: Platform, _ env: SettingsDocument) -> Summary {
        let has = { (key: String) in !(env.string(key) ?? "").isEmpty }
        switch platform {
        case .bedrock:
            let credentials: BedrockCredentials =
                has("AWS_BEARER_TOKEN_BEDROCK") ? .apiKey : has("AWS_ACCESS_KEY_ID") ? .accessKey : has("AWS_PROFILE") ? .profile : .environment
            return Summary(region: env.string("AWS_REGION"), profile: env.string("AWS_PROFILE"), credentials: credentials.rawValue)
        case .vertex:
            let keyFile = env.string("GOOGLE_APPLICATION_CREDENTIALS").flatMap { $0.isEmpty ? nil : $0 }
            return Summary(
                region: env.string("CLOUD_ML_REGION"), project: env.string("ANTHROPIC_VERTEX_PROJECT_ID"), keyFile: keyFile,
                credentials: (keyFile == nil ? VertexCredentials.gcloud : .keyFile).rawValue)
        case .foundry:
            return Summary(resource: env.string("ANTHROPIC_FOUNDRY_RESOURCE"), credentials: has("ANTHROPIC_FOUNDRY_API_KEY") ? "apiKey" : "azure")
        }
    }

    static func isOn(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return ["1", "true", "yes", "on"].contains(value)
    }

    package static func foundryResource(_ text: String) -> String? {
        var name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: name), let host = url.host(), url.scheme != nil {
            name = String(host.prefix { $0 != "." })
        }
        let allowed = name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" }
        guard (2...64).contains(name.count), allowed, !name.hasPrefix("-"), !name.hasSuffix("-") else { return nil }
        return name
    }
}
