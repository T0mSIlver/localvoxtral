import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest

@testable import localvoxtralCore
import localvoxtralTestSupport

/// The polishing server's dialect (#1851): each shape reads only its own
/// reply.
final class PolishWireTests: XCTestCase {
    private static func configuration(_ shape: LLMPolishingRequestShape) -> LLMPolishingConfiguration {
        LLMPolishingConfiguration(
            endpointURL: URL(string: "https://\(StubHTTPProtocol.host)")!, apiKey: "k", model: "m", requestShape: shape)
    }

    // MARK: - Replies

    /// Every OpenAI-compatible server, and Mistral with reasoning off: a
    /// plain string.
    func testChatCompletionsReplyReadsPlainStringContent() {
        let reply = Self.configuration(.openAICompatible).reply(toResponseObject: [
            "choices": [["message": ["role": "assistant", "content": "Où est la gare ?"], "finish_reason": "stop"]],
        ])
        XCTAssertEqual(reply.text, "Où est la gare ?")
        XCTAssertFalse(reply.stoppedAtOutputLimit)
        XCTAssertFalse(reply.refused)
    }

    /// A Mistral model that reasons anyway answers a list of chunks: the
    /// `text` chunks are the answer, concatenated in order; the trace and
    /// unknown chunk types never reach the user's document.
    func testMistralReplyKeepsTextChunksAndDropsThinking() {
        let reply = Self.configuration(.mistral).reply(toResponseObject: [
            "choices": [[
                "message": [
                    "content": [
                        ["type": "thinking", "thinking": [["type": "text", "text": "French spacing."]]],
                        ["type": "text", "text": "Are you coming"],
                        ["type": "something_new", "text": "IGNORED"],
                        ["type": "text", "text": " tomorrow?"],
                    ],
                ],
            ]],
        ])
        XCTAssertEqual(reply.text, "Are you coming tomorrow?")
    }

    /// No text anywhere is no answer: the callers fail it.
    func testChatCompletionsReplyWithoutTextHasNone() {
        let configuration = Self.configuration(.mistral)
        let replies: [[String: Any]] = [
            ["choices": [["message": ["content": [["type": "thinking", "thinking": "hmm"]]]]]],
            ["choices": [["message": ["content": [] as [Any]]]]],
            ["choices": [] as [Any]],
            ["choices": [["message": ["role": "assistant"]]]],
        ]
        for json in replies {
            XCTAssertNil(configuration.reply(toResponseObject: json).text, "\(json)")
        }
    }

    func testCutRepliesAreMarkedOnEachShape() {
        for reason in ["length", "model_length"] {
            XCTAssertTrue(
                Self.configuration(.mistral).reply(toResponseObject: [
                    "choices": [["message": ["content": "Hel"], "finish_reason": reason]],
                ]).stoppedAtOutputLimit, reason)
        }
        for reason in ["max_tokens", "model_context_window_exceeded"] {
            XCTAssertTrue(
                Self.configuration(.anthropic).reply(toResponseObject: [
                    "stop_reason": reason, "content": [["type": "text", "text": "Hel"]],
                ]).stoppedAtOutputLimit, reason)
        }
        let refusal = Self.configuration(.anthropic).reply(toResponseObject: [
            "stop_reason": "refusal", "content": [["type": "text", "text": "I can"]],
        ])
        XCTAssertTrue(refusal.refused)
        XCTAssertFalse(refusal.stoppedAtOutputLimit)
    }

    /// A filtered reply carries the text before the cut: it must read as a
    /// refusal so the service falls back to the transcript, not commit a prefix.
    func testContentFilteredReplyIsRefusedOnChatShapes() {
        for shape in [LLMPolishingRequestShape.openAICompatible, .mistral] {
            let reply = Self.configuration(shape).reply(toResponseObject: [
                "choices": [["message": ["content": "The first sentence."], "finish_reason": "content_filter"]],
            ])
            XCTAssertTrue(reply.refused, "\(shape)")
            XCTAssertFalse(reply.stoppedAtOutputLimit, "\(shape)")
        }
    }

    /// The provider's error sentence can quote the request, and so the dictated
    /// text. The summary the session logs `.public` carries the status only.
    func testRejectionPublicSummaryOmitsProviderErrorText() throws {
        let canary = "private dictation: Project RedPanda acquisition"
        let body = String(
            decoding: try JSONSerialization.data(withJSONObject: ["error": ["message": "Invalid input: \(canary)"]]),
            as: UTF8.self)
        let failure = try XCTUnwrap(
            PolishOutcomeClassifier.failure(
                for: LLMPolishingError.requestFailed(statusCode: 400, body: body),
                endpointURL: URL(string: "http://127.0.0.1:8080")!))
        XCTAssertTrue(failure.message.contains(canary), "the alert copy keeps the provider's reason")
        XCTAssertTrue(failure.publicSummary.contains("HTTP 400"))
        XCTAssertFalse(failure.publicSummary.contains(canary))
    }

