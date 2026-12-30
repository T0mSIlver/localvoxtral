import Foundation
import MLX
import MLXAudioSTT
import SpeechEngineText

/// MLX-bound adapters between the upstream streaming/offline engines and the
/// server's `SpeechASREngine` / `SpeechOfflineASREngine` contracts. Every type
/// here is confined to the server's serial inference queue.

// MARK: - Voxtral (80 ms & 480 ms streaming engine)

/// Decode configuration promoted for the frozen 80 ms bilingual Voxtral
/// champion (`voxtral80-v11-enc12-qat4`): `0.8 s` trailing silence flush
/// (`pad08`), greedy `VoxtralRealtimeWordNudge(windowSize: 8, threshold: 0.35)`,
/// and short `runtime_ctx`-only `prefixTokenIds` (capped well below the
/// 149-term `personal_vocab` list that regressed nWER by +1.86 pp*).
struct VoxtralDecodeTuning: Sendable {
    static let promoted80msTrailingSilenceMs = 800
    static let promoted80msNudgeWindow = 8
    static let promoted80msNudgeThreshold: Float = 0.35
    static let maxRuntimeContextTerms = 24
    static let maxPrefixSlots = 448

    let trailingSilenceMsOverride: Int?
    let nudgeWindowOverride: Int?
    let nudgeThresholdOverride: Float?

    func resolvedTrailingSilenceSamples(forDelayMs delayMs: Int) -> Int {
        let ms = trailingSilenceMsOverride ?? (delayMs <= 80 ? Self.promoted80msTrailingSilenceMs : 0)
        return max(0, ms) * 16
    }

    func resolvedWordNudge(forDelayMs delayMs: Int) -> VoxtralRealtimeWordNudge? {
        if let w = nudgeWindowOverride {
            guard w > 0 else { return nil }
            return VoxtralRealtimeWordNudge(
                windowSize: w,
                threshold: nudgeThresholdOverride ?? Self.promoted80msNudgeThreshold
            )
        }
        if let tau = nudgeThresholdOverride {
            return VoxtralRealtimeWordNudge(
                windowSize: Self.promoted80msNudgeWindow,
                threshold: tau
            )
        }
        guard delayMs <= 80 else { return nil }
        return VoxtralRealtimeWordNudge(
            windowSize: Self.promoted80msNudgeWindow,
            threshold: Self.promoted80msNudgeThreshold
        )
    }
}

final class VoxtralASREngine: SpeechASREngine, @unchecked Sendable {
    private let model: VoxtralRealtimeModel
    private let tuning: VoxtralDecodeTuning

    init(
        model: VoxtralRealtimeModel,
        tuning: VoxtralDecodeTuning = VoxtralDecodeTuning(
            trailingSilenceMsOverride: nil,
            nudgeWindowOverride: nil,
            nudgeThresholdOverride: nil
        )
    ) {
        self.model = model
        self.tuning = tuning
    }

    func makeSession(
        transcriptionDelayMs: Int?,
        utteranceLimit: UtteranceLimit,
        terms: SessionTerms,
        language _: String?
    ) -> SpeechASRStreamingSession {
        let delayMs = transcriptionDelayMs ?? model.config.transcriptionDelayMs
        let maxDecodedTokens = utteranceLimit.maxDecodedTokens(
            frameRate: model.config.audioEncodingArgs.frameRate
        )
        let wordNudge = tuning.resolvedWordNudge(forDelayMs: delayMs)
        let trailingSilenceSamples = tuning.resolvedTrailingSilenceSamples(forDelayMs: delayMs)

        // Short `runtime_ctx` prefix terms ONLY for Voxtral — never pass a huge
        // global personal_vocab list (regressed +1.86 pp* nWER in own-voice eval).
        let shortTerms = Array(terms.terms.prefix(VoxtralDecodeTuning.maxRuntimeContextTerms))
        let prefixTokenIds = shortTerms.isEmpty
            ? []
            : model.encodePrefixTerms(shortTerms, maxSlots: VoxtralDecodeTuning.maxPrefixSlots)

        return VoxtralASRSession(
            session: model.makeStreamSession(
                temperature: 0.0,
                maxTokens: maxDecodedTokens,
                transcriptionDelayMs: delayMs,
                prefixTokenIds: prefixTokenIds,
                wordNudge: wordNudge
            ),
            maxDecodedTokens: maxDecodedTokens,
            delayMs: delayMs,
            leftPadTokens: model.config.nLeftPadTokens,
            padTokenId: model.config.streamingPadTokenId,
            trailingSilenceSamples: trailingSilenceSamples
        )
    }
}

