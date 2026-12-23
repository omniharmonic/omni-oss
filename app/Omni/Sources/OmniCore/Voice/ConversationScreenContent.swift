import Foundation

/// One activity marker on the conversation screen: a short label for a kind of tool this turn used.
/// A marker is name-level only. It comes from the tool's name, never from its arguments, summary or output.
public struct VoiceActivityMarker: Equatable, Sendable, Identifiable {
    public static let maximumCount = 4

    public let label: String
    public let running: Bool
    public var id: String { label }

    public init(label: String, running: Bool) {
        self.label = label
        self.running = running
    }

    /// This turn's markers: the user-visible tools after the last message the owner sent (stored or pending), one marker per
    /// label in first-seen order, running if any tool with that label is still running, and at most four.
    public static func markers(from timeline: [TimelineItem]) -> [VoiceActivityMarker] {
        let turnStart = timeline.lastIndex { item in
            switch item {
            case .message(_, .user, _, _), .pendingMessage: return true
            default: return false
            }
        }.map { $0 + 1 } ?? timeline.startIndex
        var labels: [String] = []
        var running: [String: Bool] = [:]
        for item in timeline[turnStart...] {
            guard case .tool(_, let name, _, _, let isRunning) = item else { continue }
            // Placeholders, `_`-private and housekeeping tools get no marker, as they get no cue.
            guard VoiceCuePhrases.cuesForTool(named: name) else { continue }
            let label = VoiceCuePhrases.markerLabel(forTool: name)
            if running[label] == nil { labels.append(label) }
            running[label] = (running[label] ?? false) || isRunning
        }
        return labels.prefix(maximumCount).map { VoiceActivityMarker(label: $0, running: running[$0] ?? false) }
    }
}

