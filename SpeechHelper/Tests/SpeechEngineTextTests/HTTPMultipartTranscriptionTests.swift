import Foundation
import SpeechEngineText
import XCTest

final class HTTPMultipartTranscriptionTests: XCTestCase {
    private func makeWAV16k(samples: [Int16], sampleRate: UInt32 = 16_000) -> Data {
        var pcm = Data(capacity: samples.count * 2)
        for s in samples {
            let bits = UInt16(bitPattern: s)
            pcm.append(UInt8(bits & 0xFF))
            pcm.append(UInt8(bits >> 8))
        }
        var data = Data()
        func appendU32(_ v: UInt32) {
            data.append(UInt8(v & 0xFF))
            data.append(UInt8((v >> 8) & 0xFF))
            data.append(UInt8((v >> 16) & 0xFF))
            data.append(UInt8((v >> 24) & 0xFF))
        }
        func appendU16(_ v: UInt16) {
            data.append(UInt8(v & 0xFF))
            data.append(UInt8((v >> 8) & 0xFF))
        }
        data.append(contentsOf: "RIFF".utf8)
        appendU32(UInt32(36 + pcm.count))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendU32(16)
        appendU16(1) // PCM
        appendU16(1) // mono
        appendU32(sampleRate)
        appendU32(sampleRate * 2)
        appendU16(2)
        appendU16(16)
        data.append(contentsOf: "data".utf8)
        appendU32(UInt32(pcm.count))
        data.append(pcm)
        return data
    }

    private func multipartBody(
        boundary: String,
        wav: Data?,
        fields: [(String, String)]
    ) -> Data {
        var body = Data()
        func append(_ s: String) { body.append(contentsOf: s.utf8) }
        if let wav {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"file\"; filename=\"clip.wav\"\r\n")
            append("Content-Type: audio/wav\r\n\r\n")
            body.append(wav)
            append("\r\n")
        }
        for (name, val) in fields {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            append("\(val)\r\n")
        }
        append("--\(boundary)--\r\n")
        return body
    }

    func testParsesCohereMultipartWithRepeatedContextBiasAndTranscriptMode() throws {
        let wav = makeWAV16k(samples: [0, 16_384, -16_384, 0])
        let boundary = "lvx-test-boundary"
        let body = multipartBody(
            boundary: boundary,
            wav: wav,
            fields: [
                ("model", "cohere2-v9v11-blend50-w80-q4fp16"),
                ("language", "fr"),
                ("transcript_mode", "verbatim"),
                ("word_timestamps", "true"),
                ("context_bias", "localvoxtral"),
                ("context_bias", "MLXAudioSTT"),
            ]
        )
        let req = try HTTPMultipartTranscription.parse(
            contentType: "multipart/form-data; boundary=\(boundary)",
            body: body
        )
        XCTAssertEqual(req.sampleRate, 16_000)
        XCTAssertEqual(req.samples.count, 4)
        XCTAssertEqual(req.samples[1], 0.5, accuracy: 1e-4)
        XCTAssertEqual(req.samples[2], -0.5, accuracy: 1e-4)
        XCTAssertEqual(req.language, "fr")
        XCTAssertEqual(req.transcriptMode, .verbatim)
        XCTAssertTrue(req.wordTimestamps)
        XCTAssertNil(req.context)
        XCTAssertEqual(req.contextTerms, ["localvoxtral", "MLXAudioSTT"])
    }

    func testRejectsMutuallyExclusiveContextAndContextBias() {
        let wav = makeWAV16k(samples: [0, 0])
        let boundary = "b1"
        let body = multipartBody(
            boundary: boundary,
            wav: wav,
            fields: [
                ("prompt", "raw context"),
                ("context_bias", "termA"),
            ]
        )
        XCTAssertThrowsError(
            try HTTPMultipartTranscription.parse(
                contentType: "multipart/form-data; boundary=\(boundary)",
                body: body
            )
        ) { error in
            XCTAssertEqual(error as? HTTPMultipartTranscription.ParseError, .mutuallyExclusiveContext)
        }
    }

    func testRejectsInvalidTranscriptMode() {
        let wav = makeWAV16k(samples: [0, 0])
        let boundary = "b2"
        let body = multipartBody(
            boundary: boundary,
            wav: wav,
            fields: [("transcript_mode", "loud")]
        )
        XCTAssertThrowsError(
            try HTTPMultipartTranscription.parse(
                contentType: "multipart/form-data; boundary=\(boundary)",
                body: body
            )
        ) { error in
            XCTAssertEqual(error as? HTTPMultipartTranscription.ParseError, .invalidTranscriptMode("loud"))
        }
    }

    func testResponseJSONEncodesTextAndSegments() throws {
        let result = SpeechOfflineTranscriptionResult(
            text: "Hello world.",
            language: "en",
            segments: [
                SpeechTranscriptionSegment(
                    start: 0.0,
                    end: 1.5,
                    text: "Hello world.",
                    words: [SpeechWordTimestamp(word: "Hello", start: 0.1, end: 0.5)]
                )
            ]
        )
        let json = HTTPMultipartTranscription.responseJSON(for: result)
        let parsed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
        XCTAssertEqual(parsed["text"] as? String, "Hello world.")
        XCTAssertEqual(parsed["language"] as? String, "en")
        let segs = try XCTUnwrap(parsed["segments"] as? [[String: Any]])
        XCTAssertEqual(segs.count, 1)
        let words = try XCTUnwrap(segs[0]["words"] as? [[String: Any]])
        XCTAssertEqual(words.first?["word"] as? String, "Hello")
    }
}