final class VoxtralASRSession: SpeechASRStreamingSession, @unchecked Sendable {
    private let session: VoxtralRealtimeStreamSession
    private let maxDecodedTokens: Int
    private let delayMs: Int
    private let leftPadTokens: Int
    private let padTokenId: Int
    private let trailingSilenceSamples: Int
    private var samplesTaken = 0

    /// Pad tokens in a row, past the transcription delay, that end a stop's flush
    /// (LVX-110). On 260 term-recall stops the text never went on after one; two
    /// leave a token of margin.
    static let silentTailTokens = 2

    init(
        session: VoxtralRealtimeStreamSession,
        maxDecodedTokens: Int,
        delayMs: Int,
        leftPadTokens: Int,
        padTokenId: Int,
        trailingSilenceSamples: Int = 0
    ) {
        self.session = session
        self.maxDecodedTokens = maxDecodedTokens
        self.delayMs = delayMs
        self.leftPadTokens = leftPadTokens
        self.padTokenId = padTokenId
        self.trailingSilenceSamples = max(0, trailingSilenceSamples)
    }

    func step(_ samples: [Float]) -> SpeechStreamDelta {
        samplesTaken += samples.count
        let delta = session.step(samples)
        return SpeechStreamDelta(text: delta.text, tokenIds: delta.tokenIds)
    }

    /// Feeds any promoted trailing silence flush (e.g. `0.8 s` `pad08` at 80 ms)
    /// followed by the offline right pad's zeros through `step`, stopping once the
    /// tail decodes as silence (`SilentTailStop`).
    func finish() -> SpeechStreamDelta {
        guard samplesTaken > 0, !session.isFinished else {
            let delta = session.finish()
            return SpeechStreamDelta(text: delta.text, tokenIds: delta.tokenIds)
        }
        var text = ""
        var ids: [Int] = []

        // Feed promoted trailing silence flush (`pad08` = 0.8 s = 12,800 samples)
        // before SilentTailStop so the 80 ms model flushes trailing syllables cleanly.
        if trailingSilenceSamples > 0 {
            let padDelta = session.step([Float](repeating: 0, count: trailingSilenceSamples))
            samplesTaken += trailingSilenceSamples
            text += padDelta.text
            ids += padDelta.tokenIds
            if session.isFinished {
                Memory.clearCache()
                return SpeechStreamDelta(text: text, tokenIds: ids)
            }
        }

        let spt = SilentTailStop.samplesPerToken
        let extraPrefix = session.prefixExtraTokens
        var stop = SilentTailStop(
            realSamples: samplesTaken,
            delayMs: delayMs,
            leftPadTokens: leftPadTokens,
            extraPrefixTokens: extraPrefix,
            padTokens: Self.silentTailTokens,
            padTokenId: padTokenId
        )
        let promptLength = 1 + leftPadTokens + extraPrefix + SilentTailStop.delayTokens(delayMs: delayMs)
        let alignment = SilentTailStop.alignmentSamples(after: samplesTaken)
        let alignedRegion = leftPadTokens + extraPrefix + (samplesTaken + alignment) / spt
        let padTokens = SilentTailStop.rightPadTokens(delayMs: delayMs) + 1
        var fed = min(padTokens, max(1, stop.fromPosition + stop.padTokens + 2 - alignedRegion))
        var chunk = alignment + fed * spt
        var observed = session.tokens.count
        flush: while true {
            let delta = session.step([Float](repeating: 0, count: chunk))
            text += delta.text
            ids += delta.tokenIds
            let tokens = session.tokens
            for index in observed..<tokens.count
            where stop.observe(token: tokens[index], position: promptLength + index) {
                break flush
            }
            observed = tokens.count
            guard !session.isFinished, fed < padTokens else { break }
            fed += 1
            chunk = spt
        }
        // As `finish()` does: the flush leaves a cold working set behind.
        Memory.clearCache()
        return SpeechStreamDelta(text: text, tokenIds: ids)
    }

    var text: String { session.text }

    var decodedTokenCount: Int { session.tokens.count }

    var utteranceStop: UtteranceStop? {
        guard session.isFinished else { return nil }
        return UtteranceStop.classify(
            isFinished: true,
            decodedTokenCount: session.tokens.count,
            maxDecodedTokens: maxDecodedTokens
        )
    }
}

// MARK: - Nemotron (the low-memory engine)

final class NemotronASREngine: SpeechASREngine, @unchecked Sendable {
    private let model: NemotronASRModel

    init(model: NemotronASRModel) {
        self.model = model
    }

    func warmUpSamples(transcriptionDelayMs: Int?) -> Int {
        model.isBuffered
            ? NemotronUnifiedLayout.warmUpSamples(forTranscriptionDelayMs: transcriptionDelayMs) : 0
    }

