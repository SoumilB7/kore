import Foundation

// Claude's auto-compact uses its own context estimate, which can run far over the real count.
public enum CompactionPin {
    static let claudeWindow = 1_000_000

    static let claudeLaunch = [
        #""autoCompactEnabled":false"#, #""idleCompaction":false"#, #""autoCompactWindow":\#(claudeWindow)"#,
    ]

    public static let claudeKeys = ["autoCompactEnabled", "idleCompaction", "autoCompactWindow"]

    static func claudeSwitch(_ on: Bool) -> [String: JSONValue] {
        ["settings": ["autoCompactEnabled": .bool(on)]]
    }

    static func codexConfig(window: Int?) -> [String: JSONValue] {
        var config: [String: JSONValue] = ["model_post_turn_compact_threshold_percent": 100]
        if let window, window > 0 { config["model_auto_compact_token_limit"] = .number(Double(window)) }
        return config
    }
}