    /// Each shape reads its own server's keys only: no guessing the dialect
    /// from what a reply happens to contain.
    func testEachShapeReadsOnlyItsOwnReply() {
        let anthropicReply: [String: Any] = ["stop_reason": "max_tokens", "content": [["type": "text", "text": "Hi"]]]
        let chatReply: [String: Any] = ["choices": [["message": ["content": "Hi"], "finish_reason": "length"]]]

        let asChat = Self.configuration(.openAICompatible).reply(toResponseObject: anthropicReply)
        XCTAssertNil(asChat.text)
        XCTAssertFalse(asChat.stoppedAtOutputLimit)
        let asAnthropic = Self.configuration(.anthropic).reply(toResponseObject: chatReply)
        XCTAssertNil(asAnthropic.text)
        XCTAssertFalse(asAnthropic.stoppedAtOutputLimit)
    }

    // MARK: - Mistral 5 and Mistral Large 4 (#2084)

    func testMistral5AndLarge4ReasoningEffort() {
        for model in [
            "mistral-5-flash",
            "mistral-5-nano",
            "mistral-5-flash-2612",
            "mistral-5-latest",
            "MISTRAL-5-FLASH",
            "mistral-5",
            "mistral-large-4",
            "mistral-large-4-2610",
            "mistral-large-4-latest",
            "MISTRAL-LARGE-4-2610",
            "zai-glm-5-3",
        ] {
            let effort = MistralReasoningEffort.forModel(model)
            XCTAssertEqual(effort, .low, model)
            XCTAssertEqual(effort.wireValue, "low", model)
            XCTAssertEqual(effort.deepened, .high, model)
        }

        for model in [
            "mistral-medium-3-5",
            "mistral-small-4",
            "mistral-large-3",
            "magistral-medium-2509",
            "mistral-50-flash",
            "mistral-large-40-2610",
            "mistral-large-40",
        ] {
            let effort = MistralReasoningEffort.forModel(model)
            XCTAssertEqual(effort, .off, model)
            XCTAssertEqual(effort.wireValue, "none", model)
            XCTAssertEqual(effort.deepened, .high, model)
        }

        let catalog = [
            MistralModel(
                id: "mistral-5-flash", ids: ["mistral-5-flash"],
                supportsChat: true, supportsRealtimeTranscription: false,
                supportsReasoning: true, isDeprecated: false),
            MistralModel(
                id: "mistral-large-4-2610", ids: ["mistral-large-4-2610", "mistral-large-4-latest"],
                supportsChat: true, supportsRealtimeTranscription: false,
                supportsReasoning: true, isDeprecated: false),
            MistralModel(
                id: "mistral-medium-3-5", ids: ["mistral-medium-3-5"],
                supportsChat: true, supportsRealtimeTranscription: false,
                supportsReasoning: true, isDeprecated: false),
            MistralModel(
                id: "mistral-5-nonreasoning", ids: ["mistral-5-nonreasoning"],
                supportsChat: true, supportsRealtimeTranscription: false,
                supportsReasoning: false, isDeprecated: false),
            MistralModel(
                id: "ministral-8b-2512", ids: ["ministral-8b-2512", "ministral-8b-latest"],
                supportsChat: true, supportsRealtimeTranscription: false,
                supportsReasoning: false, isDeprecated: false),
        ]

        XCTAssertEqual(MistralReasoningEffort.forModel("mistral-5-flash", catalog: catalog), .low)
        XCTAssertEqual(MistralReasoningEffort.forModel("mistral-large-4-latest", catalog: catalog), .low)
        XCTAssertEqual(MistralReasoningEffort.forModel("mistral-medium-3-5", catalog: catalog), .off)
        XCTAssertEqual(MistralReasoningEffort.forModel("mistral-5-nonreasoning", catalog: catalog), .omitted)
        XCTAssertEqual(MistralReasoningEffort.forModel("ministral-8b-latest", catalog: catalog), .omitted)
        XCTAssertEqual(MistralReasoningEffort.omitted.deepened, .omitted)
    }

