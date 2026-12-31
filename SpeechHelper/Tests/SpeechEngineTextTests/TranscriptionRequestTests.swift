import Foundation
import XCTest

@testable import SpeechEngineText

/// The form the app's `MistralBatchTranscription.multipartBody` writes, as the helper reads it.
final class TranscriptionRequestTests: XCTestCase {
    private static let boundary = "localvoxtral-1234"
    private static let contentType = "multipart/form-data; boundary=\(boundary)"

    private static func wav(
        _ pcm: [UInt8], rate: Int = 16_000, channels: Int = 1, extraChunk: [UInt8] = []
    ) -> Data {
        func little(_ value: Int, _ count: Int) -> [UInt8] {
            (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        }
        let format = Array("fmt ".utf8) + little(16, 4) + little(1, 2) + little(channels, 2)
            + little(rate, 4) + little(rate * 2 * channels, 4) + little(2 * channels, 2) + little(16, 2)
        let chunks = format + extraChunk + Array("data".utf8) + little(pcm.count, 4) + pcm
        return Data(Array("RIFF".utf8) + little(4 + chunks.count, 4) + Array("WAVE".utf8) + chunks)
    }

    private static func form(file: Data?, fields: [(String, String)] = []) -> Data {
        var body = Data()
        if let file {
            body += Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"dictation.wav\"\r\n"
                + "Content-Type: audio/wav\r\n\r\n").utf8)
            body += file + Data("\r\n".utf8)
        }
        for (name, value) in fields {
            body += Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n").utf8)
        }
        return body + Data("--\(boundary)--\r\n".utf8)
    }

    private func refusal(
        contentType: String? = contentType, _ body: Data, file: StaticString = #filePath, line: UInt = #line
    ) -> TranscriptionRequest.Refusal? {
        do {
            _ = try TranscriptionRequest(contentType: contentType, body: body)
            XCTFail("the request was accepted", file: file, line: line)
            return nil
        } catch {
            return error
        }
    }

    func testReadsTheRecordingAndTheTermsAndIgnoresOtherFields() throws {
        let body = Self.form(
            file: Self.wav([0x00, 0x00, 0x00, 0x40, 0x00, 0x80]),
            fields: [
                ("model", "voxtral-mini-transcribe-3-0"), ("context_bias", "Claude Code"),
                ("context_bias", "café, au lait"),
            ])
        // As the server holds it: a slice whose indices don't start at 0.
        let slice = (Data([1, 2, 3]) + body).dropFirst(3)

        let request = try TranscriptionRequest(contentType: Self.contentType, body: slice)

        XCTAssertEqual(request.samples, [0, 0.5, -1])
        XCTAssertEqual(request.terms.terms, ["Claude Code", "café, au lait"])
    }

    /// Any bytes can occur in the samples, the boundary's own included.
    func testABoundaryInsideTheSamplesDoesNotEndTheRecording() throws {
        let pcm = Array("--\(Self.boundary)\r\n\r\n".utf8) + [0]
        XCTAssertEqual(pcm.count % 2, 0)

        let request = try TranscriptionRequest(
            contentType: "multipart/form-data; boundary=\"\(Self.boundary)\"", body: Self.form(file: Self.wav(pcm)))

        XCTAssertEqual(request.samples.count, pcm.count / 2)
    }

    func testSkipsAnOddSizedChunkBeforeTheSamples() throws {
        let list = Array("LIST".utf8) + [3, 0, 0, 0] + [9, 9, 9] + [0]
        let request = try TranscriptionRequest(
            contentType: Self.contentType, body: Self.form(file: Self.wav([0x00, 0x40], extraChunk: list)))
        XCTAssertEqual(request.samples, [0.5])
    }

    func testRefusesWhatItCannotRead() {
        let good = Self.form(file: Self.wav([0, 0]))
        XCTAssertEqual(
            refusal(contentType: "application/json", good), .malformed("the body is not multipart/form-data"))
        XCTAssertEqual(
            refusal(contentType: "multipart/form-data", good), .malformed("the multipart boundary is missing"))
        XCTAssertEqual(refusal(good.dropLast(8)), .malformed("the form is cut short"))
        XCTAssertEqual(refusal(Self.form(file: nil, fields: [("model", "m")])), .malformed("the form has no file"))
        XCTAssertEqual(refusal(Self.form(file: Data("OggS".utf8))), .malformed("the file is not a WAV"))
        XCTAssertEqual(
            refusal(Self.form(file: Self.wav([0, 0]).dropLast(1))), .malformed("the WAV is cut short"))
        for other in [Self.wav([0, 0], rate: 48_000), Self.wav([0, 0, 0, 0], channels: 2)] {
            XCTAssertEqual(refusal(Self.form(file: other)), .malformed("the WAV is not 16 kHz mono PCM16"))
        }
    }

    func testTheHeadDecidesBeforeTheBodyIsRead() throws {
        func refusal(_ method: String, _ length: String?, hasModel: Bool = true) -> TranscriptionRequest.Refusal? {
            do {
                _ = try TranscriptionRequest.bodyLength(method: method, contentLength: length, hasModel: hasModel)
                return nil
            } catch {
                return error
            }
        }
        let twentyMinutes = 20 * 60 * 32_000 + 10_000
        XCTAssertNil(refusal("POST", "\(twentyMinutes)"), "the longest recording the app keeps")
        XCTAssertEqual(refusal("GET", nil), .notPost)
        XCTAssertEqual(refusal("POST", "12", hasModel: false), .noModel)
        XCTAssertEqual(refusal("POST", nil), .missingLength)
        XCTAssertEqual(refusal("POST", "-1"), .missingLength)
        XCTAssertEqual(refusal("POST", "\(TranscriptionRequest.maxBodyBytes + 1)"), .tooLarge)
    }

    func testAnswersAreJSONWhateverTheTextHolds() throws {
        let text = "say \"hi\"\n\\ and é"
        for (json, key) in [
            (TranscriptionRequest.answer(text: text), "text"),
            (TranscriptionRequest.failure(message: text), "message"),
        ] {
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(json.utf8)), [key: text])
        }
    }
}