    func makeSession(
        transcriptionDelayMs: Int?,
        utteranceLimit: UtteranceLimit,
        terms _: SessionTerms,
        language: String?
    ) -> SpeechASRStreamingSession {
        let promptKey = NemotronPromptLanguage.key(for: language, in: model.promptDictionary)
        let promptIndex = model.promptDictionary[promptKey ?? model.defaultLanguage]
        FileHandle.standardError.write(Data(
            "speechd: nemotron session language \(promptKey ?? model.defaultLanguage) prompt \(promptIndex.map(String.init) ?? "none")\n".utf8))
        let session: NemotronASRStreamSession
        if model.isBuffered {
            let frames = NemotronUnifiedLayout.frames(forTranscriptionDelayMs: transcriptionDelayMs)
            session = try! model.makeStreamSession(
                language: promptKey,
                bufferedContext: NemotronASRBufferedContext(left: frames[0], chunk: frames[1], right: frames[2])
            )
        } else {
            let rung = NemotronChunkLadder.chunkMilliseconds(forTranscriptionDelayMs: transcriptionDelayMs)
            session = model.makeStreamSession(language: promptKey, chunkMs: rung)
        }
        guard model.isBuffered else {
            return NemotronASRSession(session: session, utteranceLimit: utteranceLimit)
        }
        let model = model
        return NemotronASRSession(
            session: session, utteranceLimit: utteranceLimit,
            redecode: EmptyStreamRedecode(),
            offline: { samples in
                model.generate(
                    audio: MLXArray(samples),
                    generationParameters: STTGenerateParameters(language: promptKey)
                ).text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        )
    }
}

final class NemotronASRSession: SpeechASRStreamingSession, @unchecked Sendable {
    private let session: NemotronASRStreamSession
    private var cap: UtteranceAudioCap
    private var redecode: EmptyStreamRedecode?
    private let offline: (([Float]) -> String)?
    private var redecodedText = ""

    init(
        session: NemotronASRStreamSession,
        utteranceLimit: UtteranceLimit,
        redecode: EmptyStreamRedecode? = nil,
        offline: (([Float]) -> String)? = nil
    ) {
        self.session = session
        self.cap = UtteranceAudioCap(limit: utteranceLimit)
        self.redecode = redecode
        self.offline = offline
    }

    func step(_ samples: [Float]) -> SpeechStreamDelta {
        let accepted = cap.accept(samples.count)
        guard accepted > 0 else { return SpeechStreamDelta(text: "", tokenIds: []) }
        let fed = accepted == samples.count ? samples : Array(samples.prefix(accepted))
        let streamed = session.step(fed)
        redecode?.record(fed, decodedTokens: session.tokens.count)
        return delta(streamed)
    }

    func finish() -> SpeechStreamDelta {
        let streamed = session.finish()
        guard let offline,
              let audio = redecode?.audioToRedecode(decodedTokens: session.tokens.count)
        else { return delta(streamed) }
        let started = ContinuousClock.now
        redecodedText = offline(audio)
        let elapsed = ContinuousClock.now - started
        FileHandle.standardError.write(Data((
            "speechd: Unified streamed 0 tokens on \(audio.count / 16) ms of audible audio; "
                + "offline decode gave \(redecodedText.isEmpty ? "nothing" : "text") in \(elapsed)\n"
        ).utf8))
        return SpeechStreamDelta(text: redecodedText, tokenIds: [])
    }

    var text: String { session.text + redecodedText }

    var decodedTokenCount: Int { session.tokens.count }

    var utteranceStop: UtteranceStop? { cap.stop }

    private func delta(_ delta: NemotronASRStreamSession.Delta) -> SpeechStreamDelta {
        SpeechStreamDelta(text: delta.text, tokenIds: delta.tokenIds)
    }
}

// MARK: - Cohere Transcribe 2 (offline bilingual champion, LVX-135)

final class CohereASREngine: SpeechOfflineASREngine, @unchecked Sendable {
    private let model: CohereTranscribe2Model
    private let defaultTranscriptMode: SpeechTranscriptMode
    private let maxContextTokens: Int

    init(
        model: CohereTranscribe2Model,
        defaultTranscriptMode: SpeechTranscriptMode = .clean,
        maxContextTokens: Int = 256
    ) {
        self.model = model
        self.defaultTranscriptMode = defaultTranscriptMode
        self.maxContextTokens = maxContextTokens
    }

    func warmUpSamples(transcriptionDelayMs _: Int?) -> Int { 0 }