    func testMistral5RequestBodyOmitsSamplingParametersAndSendsLowOrHighEffort() throws {
        let sampling = PolishSamplingDefaults(
            temperature: 0.6, topP: 0.9, topK: 20, minP: 0.05, presencePenalty: 1.0)
        let standardRequest = PolishWireRequest(
            systemPrompt: "You polish dictated text.",
            userPrompts: ["hello"],
            timeout: 40
        )
        let deepRequest = PolishWireRequest(
            systemPrompt: "",
            userPrompts: ["suggest terms"],
            maxTokens: 2000,
            timeout: 600,
            effort: .deep
        )

        for model in ["mistral-5-flash", "mistral-5-nano", "mistral-5-flash-2612", "MISTRAL-5-LATEST"] {
            for configuredSampling in [nil as PolishSamplingDefaults?, sampling] {
                let configuration = LLMPolishingConfiguration(
                    endpointURL: MistralPolishDefaults.endpoint,
                    apiKey: "k",
                    model: model,
                    samplingDefaults: configuredSampling,
                    requestShape: .mistral
                )
                let standardBody = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: configuration.body(for: standardRequest)) as? [String: Any])
                XCTAssertEqual(standardBody["reasoning_effort"] as? String, "low", model)
                XCTAssertNil(standardBody["temperature"], "Mistral 5 refuses temperature: \(model)")
                XCTAssertNil(standardBody["top_p"], "Mistral 5 omits top_p: \(model)")
                XCTAssertNil(standardBody["presence_penalty"], "Mistral 5 omits presence_penalty: \(model)")
                XCTAssertNotNil(standardBody["prompt_cache_key"], model)

                let deepBody = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: configuration.body(for: deepRequest)) as? [String: Any])
                XCTAssertEqual(deepBody["reasoning_effort"] as? String, "high", model)
                XCTAssertNil(deepBody["temperature"], model)
                XCTAssertNil(deepBody["top_p"], model)
                XCTAssertNil(deepBody["presence_penalty"], model)
            }
        }
    }

    func testOtherMistralModelsAndOpenAICompatibleKeepSamplingParameters() throws {
        let sampling = PolishSamplingDefaults(temperature: 0.6, topP: 0.9, presencePenalty: 1.0)
        let request = PolishWireRequest(
            systemPrompt: "You polish dictated text.",
            userPrompts: ["hello"],
            timeout: 40
        )

        let mistralCases: [(model: String, expectedEffort: String)] = [
            ("mistral-large-4", "low"),
            ("mistral-large-4-2610", "low"),
            ("mistral-medium-3-5", "none"),
            ("mistral-small-4", "none"),
            ("zai-glm-5-3", "low"),
        ]
        for (model, expectedEffort) in mistralCases {
            let configuration = LLMPolishingConfiguration(
                endpointURL: MistralPolishDefaults.endpoint,
                apiKey: "k",
                model: model,
                samplingDefaults: sampling,
                requestShape: .mistral
            )
            let body = try XCTUnwrap(
                JSONSerialization.jsonObject(with: configuration.body(for: request)) as? [String: Any])
            XCTAssertEqual(body["reasoning_effort"] as? String, expectedEffort, model)
            XCTAssertEqual(body["temperature"] as? Double, 0.6, model)
            XCTAssertEqual(body["top_p"] as? Double, 0.9, model)
            XCTAssertEqual(body["presence_penalty"] as? Double, 1.0, model)
        }

        let large4DefaultSampling = LLMPolishingConfiguration(
            endpointURL: MistralPolishDefaults.endpoint,
            apiKey: "k",
            model: "mistral-large-4",
            requestShape: .mistral
        )
        let large4Body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: large4DefaultSampling.body(for: request)) as? [String: Any])
        XCTAssertEqual(large4Body["reasoning_effort"] as? String, "low")
        XCTAssertEqual(large4Body["temperature"] as? Double, 0.3)

        // OpenAI-compatible servers keep sampling fields even if the model name starts with mistral-5-.
        let openAIConfig = LLMPolishingConfiguration(
            endpointURL: URL(string: "http://127.0.0.1:8080")!,
            apiKey: "",
            model: "mistral-5-flash",
            samplingDefaults: sampling,
            requestShape: .openAICompatible
        )
        let openAIBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: openAIConfig.body(for: request)) as? [String: Any])
        XCTAssertEqual(openAIBody["temperature"] as? Double, 0.6)
        XCTAssertEqual(openAIBody["top_p"] as? Double, 0.9)
        XCTAssertEqual(openAIBody["presence_penalty"] as? Double, 1.0)
    }

    // MARK: - Provider error codes in public logs (#2084)

    func testRejectionPublicLogsIncludeValidatedProviderErrorCode() throws {
        let endpoint = URL(string: "https://api.mistral.ai")!
        let canary = "private dictation: Project RedPanda"

        // Top-level integer code (Mistral 5 error 3051).
        let intCodeBody =
            #"{"object":"error","message":"temperature is controlled by reasoning_effort: \#(canary)","code":3051}"#
        let intError = LLMPolishingError.requestFailed(statusCode: 400, body: intCodeBody)
        let intFailure = try XCTUnwrap(PolishOutcomeClassifier.failure(for: intError, endpointURL: endpoint))
        XCTAssertEqual(
            intFailure.publicSummary,
            "The LLM polishing endpoint rejected the request (HTTP 400, code 3051)."
        )
        XCTAssertEqual(intError.publicLogDescription, "LLM request failed (HTTP 400, code 3051).")
        XCTAssertFalse(intFailure.publicSummary.contains(canary))
        XCTAssertFalse(intError.publicLogDescription.contains(canary))
        XCTAssertTrue(intFailure.message.contains(canary))

        // Top-level string codes, including boundary length (40 chars) and allowed punctuation.
        let maxLengthCode = String(repeating: "A", count: 35) + "0._-z"
        XCTAssertEqual(maxLengthCode.count, 40)
        for (status, body, expectedSummary, expectedLog) in [
            (
                401,
                #"{"object":"error","message":"Unauthorized","code":"1100"}"#,
                "The LLM polishing endpoint rejected the API key (HTTP 401, code 1100).",
                "LLM request failed (HTTP 401, code 1100)."
            ),
            (
                400,
                #"{"code":"\#(maxLengthCode)"}"#,
                "The LLM polishing endpoint rejected the request (HTTP 400, code \(maxLengthCode)).",
                "LLM request failed (HTTP 400, code \(maxLengthCode))."
            ),
            (
                429,
                #"{"error":{"message":"Quota exceeded","code":"rate_limit_exceeded"}}"#,
                "The LLM polishing endpoint is rate limiting or out of quota (HTTP 429, code rate_limit_exceeded).",
                "LLM request failed (HTTP 429, code rate_limit_exceeded)."
            ),
            (
                400,
                #"{"error":{"message":"Bad request","code":3051}}"#,
                "The LLM polishing endpoint rejected the request (HTTP 400, code 3051).",
                "LLM request failed (HTTP 400, code 3051)."
            ),
            (
                400,
                #"{"error":"bad_request","code":3051}"#,
                "The LLM polishing endpoint rejected the request (HTTP 400, code 3051).",
                "LLM request failed (HTTP 400, code 3051)."
            ),
        ] {
            let error = LLMPolishingError.requestFailed(statusCode: status, body: body)
            let failure = try XCTUnwrap(PolishOutcomeClassifier.failure(for: error, endpointURL: endpoint))
            XCTAssertEqual(failure.publicSummary, expectedSummary, body)
            XCTAssertEqual(error.publicLogDescription, expectedLog, body)
        }
    }

    func testRejectionPublicLogsRejectUnsafeProviderErrorCodes() throws {
        let endpoint = URL(string: "https://api.mistral.ai")!
        let overlong = String(repeating: "a", count: 41)
        let unsafeBodies = [
            #"{"code":true}"#,
            #"{"code":false}"#,
            #"{"error":{"code":true}}"#,
            #"{"code":3.14}"#,
            #"{"code":0.5}"#,
            #"{"error":{"code":3.14}}"#,
            #"{"code":{"nested":3051}}"#,
            #"{"code":[3051]}"#,
            #"{"code":null}"#,
            #"{"code":""}"#,
            #"{"code":"\#(overlong)"}"#,
            #"{"code":"private dictation: Project RedPanda"}"#,
            #"{"error":{"code":"Invalid input: Project RedPanda"}}"#,
            #"{"code":" 3051 "}"#,
            #"{"code":"3051\n"}"#,
            #"{"code":"bad\"code"}"#,
            #"{"code":"a:b"}"#,
            #"{"code":"a/b"}"#,
            "",
            "<html>400 Bad Request</html>",
        ]

        for body in unsafeBodies {
            let error = LLMPolishingError.requestFailed(statusCode: 400, body: body)
            let failure = try XCTUnwrap(PolishOutcomeClassifier.failure(for: error, endpointURL: endpoint))
            XCTAssertEqual(
                failure.publicSummary,
                "The LLM polishing endpoint rejected the request (HTTP 400).",
                "must reject unsafe code in body: \(body)"
            )
            XCTAssertEqual(
                error.publicLogDescription,
                "LLM request failed (HTTP 400).",
                "must reject unsafe code in body: \(body)"
            )
            XCTAssertFalse(failure.publicSummary.contains("RedPanda"), body)
            XCTAssertFalse(error.publicLogDescription.contains("RedPanda"), body)
        }
    }
}
