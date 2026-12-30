import Foundation

/// Append-only transcript snapshot produced by one `step` / `finish` call. The
/// upstream MLX engines each have their own `Delta` type, so the MLX-bound
/// adapters in `SpeechEngine` normalize them to this one. The contract lives
/// here, in the Metal-free target, so the tier-0 lane can test it.
public struct SpeechStreamDelta: Sendable, Equatable {
    public let text: String
    public let tokenIds: [Int]

    public init(text: String, tokenIds: [Int]) {
        self.text = text
        self.tokenIds = tokenIds
    }
}

/// Output transcript formatting mode for engines that expose native clean vs
/// verbatim modes (Cohere Transcribe 2 `<|clean|>` / `<|verbatim|>`).
public enum SpeechTranscriptMode: String, Sendable, Equatable, CaseIterable {
    case clean
    case verbatim
}

/// One offline transcription request decoded from `POST /v1/audio/transcriptions`.
public struct SpeechOfflineTranscriptionRequest: Sendable, Equatable {
    public let samples: [Float]
    public let sampleRate: Int
    public let language: String?
    public let context: String?
    public let contextTerms: [String]
    public let transcriptMode: SpeechTranscriptMode?
    public let wordTimestamps: Bool

    public init(
        samples: [Float],
        sampleRate: Int = 16_000,
        language: String? = nil,
        context: String? = nil,
        contextTerms: [String] = [],
        transcriptMode: SpeechTranscriptMode? = nil,
        wordTimestamps: Bool = false
    ) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.language = language
        self.context = context
        self.contextTerms = contextTerms
        self.transcriptMode = transcriptMode
        self.wordTimestamps = wordTimestamps
    }
}

/// Word-level alignment span returned when `wordTimestamps` is requested.
public struct SpeechWordTimestamp: Sendable, Equatable {
    public let word: String
    public let start: Double
    public let end: Double

    public init(word: String, start: Double, end: Double) {
        self.word = word
        self.start = start
        self.end = end
    }
}

/// Segment span returned by offline transcription.
public struct SpeechTranscriptionSegment: Sendable, Equatable {
    public let start: Double
    public let end: Double
    public let text: String
    public let words: [SpeechWordTimestamp]

    public init(start: Double, end: Double, text: String, words: [SpeechWordTimestamp] = []) {
        self.start = start
        self.end = end
        self.text = text
        self.words = words
    }
}

/// Result of one offline `POST /v1/audio/transcriptions` decode.
public struct SpeechOfflineTranscriptionResult: Sendable, Equatable {
    public let text: String
    public let language: String?
    public let segments: [SpeechTranscriptionSegment]

    public init(
        text: String,
        language: String? = nil,
        segments: [SpeechTranscriptionSegment] = []
    ) {
        self.text = text
        self.language = language
        self.segments = segments
    }
}

/// The slice of a streaming-ASR engine `RealtimeSpeechServer` needs: feed audio,
/// read the growing transcript, flush the trailing partial, and say when the
/// engine stopped decoding on its own. One session per utterance, confined to
/// the server's serial inference queue (MLX inference is not concurrency-safe).
public protocol SpeechASRStreamingSession: AnyObject, Sendable {
    @discardableResult
    func step(_ samples: [Float]) -> SpeechStreamDelta
    @discardableResult
    func finish() -> SpeechStreamDelta
    /// Full transcript decoded so far. The server emits append-only deltas
    /// against this snapshot, never the raw engine delta.
    var text: String { get }
    /// Tokens decoded so far, for the helper's log line only.
    var decodedTokenCount: Int { get }
    /// Why the session stopped decoding before the client's final commit, or
    /// nil while it is still decoding. Each engine classifies its own stop:
    /// Voxtral's decoder counts tokens, Nemotron's RNN-T never ends a stream
    /// so its session counts the audio it was fed.
    var utteranceStop: UtteranceStop? { get }
}

/// A loaded ASR model that opens one streaming session per utterance.
public protocol SpeechASREngine: Sendable {
    func makeSession(
        transcriptionDelayMs: Int?,
        utteranceLimit: UtteranceLimit,
        terms: SessionTerms,
        language: String?
    ) -> SpeechASRStreamingSession
    /// Samples of silence `EngineWarmUp` feeds a throwaway session at load; 0 for none.
    func warmUpSamples(transcriptionDelayMs: Int?) -> Int
}

/// An ASR engine that also serves offline whole-utterance `POST /v1/audio/transcriptions`
/// requests on the server's shared serial MLX inference queue (e.g. Cohere Transcribe 2).
public protocol SpeechOfflineASREngine: SpeechASREngine {
    func transcribeOffline(
        _ request: SpeechOfflineTranscriptionRequest
    ) throws -> SpeechOfflineTranscriptionResult
}

/// Which ASR engine `speechd` drives for a model. The app names it with
/// `--engine`, from its catalog (`SpeechEngineKind` on `SpeechModelOption`,
/// same raw values). Without the flag the helper infers it from the repo id,
/// or from a `--model-dir` checkpoint's `config.json`.
public enum SpeechASREngineKind: String, Sendable, CaseIterable {
    case voxtral
    case nemotron
    case cohere

    /// The engine to load: the one `--engine` names, else the inference
    /// below, which stays the default for a development run against a custom
    /// repo or directory.
    public static func resolve(
        named engine: SpeechASREngineKind?,
        modelID: String?,
        modelDirectory: String?
    ) -> SpeechASREngineKind {
        if let engine { return engine }
        if let modelID { return infer(fromModelID: modelID) }
        if let modelDirectory {
            return infer(fromModelDirectory: URL(fileURLWithPath: modelDirectory))
        }
        return .voxtral
    }

    /// Unknown ids stay on Voxtral: it is what every install ran before a
    /// second engine existed, and a custom repo id is far more likely to be a
    /// Voxtral conversion than anything else.
    public static func infer(fromModelID id: String?) -> SpeechASREngineKind {
        guard let id else { return .voxtral }
        let lower = id.lowercased()
        if lower.contains("cohere") { return .cohere }
        if lower.contains("nemotron") { return .nemotron }
        return .voxtral
    }

    /// `--model-dir` carries no repo id, so read the checkpoint's own
    /// `model_type` ("nemotron_asr", "cohere_asr_v2", "voxtral_realtime").
    /// A missing or unreadable config keeps the Voxtral fallback.
    public static func infer(fromModelDirectory directory: URL) -> SpeechASREngineKind {
        guard let data = try? Data(contentsOf: directory.appending(path: "config.json")),
              let object = try? JSONSerialization.jsonObject(with: data),
              let config = object as? [String: Any],
              let modelType = config["model_type"] as? String
        else { return .voxtral }
        return infer(fromModelID: modelType)
    }
}
