import Foundation

/// `POST /v1/audio/transcriptions`: a whole recording, answered in one piece. The app sends
/// a dictation here when it stops, for the second pass. It is the part of Mistral's endpoint
/// that the app uses, so one client serves both: a multipart form with the recording in
/// `file` and one `context_bias` field per term. Any other field is ignored, `model` included.
public struct TranscriptionRequest: Equatable, Sendable {
    public static let path = "/v1/audio/transcriptions"
    /// The app keeps at most 20 minutes of a dictation, which is 38.4 MB.
    public static let maxBodyBytes = 40 * 1024 * 1024

    /// 16 kHz mono, in [-1, 1).
    public let samples: [Float]
    public let terms: SessionTerms

    public enum Refusal: Error, Equatable {
        case notPost
        /// The helper was started without a second-pass model, or it did not load.
        case noModel
        case missingLength
        case tooLarge
        case malformed(String)

        public var status: String {
            switch self {
            case .notPost: return "405 Method Not Allowed"
            case .noModel: return "501 Not Implemented"
            case .missingLength: return "411 Length Required"
            case .tooLarge: return "413 Content Too Large"
            case .malformed: return "400 Bad Request"
            }
        }

        public var message: String {
            switch self {
            case .notPost: return "use POST"
            case .noModel: return "no second-pass model is loaded"
            case .missingLength: return "Content-Length is missing or invalid"
            case .tooLarge: return "the body is over \(TranscriptionRequest.maxBodyBytes) bytes"
            case .malformed(let reason): return reason
            }
        }
    }

    /// The number of body bytes to wait for, from the request's head.
    public static func bodyLength(
        method: String, contentLength: String?, hasModel: Bool
    ) throws(Refusal) -> Int {
        guard method == "POST" else { throw .notPost }
        guard hasModel else { throw .noModel }
        guard let contentLength, let length = Int(contentLength), length >= 0 else {
            throw .missingLength
        }
        guard length <= maxBodyBytes else { throw .tooLarge }
        return length
    }

    public init(contentType: String?, body: Data) throws(Refusal) {
        var recording: Data?
        var terms: [String] = []
        for (name, value) in try Self.fields(of: body, boundary: Self.boundary(in: contentType)) {
            switch name {
            case "file": recording = value
            case "context_bias": terms.append(String(decoding: value, as: UTF8.self))
            default: break
            }
        }
        guard let recording else { throw .malformed("the form has no file") }
        self.samples = try Self.samples(inWAV: recording)
        self.terms = SessionTerms(terms)
    }

    /// `{"text": …}`, the field of the answer the app reads.
    public static func answer(text: String) -> String { json(["text": text]) }

    /// `{"message": …}`, where Mistral puts an error's reason.
    public static func failure(message: String) -> String { json(["message": message]) }

    private static func json(_ object: [String: String]) -> String {
        guard let data = try? JSONEncoder().encode(object) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Multipart

    private static func boundary(in contentType: String?) throws(Refusal) -> String {
        let parts = (contentType ?? "").split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.first?.lowercased() == "multipart/form-data" else {
            throw .malformed("the body is not multipart/form-data")
        }
        guard let boundary = parts.dropFirst().compactMap({ parameter("boundary", in: $0) }).first,
            !boundary.isEmpty
        else { throw .malformed("the multipart boundary is missing") }
        return boundary
    }

    /// `name=value` or `name="value"`; nil for another name.
    private static func parameter(_ name: String, in text: String) -> String? {
        guard text.lowercased().hasPrefix("\(name)=") else { return nil }
        return text.dropFirst(name.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    /// Each part's name and bytes, in order.
    private static func fields(
        of body: Data, boundary: String
    ) throws(Refusal) -> [(name: String, value: Data)] {
        // Every delimiter but the first follows the line break that ends a part, so the
        // same bytes inside a recording's samples are not taken for one.
        let opening = Data("--\(boundary)\r\n".utf8)
        let delimiter = Data("\r\n--\(boundary)".utf8)
        let headEnd = Data("\r\n\r\n".utf8)
        guard body.starts(with: opening) else { throw .malformed("the form does not start with its boundary") }
        var fields: [(name: String, value: Data)] = []
        var start = body.startIndex + opening.count
        while true {
            guard let end = body.range(of: delimiter, in: start..<body.endIndex) else {
                throw .malformed("the form is cut short")
            }
            guard let head = body.range(of: headEnd, in: start..<end.lowerBound) else {
                throw .malformed("a part of the form has no header")
            }
            if let name = fieldName(inHead: body[start..<head.lowerBound]) {
                fields.append((name, Data(body[head.upperBound..<end.lowerBound])))
            }
            let next = body[end.upperBound...].prefix(2)
            if next.elementsEqual("--".utf8) { return fields }
            guard next.elementsEqual("\r\n".utf8) else { throw .malformed("a boundary has no line break") }
            start = end.upperBound + 2
        }
    }

    private static func fieldName(inHead head: Data) -> String? {
        String(decoding: head, as: UTF8.self)
            .components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("content-disposition:") }?
            .split(separator: ";")
            .compactMap { parameter("name", in: $0.trimmingCharacters(in: .whitespaces)) }
            .first
    }

    // MARK: - WAV

    private static func samples(inWAV wav: Data) throws(Refusal) -> [Float] {
        let bytes = [UInt8](wav)
        func integer(at offset: Int, bytes count: Int) -> Int {
            (0..<count).reduce(0) { $0 | Int(bytes[offset + $1]) << (8 * $1) }
        }
        guard bytes.count >= 12, bytes[0..<4].elementsEqual("RIFF".utf8),
            bytes[8..<12].elementsEqual("WAVE".utf8)
        else { throw .malformed("the file is not a WAV") }
        var isExpectedFormat = false
        var offset = 12
        while offset + 8 <= bytes.count {
            let start = offset + 8
            let size = integer(at: offset + 4, bytes: 4)
            guard size <= bytes.count - start else { throw .malformed("the WAV is cut short") }
            if bytes[offset..<offset + 4].elementsEqual("fmt ".utf8), size >= 16 {
                isExpectedFormat = integer(at: start, bytes: 2) == 1  // PCM
                    && integer(at: start + 2, bytes: 2) == 1  // mono
                    && integer(at: start + 4, bytes: 4) == 16_000
                    && integer(at: start + 14, bytes: 2) == 16
            } else if bytes[offset..<offset + 4].elementsEqual("data".utf8) {
                guard isExpectedFormat, let samples = PCM16.decode(Data(bytes[start..<start + size])) else {
                    throw .malformed("the WAV is not 16 kHz mono PCM16")
                }
                return samples
            }
            offset = start + size + size % 2
        }
        throw .malformed("the WAV has no data")
    }
}
