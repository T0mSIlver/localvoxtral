import Foundation

/// Pure-Swift, Metal-free parser and response encoder for `POST /v1/audio/transcriptions`
/// (multipart/form-data matching `MistralBatchTranscription` plus Cohere 2 fields:
/// `transcript_mode`, `context`/`prompt`, repeated `context_bias`, `language`,
/// and `word_timestamps`).
public enum HTTPMultipartTranscription {
    public static let endpointPath = "/v1/audio/transcriptions"
    /// 64 MiB covers >30 minutes of 16 kHz PCM16 mono WAV with headroom.
    public static let maxRequestBodyBytes = 64 * 1024 * 1024

    public enum ParseError: Error, Equatable, CustomStringConvertible, Sendable {
        case invalidContentType
        case missingBoundary
        case malformedMultipart
        case missingAudioFile
        case invalidWAV(String)
        case invalidTranscriptMode(String)
        case mutuallyExclusiveContext

        public var description: String {
            switch self {
            case .invalidContentType: return "expected multipart/form-data Content-Type"
            case .missingBoundary: return "missing multipart boundary"
            case .malformedMultipart: return "malformed multipart/form-data body"
            case .missingAudioFile: return "missing 'file' audio part"
            case .invalidWAV(let reason): return "invalid WAV audio: \(reason)"
            case .invalidTranscriptMode(let value):
                return "invalid transcript_mode '\(value)' (expected 'clean' or 'verbatim')"
            case .mutuallyExclusiveContext:
                return "specify either 'context'/'prompt' or 'context_bias', not both"
            }
        }
    }

    /// Extract the boundary parameter from a `Content-Type: multipart/form-data; boundary=...` header.
    public static func boundary(fromContentType header: String?) throws -> String {
        guard let header, header.lowercased().contains("multipart/form-data") else {
            throw ParseError.invalidContentType
        }
        for rawParam in header.split(separator: ";").dropFirst() {
            let trimmed = rawParam.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.lowercased().hasPrefix("boundary=") else { continue }
            var value = String(trimmed.dropFirst("boundary=".count))
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            if !value.isEmpty { return value }
        }
        throw ParseError.missingBoundary
    }