    func transcribeOffline(
        _ request: SpeechOfflineTranscriptionRequest
    ) throws -> SpeechOfflineTranscriptionResult {
        guard !request.samples.isEmpty else {
            return SpeechOfflineTranscriptionResult(text: "", language: request.language)
        }
        let resolvedMode = request.transcriptMode ?? defaultTranscriptMode
        let mode: CohereTranscribe2Options.TranscriptMode =
            resolvedMode == .verbatim ? .verbatim : .clean
        let lang = Self.normalizedLanguage(request.language)
        let options = CohereTranscribe2Options(
            transcriptMode: mode,
            wordTimestamps: request.wordTimestamps && model.supportsWordTimestamps,
            inputSampleRate: request.sampleRate,
            context: request.context,
            contextTerms: request.contextTerms,
            maxContextTokens: maxContextTokens
        )
        let params = STTGenerateParameters(
            maxTokens: 1024,
            temperature: 0.0,
            topP: 1.0,
            topK: 0,
            language: lang
        )
        let output = try model.generate(
            audio: MLXArray(request.samples),
            generationParameters: params,
            options: options
        )
        Memory.clearCache()

        let segments: [SpeechTranscriptionSegment] = (output.segments ?? []).map { seg in
            let start = (seg["start"] as? Double) ?? 0
            let end = (seg["end"] as? Double) ?? 0
            let segText = (seg["text"] as? String) ?? ""
            let words: [SpeechWordTimestamp] = ((seg["words"] as? [[String: Any]]) ?? []).compactMap { w in
                guard let word = (w["word"] as? String) ?? (w["text"] as? String),
                      let ws = w["start"] as? Double,
                      let we = w["end"] as? Double
                else { return nil }
                return SpeechWordTimestamp(word: word, start: ws, end: we)
            }
            return SpeechTranscriptionSegment(start: start, end: end, text: segText, words: words)
        }

        return SpeechOfflineTranscriptionResult(
            text: output.text.trimmingCharacters(in: .whitespacesAndNewlines),
            language: lang,
            segments: segments
        )
    }

    func makeSession(
        transcriptionDelayMs _: Int?,
        utteranceLimit: UtteranceLimit,
        terms: SessionTerms,
        language: String?
    ) -> SpeechASRStreamingSession {
        CohereASRSession(
            engine: self,
            utteranceLimit: utteranceLimit,
            terms: terms,
            language: language
        )
    }

    private static func normalizedLanguage(_ language: String?) -> String {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else { return "auto" }
        if raw == "auto" || CohereTranscribe2Model.languages.contains(raw) {
            return raw
        }
        return "auto"
    }
}

/// Whole-utterance buffering adapter so WebSocket `/v1/realtime` clients and
/// `--bench` can also drive `.cohere` on the shared serial MLX queue.
final class CohereASRSession: SpeechASRStreamingSession, @unchecked Sendable {
    private let engine: CohereASREngine
    private var cap: UtteranceAudioCap
    private let terms: SessionTerms
    private let language: String?
    private var samples: [Float] = []
    private var finalText = ""
    private var tokenCount = 0

    init(
        engine: CohereASREngine,
        utteranceLimit: UtteranceLimit,
        terms: SessionTerms,
        language: String?
    ) {
        self.engine = engine
        self.cap = UtteranceAudioCap(limit: utteranceLimit)
        self.terms = terms
        self.language = language
    }

    func step(_ samples: [Float]) -> SpeechStreamDelta {
        let accepted = cap.accept(samples.count)
        guard accepted > 0 else { return SpeechStreamDelta(text: "", tokenIds: []) }
        self.samples.append(contentsOf: accepted == samples.count ? samples : Array(samples.prefix(accepted)))
        return SpeechStreamDelta(text: "", tokenIds: [])
    }

    func finish() -> SpeechStreamDelta {
        guard !samples.isEmpty else { return SpeechStreamDelta(text: "", tokenIds: []) }
        let request = SpeechOfflineTranscriptionRequest(
            samples: samples,
            sampleRate: 16_000,
            language: language,
            contextTerms: terms.terms
        )
        do {
            let result = try engine.transcribeOffline(request)
            finalText = result.text
            tokenCount = max(finalText.isEmpty ? 0 : 1, finalText.split(whereSeparator: \.isWhitespace).count)
            return SpeechStreamDelta(text: finalText, tokenIds: [])
        } catch {
            FileHandle.standardError.write(Data("speechd: cohere offline decode failed: \(error)\n".utf8))
            return SpeechStreamDelta(text: "", tokenIds: [])
        }
    }

    var text: String { finalText }

    var decodedTokenCount: Int { tokenCount }

    var utteranceStop: UtteranceStop? { cap.stop }
}
