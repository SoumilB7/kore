import Foundation

/// Kore's dial is the only thing that compacts a chat early; each CLI's own point is the backstop.
///
/// Claude 2.1.322 compacts by its own estimate of the context, which can run far over the real
/// count: a session copied to a box and resumed compacted at 542k of a 967k point (its own
/// `get_context_usage` said 542k; its debug log said `level=compact effectiveWindow=980000`). So
/// every launch has its auto-compact off, idle compaction off (it summarizes a 200k+ chat left
/// idle), and the window at its largest (the CLI takes the model's own when that's smaller), so
/// no account or server window lowers the point. Kore counts; it turns the CLI's auto-compact on
/// only for the rest of a turn that crosses the real point (`CompactionBackstop`), and a launch
/// is always off again.
///
/// Codex counts by the server's usage. Its own early compactions are the post-turn threshold and
/// a lower `model_auto_compact_token_limit` (config.toml's, or a profile's): each thread opens
/// with the threshold off and the limit at the model's effective window, the wheel's window,
/// when Kore knows it. Passed per thread, never written to `~/.codex`.
public enum CompactionPin {
    /// The largest window the CLI takes (`autoCompactWindow`: 100,000 to 1,000,000).
    public static let claudeWindow = 1_000_000

    /// The `--settings` fields every Claude launch carries.
    public static let claudeLaunch = [
        #""autoCompactEnabled":false"#, #""idleCompaction":false"#, #""autoCompactWindow":\#(claudeWindow)"#,
    ]

    /// The `--settings` keys `claudeLaunch` sets: a recording made before the pin plays without them.
    public static let claudeKeys = ["autoCompactEnabled", "idleCompaction", "autoCompactWindow"]

    /// `apply_flag_settings`' params turning Claude's own auto-compact on or off in place.
    public static func claudeSwitch(_ on: Bool) -> [String: JSONValue] {
        ["settings": ["autoCompactEnabled": .bool(on)]]
    }

    /// A Codex thread's config fields: the post-turn compaction off, and its auto-compact limit at
    /// `window` (the model's effective window) when known.
    public static func codexConfig(window: Int?) -> [String: JSONValue] {
        var config: [String: JSONValue] = ["model_post_turn_compact_threshold_percent": 100]
        if let window, window > 0 { config["model_auto_compact_token_limit"] = .number(Double(window)) }
        return config
    }
}
