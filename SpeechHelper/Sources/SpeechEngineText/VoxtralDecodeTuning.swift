/// How a Voxtral session decodes beyond the model's own defaults.
///
/// At a transcription delay of 80 ms the decoder often misses the token that opens a
/// word, then keeps emitting padding and drops the words that follow. Two rules keep it
/// going: the word nudge, which opens the word once the decoder has leaned towards one
/// for a few frames, and extra silence at the stop, which gives the last syllables time
/// to come out. A longer delay needs neither, so the catalog's 480 ms model decodes as
/// it did without them.
public struct VoxtralDecodeTuning: Equatable, Sendable {
    public struct WordNudge: Equatable, Sendable {
        /// Decoder frames (80 ms each) the word probability is summed over.
        public let window: Int
        /// The sum at which a padding frame becomes the start of a word.
        public let threshold: Float

        public init(window: Int, threshold: Float) {
            self.window = window
            self.threshold = threshold
        }
    }

    /// The longest delay that gets the low-delay rules.
    public static let lowDelayMilliseconds = 80
    public static let lowDelayNudge = WordNudge(window: 8, threshold: 0.35)
    public static let lowDelayTrailingSilenceMilliseconds = 800
    /// The terms a prompt prefix takes. A list of about 150 made transcripts worse.
    public static let maxPrefixTerms = 24
    public static let maxPrefixSlots = 448

    /// Nil when the delay needs no nudge, or when the window is turned off with 0.
    public let wordNudge: WordNudge?
    public let trailingSilenceSamples: Int
    /// Whether the session's terms go in the prompt. Only a checkpoint trained on term
    /// prefixes reads them, so the stock model gets none.
    public let takesPrefixTerms: Bool

    public init(
        delayMs: Int,
        trailingSilenceMilliseconds: Int? = nil,
        nudgeWindow: Int? = nil,
        nudgeThreshold: Float? = nil
    ) {
        let isLowDelay = delayMs <= Self.lowDelayMilliseconds
        let silence = trailingSilenceMilliseconds
            ?? (isLowDelay ? Self.lowDelayTrailingSilenceMilliseconds : 0)
        trailingSilenceSamples = max(0, silence) * 16
        takesPrefixTerms = isLowDelay

        let asked = nudgeWindow != nil || nudgeThreshold != nil
        let window = nudgeWindow ?? Self.lowDelayNudge.window
        wordNudge = (isLowDelay || asked) && window > 0
            ? WordNudge(window: window, threshold: nudgeThreshold ?? Self.lowDelayNudge.threshold)
            : nil
    }
}

/// `--trailing-silence-ms`, `--nudge-window` and `--nudge-threshold`, for benchmarks. Nil
/// leaves `VoxtralDecodeTuning`'s own choice for the delay.
public struct VoxtralDecodeOverrides: Equatable, Sendable {
    public var trailingSilenceMilliseconds: Int?
    public var nudgeWindow: Int?
    public var nudgeThreshold: Float?

    public init() {}

    public func tuning(delayMs: Int) -> VoxtralDecodeTuning {
        VoxtralDecodeTuning(
            delayMs: delayMs,
            trailingSilenceMilliseconds: trailingSilenceMilliseconds,
            nudgeWindow: nudgeWindow,
            nudgeThreshold: nudgeThreshold
        )
    }
}
