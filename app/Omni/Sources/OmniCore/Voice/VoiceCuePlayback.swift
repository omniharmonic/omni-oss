import Foundation

/// When a queued cue may still play. Pure, so the rule is pinned in one place.
public enum VoiceCuePlayback {
    /// Never over an approval. With narration off a cue stops once the answer has
    /// started; with narration on it stops once reply text was queued after the cue.
    public static func shouldPlay(pendingApproval: Bool, narrates: Bool, answerStarted: Bool, textQueuedSinceCue: Bool) -> Bool {
        !pendingApproval && (narrates ? !textQueuedSinceCue : !answerStarted)
    }
}
