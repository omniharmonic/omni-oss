import Foundation

/// Short spoken fillers that keep a voice turn feeling like a conversation while
/// Hermes works. A cue never claims an outcome and never carries tool output or
/// arguments: a tool cue is chosen from the tool's name alone.
public enum VoiceCue: Equatable, Sendable {
    /// Said when no answer has started shortly after the turn was sent.
    case acknowledgement
    /// Said when a tool starts running. Carries the tool name only.
    case toolProgress(String)
}

public enum VoiceCuePhrases {
    public static let acknowledgements = ["Mm-hm.", "Okay, one sec.", "Sure, let me look."]

    /// Checked in order; the first group with a keyword inside the lowercased tool name
    /// wins (unless it also contains an excluded word). Specific domains come before the
    /// generic search group, so `web_search` or `gmail_search` name the right place.
    private static let toolPhrases: [(keywords: [String], excluding: [String], phrase: String, label: String)] = [
        (["calendar", "gcal", "event"], [], "Checking your calendar.", "Calendar"),
        (["mail", "comms", "message", "email", "inbox"], [], "Checking your messages.", "Messages"),
        (["web", "browse", "fetch", "http", "url"], [], "Looking that up.", "Web"),
        (["note", "vault", "semantic", "prism"], [], "Looking through your notes.", "Notes"),
        (["search", "query", "lookup"], [], "Looking through your notes.", "Notes"),
        (["task", "todo"], ["delegate"], "Checking your tasks.", "Tasks"),
    ]
    public static let defaultToolPhrase = "Working on it."
    /// The marker label for a tool that matches no group.
    public static let defaultMarkerLabel = "Working"
    /// Every distinct tool phrase plus the default, for prewarming rendered audio.
    public static let toolPhraseSet: [String] = {
        var seen: [String] = []
        for phrase in toolPhrases.map(\.phrase) + [defaultToolPhrase] where !seen.contains(phrase) { seen.append(phrase) }
        return seen
    }()

    private static let placeholderToolNames: Set<String> = ["tool", "unknown", "dynamic"]
    private static let housekeepingToolNames: Set<String> = [
        "memory", "todo", "skill_view", "skills_list", "skill_manage", "tool_search", "clarify",
    ]

    /// Whether a running tool may trigger a narrated tool cue: only a real, named,
    /// user-visible tool. Placeholders, `_`-private names and housekeeping tools never do.
    public static func cuesForTool(named name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("_") else { return false }
        let lowered = trimmed.lowercased()
        return !placeholderToolNames.contains(lowered) && !housekeepingToolNames.contains(lowered)
    }

    /// `variant` picks among acknowledgements (any integer, wrapped); tool phrases ignore it.
    public static func phrase(for cue: VoiceCue, variant: Int) -> String {
        switch cue {
        case .acknowledgement:
            let count = acknowledgements.count
            return acknowledgements[((variant % count) + count) % count]
        case .toolProgress(let name):
            return toolGroup(for: name)?.phrase ?? defaultToolPhrase
        }
    }

    /// The short activity-marker label for a tool, from its name alone (the same first-match groups as `phrase(for:)`).
    public static func markerLabel(forTool name: String) -> String {
        toolGroup(for: name)?.label ?? defaultMarkerLabel
    }

    private static func toolGroup(for name: String) -> (keywords: [String], excluding: [String], phrase: String, label: String)? {
        let lowered = name.lowercased()
        return toolPhrases.first { group in
            group.keywords.contains { lowered.contains($0) } && !group.excluding.contains { lowered.contains($0) }
        }
    }
}
