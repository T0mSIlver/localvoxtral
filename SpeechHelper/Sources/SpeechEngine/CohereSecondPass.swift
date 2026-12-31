import MLX
import MLXAudioSTT

/// Transcribes a finished dictation again with Cohere Transcribe 2, which reads the whole
/// recording and a list of terms. Used only on the server's inference queue.
final class CohereSecondPass: @unchecked Sendable {
    private let model: CohereTranscribe2Model

    init(model: CohereTranscribe2Model) { self.model = model }

    /// `samples` are 16 kHz mono; the model detects the language. The model keeps the terms
    /// that fit its 256 tokens of context, from the first. Throws `CancellationError` between
    /// two tokens once the calling task is cancelled.
    func transcribe(_ samples: [Float], terms: [String]) throws -> String {
        // As after a dictation: the buffers of the decode go back once it is over.
        defer { Memory.clearCache() }
        return try model.generate(
            audio: MLXArray(samples),
            options: CohereTranscribe2Options(transcriptMode: .clean, contextTerms: terms)
        ).text
    }
}
