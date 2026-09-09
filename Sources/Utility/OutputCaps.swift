import Foundation

/// Centralized output and buffer truncation constants.
///
/// Long agent sessions can accumulate tens of kilobytes in tool results,
/// inflating prompt size and causing TTFT spikes due to attention costs.
/// These caps enforce hard boundaries at tool outputs and display buffers.
public enum OutputCaps {
    /// Default tool output limit (16KB). Aligned with `BuiltinToolProvider.maxResultChars`.
    public static let defaultToolResultChars = 16 * 1024

    /// Web search output truncation cap (6KB). Keeps search results compact.
    public static let webSearchChars = 6 * 1024

    /// Web fetch body output truncation cap (8KB).
    public static let webFetchBodyChars = 8 * 1024

    /// Maximum characters for raw `run_command` output (16KB).
    public static let runCommandMaxResultChars = 16 * 1024

    /// Head budget for `run_command` head/tail truncation (4KB).
    public static let runCommandHeadChars = 4 * 1024

    /// Tail budget for `run_command` head/tail truncation (12KB).
    public static let runCommandTailChars = 12 * 1024

    /// Maximum characters for labeled `run_command` output (6KB).
    public static let runCommandLabeledMaxChars = 6 * 1024

    /// Maximum display characters per line for formatted command outputs (500 chars).
    public static let runCommandDisplayLineMaxChars = 500

    /// Maximum characters returned by `read_command_log` (8KB).
    public static let readCommandLogMaxChars = 8 * 1024

    /// Maximum diff characters returned for edits/patches (6000 chars).
    public static let maxDiffChars = 6000
}
