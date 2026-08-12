import Foundation

/// Model-ID-derived metadata for context-window math.
/// Mirrors the rules in update_status.py — keep the two in sync.
public enum ModelInfo {
    /// API-generated placeholder lines (model "<synthetic>") carry no real usage.
    public static func isSynthetic(_ model: String) -> Bool {
        model.isEmpty || model.hasPrefix("<")
    }

    /// Best-effort numeric version from a model ID: "claude-opus-4-5-20251101" → 4.5.
    /// Date stamps (>= 2000) are dropped; a second small number becomes the minor
    /// version, so "claude-sonnet-5" → 5.0 and "claude-haiku-4-5-..." → 4.5.
    public static func version(of model: String) -> Double? {
        let nums = model.split(whereSeparator: { !$0.isNumber })
            .compactMap { Int($0) }
            .filter { $0 < 2000 }
        guard let major = nums.first else { return nil }
        let minor = nums.count > 1 && nums[1] < 100 ? nums[1] : 0
        return Double(major) + Double(minor) / 10.0
    }

    /// Context window size for a given Claude model ID.
    ///
    /// Claude 4.6+ and the Claude 5 families (fable/mythos) ship the full 1M
    /// window at standard rates; Opus 4.x in Claude Code already defaulted to
    /// the 1M variant (the [1m] flag isn't written into the transcript). Older
    /// Sonnet/Haiku and unknown IDs fall back to 200k. Overrides (substring →
    /// window, longest matching key wins) come from ~/.claude/agentpulse-config.json.
    public static func contextWindow(forModel model: String, overrides: [String: Int] = [:]) -> Int {
        let m = model.lowercased()
        let hit = overrides
            .filter { m.contains($0.key.lowercased()) && $0.value > 0 }
            .max { a, b in a.key.count < b.key.count }
        if let hit {
            return hit.value
        }
        if m.contains("fable") || m.contains("mythos") || m.contains("opus") {
            return 1_000_000
        }
        if let v = version(of: m), v >= 4.6 {
            return 1_000_000
        }
        return 200_000
    }

    /// Parses {"context_windows": {"claude-fable-5": 1000000}} config JSON.
    /// Returns an empty dict on any malformed input.
    public static func windowOverrides(fromConfigData data: Data) -> [String: Int] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["context_windows"] as? [String: Any] else { return [:] }
        return raw.compactMapValues { ($0 as? Int).flatMap { $0 > 0 ? $0 : nil } }
    }
}