    /// Parse a full `POST /v1/audio/transcriptions` multipart body into a transcription request.
    public static func parse(
        contentType: String?,
        body: Data
    ) throws -> SpeechOfflineTranscriptionRequest {
        let boundary = try boundary(fromContentType: contentType)
        let parts = try splitMultipart(body: body, boundary: boundary)

        var wavData: Data?
        var language: String?
        var context: String?
        var contextBias: [String] = []
        var transcriptMode: SpeechTranscriptMode?
        var wordTimestamps = false

        for part in parts {
            switch part.name {
            case "file":
                wavData = part.data
            case "language":
                let val = String(decoding: part.data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty { language = val }
            case "context", "prompt":
                let val = String(decoding: part.data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty { context = val }
            case "context_bias", "context_terms":
                let val = String(decoding: part.data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty { contextBias.append(val) }
            case "transcript_mode":
                let val = String(decoding: part.data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if !val.isEmpty {
                    guard let mode = SpeechTranscriptMode(rawValue: val) else {
                        throw ParseError.invalidTranscriptMode(val)
                    }
                    transcriptMode = mode
                }
            case "word_timestamps":
                let val = String(decoding: part.data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                wordTimestamps = (val == "true" || val == "1" || val == "yes")
            default:
                break
            }
        }

        if context != nil && !contextBias.isEmpty {
            throw ParseError.mutuallyExclusiveContext
        }
        guard let wavData, !wavData.isEmpty else {
            throw ParseError.missingAudioFile
        }
        let decoded = try decodeWAV(wavData)
        return SpeechOfflineTranscriptionRequest(
            samples: decoded.samples,
            sampleRate: decoded.sampleRate,
            language: language,
            context: context,
            contextTerms: contextBias,
            transcriptMode: transcriptMode,
            wordTimestamps: wordTimestamps
        )
    }

    /// Encode a `SpeechOfflineTranscriptionResult` into a compact JSON string matching
    /// OpenAI / Mistral `/v1/audio/transcriptions` (`{"text": "..."}` plus optional metadata).
    public static func responseJSON(for result: SpeechOfflineTranscriptionResult) -> String {
        var obj: [String: Any] = ["text": result.text]
        if let language = result.language, !language.isEmpty {
            obj["language"] = language
        }
        if !result.segments.isEmpty {
            obj["segments"] = result.segments.map { seg -> [String: Any] in
                var entry: [String: Any] = [
                    "start": seg.start,
                    "end": seg.end,
                    "text": seg.text,
                ]
                if !seg.words.isEmpty {
                    entry["words"] = seg.words.map { w -> [String: Any] in
                        ["word": w.word, "start": w.start, "end": w.end]
                    }
                }
                return entry
            }
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]
        ), let json = String(data: data, encoding: .utf8) else {
            return #"{"error":"serialization failed"}"#
        }
        return json
    }

    public static func errorJSON(_ message: String) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: ["error": ["message": message]],
            options: [.sortedKeys, .withoutEscapingSlashes]
        ), let json = String(data: data, encoding: .utf8) else {
            return #"{"error":{"message":"unknown error"}}"#
        }
        return json
    }

    // MARK: - Multipart splitting

    private struct Part {
        let name: String
        let data: Data
    }

    private static func splitMultipart(body: Data, boundary: String) throws -> [Part] {
        let delimiter = Data("--\(boundary)".utf8)
        let crlf = Data("\r\n".utf8)
        let headerSep = Data("\r\n\r\n".utf8)
        let closingSuffix = Data("--".utf8)

        guard let firstRange = body.range(of: delimiter) else {
            throw ParseError.malformedMultipart
        }
        var cursor = firstRange.upperBound
        var parts: [Part] = []

        while cursor < body.endIndex {
            // Check closing `--`
            if cursor + 2 <= body.endIndex,
               body[cursor..<(cursor + 2)] == closingSuffix {
                break
            }
            // Skip CRLF after boundary line
            if cursor + 2 <= body.endIndex, body[cursor..<(cursor + 2)] == crlf {
                cursor += 2
            } else {
                throw ParseError.malformedMultipart
            }
            guard let nextDelim = body.range(of: delimiter, in: cursor..<body.endIndex) else {
                throw ParseError.malformedMultipart
            }
            var partEnd = nextDelim.lowerBound
            if partEnd >= cursor + 2, body[(partEnd - 2)..<partEnd] == crlf {
                partEnd -= 2
            }
            guard let sep = body.range(of: headerSep, in: cursor..<partEnd) else {
                throw ParseError.malformedMultipart
            }
            let headText = String(decoding: body[cursor..<sep.lowerBound], as: UTF8.self)
            let payload = Data(body[sep.upperBound..<partEnd])
            if let name = parseDispositionName(headText) {
                parts.append(Part(name: name, data: payload))
            }
            cursor = nextDelim.upperBound
        }
        return parts
    }

    private static func parseDispositionName(_ headerBlock: String) -> String? {
        for line in headerBlock.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            guard lower.hasPrefix("content-disposition:") else { continue }
            for segment in line.split(separator: ";") {
                let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.lowercased().hasPrefix("name=") else { continue }
                var val = String(trimmed.dropFirst("name=".count))
                if val.hasPrefix("\""), val.hasSuffix("\""), val.count >= 2 {
                    val = String(val.dropFirst().dropLast())
                }
                return val
            }
        }
        return nil
    }

    // MARK: - RIFF/WAV decoder (16-bit PCM or 32-bit float, mono or multi-channel downmixed)

    public static func decodeWAV(_ data: Data) throws -> (samples: [Float], sampleRate: Int) {
        guard data.count >= 12,
              String(data: data[0..<4], encoding: .ascii) == "RIFF",
              String(data: data[8..<12], encoding: .ascii) == "WAVE"
        else {
            throw ParseError.invalidWAV("not a RIFF/WAVE file")
        }

        var format: (code: UInt16, channels: UInt16, rate: UInt32, bits: UInt16)?
        var pcm: Data?
        var index = 12
        while index + 8 <= data.count {
            let chunkID = String(data: data[index..<(index + 4)], encoding: .ascii) ?? ""
            let size = Int(readUInt32(data, at: index + 4))
            let start = index + 8
            let end = start + size
            guard end <= data.count else { throw ParseError.invalidWAV("truncated chunk") }
            if chunkID == "fmt ", size >= 16 {
                format = (
                    readUInt16(data, at: start),
                    readUInt16(data, at: start + 2),
                    readUInt32(data, at: start + 4),
                    readUInt16(data, at: start + 14)
                )
            } else if chunkID == "data" {
                pcm = data.subdata(in: start..<end)
            }
            index = end + (size & 1)
        }

        guard let format, let pcm else {
            throw ParseError.invalidWAV("missing fmt or data chunk")
        }
        guard format.channels >= 1, format.rate > 0 else {
            throw ParseError.invalidWAV("invalid channel count or sample rate")
        }
        let ch = Int(format.channels)
        let bytesPerSample = Int(format.bits) / 8
        guard bytesPerSample > 0 else { throw ParseError.invalidWAV("invalid bit depth") }
        let frameBytes = bytesPerSample * ch
        guard frameBytes > 0 else { throw ParseError.invalidWAV("invalid frame size") }
        let frameCount = pcm.count / frameBytes

        var samples = [Float]()
        samples.reserveCapacity(frameCount)

        if format.code == 1 && format.bits == 16 {
            for f in 0..<frameCount {
                var sum: Float = 0
                let base = f * frameBytes
                for c in 0..<ch {
                    let off = base + c * 2
                    let bits = UInt16(pcm[off]) | (UInt16(pcm[off + 1]) << 8)
                    sum += Float(Int16(bitPattern: bits)) / 32_768.0
                }
                samples.append(sum / Float(ch))
            }
        } else if format.code == 3 && format.bits == 32 {
            for f in 0..<frameCount {
                var sum: Float = 0
                let base = f * frameBytes
                for c in 0..<ch {
                    let off = base + c * 4
                    let bits = readUInt32(pcm, at: off)
                    sum += Float(bitPattern: bits)
                }
                samples.append(sum / Float(ch))
            }
        } else {
            throw ParseError.invalidWAV(
                "unsupported format code=\(format.code) bits=\(format.bits) (expected 16-bit PCM or 32-bit float)"
            )
        }

        return (samples, Int(format.rate))
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