/// What the conversation screen shows, derived from the voice conversation, the live partial, the reply caption
/// and the thread's timeline. A pure value, so every rule is testable without audio or a view.
public struct ConversationScreenContent: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case preparing, listening, transcribing, working, speaking, paused }
    /// What tapping the orb does.
    public enum OrbAction: Equatable, Sendable { case send, cutIn, resume, none }

    public static let mutedHint = "Mic muted. Omni can still speak."
    public static let liveMicrophoneHint = "Talk anytime. Omni stops and listens."
    public static let cutInHint = "Tap the circle to cut in."
    public static let thinkAloudHint = "Tap the circle when you're done."
    public static let resumeHint = "Tap the circle to resume."
    /// Hands-free listening: Omni answers after the pause. Tapping sends at once.
    public static let automaticHint = "Pause when you're done. Or tap the circle to send now."
    public static func countdownHint(_ seconds: Int) -> String { "Sending in \(max(1, seconds))… Keep talking to add more." }

    public struct Inputs: Equatable {
        public var state: VoiceConversation.State
        public var isMuted: Bool
        public var held: Bool
        public var canCutIn: Bool
        public var problem: String?
        public var captureNotice: String?
        public var liveMicrophone: Bool
        /// Why talking over Omni is off for this session (its output cannot be echo-cancelled), if that is why.
        public var liveMicrophoneNote: String?
        /// Listening while Omni speaks could not start or stopped working: the circle is the way to cut in.
        public var interruptionNotice: String?
        public var endpointMode: VoiceTurnMode
        /// Seconds left before a hands-free turn is sent; nil when no countdown runs.
        public var countdown: Int?
        /// Why hands-free sending is off for this capture (speech detection unavailable), if it is.
        public var activityNotice: String?
        public var hypothesis: String
        public var lastOwnerText: String
        public var caption: ReplyCaption
        public var timeline: [TimelineItem]
        public var title: String

        public init(state: VoiceConversation.State, isMuted: Bool, held: Bool, canCutIn: Bool, problem: String?,
                    captureNotice: String?, liveMicrophone: Bool, endpointMode: VoiceTurnMode, hypothesis: String,
                    lastOwnerText: String, caption: ReplyCaption, timeline: [TimelineItem], title: String,
                    countdown: Int? = nil, activityNotice: String? = nil, liveMicrophoneNote: String? = nil, interruptionNotice: String? = nil) {
            self.liveMicrophoneNote = liveMicrophoneNote
            self.interruptionNotice = interruptionNotice
            self.countdown = countdown
            self.activityNotice = activityNotice
            self.state = state
            self.isMuted = isMuted
            self.held = held
            self.canCutIn = canCutIn
            self.problem = problem
            self.captureNotice = captureNotice
            self.liveMicrophone = liveMicrophone
            self.endpointMode = endpointMode
            self.hypothesis = hypothesis
            self.lastOwnerText = lastOwnerText
            self.caption = caption
            self.timeline = timeline
            self.title = title
        }
    }

    public let title: String
    public let phase: Phase
    public let ownerText: String?
    public let ownerIsLive: Bool
    public let omniSpoken: String
    public let omniUpcoming: String
    public let markers: [VoiceActivityMarker]
    public let hint: String?
    public let orb: OrbAction
    public let isMuted: Bool

    public init(_ inputs: Inputs) {
        let phase = Self.phase(inputs.state, caption: inputs.caption)
        let live = phase == .listening || phase == .transcribing
        let replying = phase == .working || phase == .speaking
        let owner = live ? inputs.hypothesis : inputs.lastOwnerText

        title = inputs.title
        self.phase = phase
        ownerText = owner.isEmpty ? nil : owner
        ownerIsLive = live
        omniSpoken = inputs.caption.spoken
        omniUpcoming = inputs.caption.upcoming
        markers = replying ? VoiceActivityMarker.markers(from: inputs.timeline) : []
        isMuted = inputs.isMuted

        switch phase {
        case .listening: orb = .send
        case .working, .speaking: orb = inputs.canCutIn ? .cutIn : .none
        case .paused: orb = inputs.isMuted ? .none : .resume
        case .preparing, .transcribing: orb = .none
        }

        if inputs.held {
            hint = VoiceConversation.heldNotice
        } else if let problem = inputs.problem {
            hint = problem
        } else if inputs.isMuted {
            hint = Self.mutedHint
        } else if replying {
            // Never promise "talk anytime" when the microphone is not listening over Omni.
            if let note = inputs.liveMicrophoneNote { hint = note + " " + Self.cutInHint }
            else { hint = inputs.liveMicrophone && inputs.interruptionNotice == nil ? Self.liveMicrophoneHint : Self.cutInHint }
        } else if phase == .listening {
            if let notice = inputs.captureNotice { hint = notice }
            else if inputs.endpointMode == .thinkAloud || inputs.activityNotice != nil { hint = Self.thinkAloudHint } // detection off: sending is by hand
            else if let countdown = inputs.countdown { hint = Self.countdownHint(countdown) }
            else { hint = Self.automaticHint }
        } else if phase == .paused {
            hint = Self.resumeHint
        } else {
            hint = nil
        }
    }

    private static func phase(_ state: VoiceConversation.State, caption: ReplyCaption) -> Phase {
        switch state {
        case .off, .paused: return .paused
        case .preparing: return .preparing
        case .listening: return .listening
        case .transcribing: return .transcribing
        case .speaking: return .speaking
        case .answering: return caption.spokenCount < caption.words.count ? .speaking : .working
        }
    }
}

extension ConversationScreenContent.Inputs {
    /// Reads the voice conversation's current state. `lastOwnerText` is the owner's last transcript.
    @MainActor public init(voice: VoiceConversation, hypothesis: String, caption: ReplyCaption,
                           timeline: [TimelineItem], title: String) {
        self.init(state: voice.state, isMuted: voice.isMicrophoneMuted, held: voice.heldUtterance != nil,
                  canCutIn: voice.canCutIn, problem: voice.problem, captureNotice: voice.captureNotice,
                  liveMicrophone: voice.liveMicrophone, endpointMode: voice.endpointMode, hypothesis: hypothesis,
                  lastOwnerText: voice.transcript, caption: caption, timeline: timeline, title: title,
                  countdown: voice.endpointCountdown, activityNotice: voice.activityNotice,
                  liveMicrophoneNote: voice.liveMicrophoneNote, interruptionNotice: voice.interruptionNotice)
    }
}
