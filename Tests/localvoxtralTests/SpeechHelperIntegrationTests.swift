import Foundation
import XCTest

@testable import localvoxtral

/// Integration tests for the packaged MLX Swift speech helper
/// (`localvoxtral-speechd`): launch the xcodebuild-built binary from the app
/// bundle, drive real audio through the production realtime client, and prove
/// the append-only delta and parent-PID contracts against the real model.
///
/// Enablement (needs a Metal-capable Mac and a prior `package` run):
/// - env: SPEECHD_INTEGRATION_TEST_ENABLE=1, optional
///   SPEECHD_INTEGRATION_TEST_PATH / SPEECHD_INTEGRATION_TEST_MODEL
/// - marker file `.speechd-integration-enable.json` at the repo root, written
///   by `./scripts/remote-build.sh integration-speechd` because the SSH build
///   gate cannot pass per-command environment variables.
@MainActor
final class SpeechHelperIntegrationTests: XCTestCase {
    private static let enableEnv = "SPEECHD_INTEGRATION_TEST_ENABLE"
    private static let pathEnv = "SPEECHD_INTEGRATION_TEST_PATH"
    private static let modelEnv = "SPEECHD_INTEGRATION_TEST_MODEL"
    private static let markerFileName = ".speechd-integration-enable.json"
    private static let defaultHelperPath =
        "dist/localvoxtral.app/Contents/MacOS/localvoxtral-speechd"
    /// The same pinned managed model the app downloads and launches.
    private static let defaultModel = SpeechModelCatalog.defaultOption.repoID

    /// Dedicated integration-only port, intentionally outside the app's
    /// production speechd/polishd ports (8471/8472).
    private static let testPort: UInt16 = 18_471
    private static let readyTimeout: TimeInterval = 300

    private struct MarkerConfig: Decodable {
        let helperPath: String?
        let model: String?
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // localvoxtralTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private func helperConfiguration() throws -> (binary: URL, model: String) {
        let env = ProcessInfo.processInfo.environment
        var helperPath: String?
        var model: String?

        if env[Self.enableEnv] == "1" {
            helperPath = env[Self.pathEnv]
            model = env[Self.modelEnv]
        } else {
            let markerURL = repoRoot.appendingPathComponent(Self.markerFileName)
            guard FileManager.default.fileExists(atPath: markerURL.path) else {
                throw XCTSkip(
                    """
                    Speech-helper integration tests are disabled.
                    Enable with \(Self.enableEnv)=1 (optional \(Self.pathEnv), \
                    \(Self.modelEnv)) or run \
                    ./scripts/remote-build.sh integration-speechd from the dev box
                    (after a `package` run has built the helper).
                    """
                )
            }
            let marker = try JSONDecoder().decode(
                MarkerConfig.self,
                from: Data(contentsOf: markerURL)
            )
            helperPath = marker.helperPath
            model = marker.model
        }

        let resolvedPath = helperPath?.isEmpty == false ? helperPath! : Self.defaultHelperPath
        let binary = resolvedPath.hasPrefix("/")
            ? URL(fileURLWithPath: resolvedPath)
            : repoRoot.appendingPathComponent(resolvedPath)
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            XCTFail(
                """
                Packaged speech helper missing at \(binary.path).
                Build it first: ./scripts/remote-build.sh package
                """
            )
            throw XCTSkip("packaged speech helper missing")
        }

        return (binary, model?.isEmpty == false ? model! : Self.defaultModel)
    }

    private struct ModelProvisioningError: Error, CustomStringConvertible {
        let description: String
    }

    /// The helper deliberately never downloads weights. Provision the exact
    /// managed revision in the shared Hugging Face cache before launching it,
    /// using the same file set as BackendManager's progress-reporting download.
    /// Failures are failures rather than skips because this suite is explicitly
    /// enabled and a green skip would conceal broken first-run infrastructure.
    private func ensureModelCached(_ repoID: String) async throws {
        let cacheRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub")
        let repoDir = cacheRoot.appendingPathComponent(
            "models--" + repoID.replacingOccurrences(of: "/", with: "--")
        )
        let snapshotsDir = repoDir.appendingPathComponent("snapshots")
        let catalogOption = SpeechModelCatalog.option(forRepoID: repoID)
        let pinnedRevision = catalogOption?.revision
        let engine = catalogOption?.engine ?? .voxtral

        if let pinnedRevision {
            if Self.snapshotIsProvisioned(
                snapshotsDir.appendingPathComponent(pinnedRevision), engine: engine
            ) {
                return
            }
        } else if let revision = try? String(
            contentsOf: repoDir.appendingPathComponent("refs/main"),
            encoding: .utf8
        )
        .trimmingCharacters(in: .whitespacesAndNewlines),
            !revision.isEmpty,
            Self.snapshotIsProvisioned(
                snapshotsDir.appendingPathComponent(revision), engine: engine
            )
        {
            return
        }

        print("speechd integration: downloading \(repoID) into \(cacheRoot.path)")
        struct RepoInfo: Decodable {
            struct Sibling: Decodable { let rfilename: String }
            let sha: String
            let siblings: [Sibling]
        }
        let apiURL = URL(
            string:
                "https://huggingface.co/api/models/\(repoID)/revision/\(pinnedRevision ?? "main")"
        )!
        let (infoData, infoResponse) = try await URLSession.shared.data(from: apiURL)
        guard (infoResponse as? HTTPURLResponse)?.statusCode == 200 else {
            throw ModelProvisioningError(
                description: "HF API unreachable for \(repoID): \(infoResponse)"
            )
        }
        let info = try JSONDecoder().decode(RepoInfo.self, from: infoData)
        if let pinnedRevision, info.sha != pinnedRevision {
            throw ModelProvisioningError(
                description:
                    "HF resolved \(repoID)@\(pinnedRevision) to sha \(info.sha) — pin is not a commit"
            )
        }

        let patterns = [
            "config.json", "tekken.json", "tokenizer*.json",
            "model*.safetensors", "model.safetensors.index.json",
        ]
        let wanted = info.siblings.map(\.rfilename).filter { name in
            patterns.contains { fnmatch($0, name, 0) == 0 }
        }
        guard !wanted.isEmpty else {
            throw ModelProvisioningError(description: "HF listing for \(repoID) matched no files")
        }

        let snapshotDir = snapshotsDir.appendingPathComponent(info.sha)
        try FileManager.default.createDirectory(
            at: snapshotDir, withIntermediateDirectories: true
        )
        for name in wanted {
            let destination = snapshotDir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: destination.path) { continue }
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let source = URL(
                string: "https://huggingface.co/\(repoID)/resolve/\(info.sha)/\(name)"
            )!
            let (temporary, response) = try await URLSession.shared.download(from: source)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw ModelProvisioningError(description: "download failed for \(name): \(response)")
            }
            try SharedCacheFile.publish(temporary, at: destination)
        }

        if pinnedRevision == nil {
            let refsDir = repoDir.appendingPathComponent("refs")
            try FileManager.default.createDirectory(at: refsDir, withIntermediateDirectories: true)
            try Data("\(info.sha)\n".utf8).write(to: repoDir.appendingPathComponent("refs/main"))
        }
        try Data().write(to: snapshotDir.appendingPathComponent(Self.provisionedSentinel))
        print("speechd integration: model provisioned (\(wanted.count) files)")
    }

    static let provisionedSentinel = ".localvoxtral-provisioned"

    /// Nemotron checkpoints carry their vocabulary inside `config.json`; only the
    /// Voxtral loader needs the separate `tekken.json` tokenizer.
    static func snapshotIsProvisioned(
        _ snapshot: URL,
        engine: SpeechEngineKind = .voxtral
    ) -> Bool {
        let fileManager = FileManager.default
        var hasRequiredMetadata = fileManager.fileExists(
            atPath: snapshot.appendingPathComponent(provisionedSentinel).path
        )
            && fileManager.fileExists(atPath: snapshot.appendingPathComponent("config.json").path)
        if engine == .voxtral {
            hasRequiredMetadata = hasRequiredMetadata
                && fileManager.fileExists(atPath: snapshot.appendingPathComponent("tekken.json").path)
        }
        guard hasRequiredMetadata else { return false }
        if fileManager.fileExists(atPath: snapshot.appendingPathComponent("model.safetensors").path) {
            return true
        }
        guard fileManager.fileExists(
            atPath: snapshot.appendingPathComponent("model.safetensors.index.json").path
        ) else { return false }
        let names = (try? fileManager.contentsOfDirectory(atPath: snapshot.path)) ?? []
        return names.contains { fnmatch("model-*-of-*.safetensors", $0, 0) == 0 }
    }

    func testSnapshotProvisioningSentinelAcceptsShardedCheckpoint() throws {
        let snapshot = FileManager.default.temporaryDirectory
            .appendingPathComponent("speechd-sharded-snapshot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: snapshot) }
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        for name in [
            Self.provisionedSentinel,
            "config.json",
            "tekken.json",
            "model.safetensors.index.json",
            "model-00001-of-00002.safetensors",
            "model-00002-of-00002.safetensors",
        ] {
            try Data().write(to: snapshot.appendingPathComponent(name))
        }

        XCTAssertTrue(Self.snapshotIsProvisioned(snapshot))
    }

    func testSnapshotProvisioningSentinelRejectsIndexWithoutShard() throws {
        let snapshot = FileManager.default.temporaryDirectory
            .appendingPathComponent("speechd-incomplete-snapshot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: snapshot) }
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        for name in [
            Self.provisionedSentinel,
            "config.json",
            "tekken.json",
            "model.safetensors.index.json",
        ] {
            try Data().write(to: snapshot.appendingPathComponent(name))
        }

        XCTAssertFalse(Self.snapshotIsProvisioned(snapshot))
    }

    func testSnapshotProvisioningSentinelDoesNotDemandVoxtralsTokenizerFromNemotron() throws {
        let snapshot = FileManager.default.temporaryDirectory
            .appendingPathComponent("speechd-nemotron-snapshot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: snapshot) }
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        for name in [Self.provisionedSentinel, "config.json", "model.safetensors"] {
            try Data().write(to: snapshot.appendingPathComponent(name))
        }

        XCTAssertTrue(Self.snapshotIsProvisioned(snapshot, engine: .nemotron))
        XCTAssertFalse(Self.snapshotIsProvisioned(snapshot, engine: .voxtral))
    }

    private func launchHelper(
        binary: URL,
        model: String,
        extraArguments: [String] = []
    ) async throws -> (process: Process, stderrLog: LineLog) {
        let process = Process()
        process.executableURL = binary
        var arguments = [
            "--model", model,
            "--port", "\(Self.testPort)",
        ]
        if let revision = SpeechModelCatalog.option(forRepoID: model)?.revision {
            arguments.append(contentsOf: ["--model-revision", revision])
        }
        process.arguments = arguments + extraArguments

        let stderr = Pipe()
        process.standardError = stderr
        let readyOrExited = expectation(description: "speech helper ready or exited")
        readyOrExited.assertForOverFulfill = false
        let ready = LockedFlag()
        let stderrLog = LineLog()
        let readyLine = "ready on 127.0.0.1:\(Self.testPort)"
        let reader = PipeLineReader(fileHandle: stderr.fileHandleForReading) { line in
            stderrLog.append(line)
            // Timings only, no transcript: the load-time warm-up (LVX-111) and each
            // utterance's slowest step.
            if line.hasPrefix("speechd: warm-up") || line.contains("utterance ended by") {
                print("speechd integration: helper: \(line)")
            }
            if line.contains(readyLine), ready.set() {
                readyOrExited.fulfill()
            }
        }
        process.terminationHandler = { _ in readyOrExited.fulfill() }

        try process.run()
        reader.start()
        addTeardownBlock {
            await Self.reap(process)
        }

        await fulfillment(of: [readyOrExited], timeout: Self.readyTimeout)
        guard ready.value else {
            let status = process.isRunning
                ? "still running, no ready line after \(Int(Self.readyTimeout))s"
                : "exited with status \(process.terminationStatus)"
            XCTFail(
                """
                Speech helper failed to become ready (\(status)). stderr tail:
                \(stderrLog.tail(30))
                """
            )
            throw XCTSkip("speech helper did not become ready")
        }
        return (process, stderrLog)
    }

    private static func reap(_ process: Process) async {
        if process.isRunning {
            process.terminate()
        }
        let reaped = XCTestExpectation(description: "speech helper exited after SIGTERM")
        DispatchQueue.global().async {
            process.waitUntilExit()
            reaped.fulfill()
        }
        _ = await XCTWaiter.fulfillment(of: [reaped], timeout: 10)
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }

    func testRealAudioMeetsAccuracyAndAppendOnlyDeltaContract() async throws {
        let (binary, model) = try helperConfiguration()
        try await ensureModelCached(model)
        let (process, stderrLog) = try await launchHelper(binary: binary, model: model)
        // A model that takes a language (Nemotron Unified) gets the phrase's,
        // as a session with the user's choice would; the others get none.
        let language = SpeechModelCatalog.option(forRepoID: model)?.capabilities.sessionLanguage(for: "en")

        let healthURL = URL(string: "http://127.0.0.1:\(Self.testPort)/health")!
        let (_, healthResponse) = try await URLSession.shared.data(from: healthURL)
        XCTAssertEqual((healthResponse as? HTTPURLResponse)?.statusCode, 200)

        // Identical phrase, TTS fixture format, chunk size, and scoring method
        // to RealtimeAPIVLLMIntegrationTests' tier-1 quality assertion.
        let expected = [
            "hello from localvoxtral realtime test.",
            "this is a longer synthetic audio passage for integration testing.",
            "we are verifying that the vllm realtime server performs generation and returns transcript text.",
            "the websocket client sends pcm sixteen audio at sixteen kilohertz in sequential chunks.",
            "if this transcript is non empty, end to end processing is confirmed.",
        ].joined(separator: " ")
        let pcm16 = try IntegrationTestSupport.makeSpokenPCM16Data(phrase: expected)
        XCTAssertGreaterThan(pcm16.count, 100_000)
        let chunks = IntegrationTestSupport.splitPCM16IntoChunks(pcm16, chunkSizeBytes: 3_200)

        let client = RealtimeAPIWebSocketClient()
        let transcript = TranscriptCapture()
        let connected = expectation(description: "connected")
        let sessionReady = expectation(description: "session ready")
        let finalTranscript = expectation(description: "final transcript")
        finalTranscript.assertForOverFulfill = false
        let transcriptionFinalized = expectation(description: "transcription finalized")
        transcriptionFinalized.assertForOverFulfill = false
        let disconnected = expectation(description: "disconnected")
        let realtimeError = expectation(description: "realtime error")
        realtimeError.isInverted = true

        client.setEventHandler { event, _ in
            switch event {
            case .connected:
                connected.fulfill()
                for chunk in chunks {
                    client.sendAudioChunk(chunk)
                }
                client.sendCommit(final: false)
                client.sendCommit(final: true)
            case .status(let message):
                if message.localizedCaseInsensitiveContains("session ready") {
                    sessionReady.fulfill()
                }
            case .partialTranscript(let delta):
                transcript.append(delta: delta)
            case .finalTranscript(let text):
                transcript.append(doneText: text)
                finalTranscript.fulfill()
            case .transcriptionFinalized:
                transcriptionFinalized.fulfill()
            case .error, .transcriptionStopped:
                realtimeError.fulfill()
            case .disconnected:
                disconnected.fulfill()
            case .sessionRolledOver, .serverStallEnded:
                break
            }
        }

        let configuration = RealtimeSessionConfiguration(
            endpoint: URL(string: "ws://127.0.0.1:\(Self.testPort)/v1/realtime")!,
            apiKey: "",
            model: model,
            language: language
        )
        try client.connect(configuration: configuration)
        await fulfillment(
            of: [connected, sessionReady, finalTranscript, transcriptionFinalized],
            timeout: 180
        )

        client.disconnect()
        await fulfillment(of: [disconnected], timeout: 5)
        await fulfillment(of: [realtimeError], timeout: 0.2)

        let snapshot = transcript.snapshot()
        let doneText = try XCTUnwrap(snapshot.doneTexts.only)
        var accumulated = ""
        for delta in snapshot.deltas {
            XCTAssertFalse(
                delta.contains("\u{FFFD}"),
                "A provisional split UTF-8 replacement character escaped onto the wire"
            )
            accumulated += delta
            XCTAssertTrue(
                doneText.hasPrefix(accumulated),
                "Delta stream requires un-typing: \(accumulated.debugDescription) is not a done-text prefix"
            )
        }
        XCTAssertFalse(snapshot.deltas.isEmpty, "Real ASR emitted no transcript deltas")
        XCTAssertEqual(
            accumulated,
            doneText,
            "Concatenating every transcript.delta must exactly equal transcript.done"
        )

        let accuracy = IntegrationTestSupport.wordAccuracy(expected: expected, actual: doneText)
        print(
            "speechd integration: word accuracy \(String(format: "%.3f", accuracy)); "
                + "transcript: \(doneText)"
        )
        XCTAssertGreaterThanOrEqual(
            accuracy,
            0.55,
            "Expected synthetic-audio transcript accuracy >= 0.55. Transcript: \(doneText)"
        )
        if let language {
            // The session.update language reached the session as its prompt:
            // "en" is index 0 in Nemotron's prompt dictionary.
            XCTAssertTrue(
                stderrLog.tail(200).contains("speechd: nemotron session language \(language) prompt 0"),
                "speechd must open the session on the en prompt: \(stderrLog.tail(30))"
            )
        }
        XCTAssertTrue(process.isRunning)
        process.terminate()
    }

    /// LVX-113: Nemotron Unified streamed 0 tokens on this two-second eval phrase, with
    /// the `auto` prompt at speechd's 70/2/2 layout (NeMo does the same), and the final
    /// came back empty. speechd now decodes such an utterance again offline.
    func testShortPhraseTheStreamMissesStillGetsAFinal() async throws {
        let (binary, model) = try helperConfiguration()
        try await ensureModelCached(model)
        let (process, stderrLog) = try await launchHelper(binary: binary, model: model)

        // The eval's exact audio: case i-en-posix-pipe, `say -v Samantha`.
        let pcm16 = try IntegrationTestSupport.makeSpokenPCM16Data(
            phrase: "posix pipe read wraps the raw descriptor", voice: "Samantha"
        )
        let chunks = IntegrationTestSupport.splitPCM16IntoChunks(pcm16, chunkSizeBytes: 3_200)

        let client = RealtimeAPIWebSocketClient()
        let transcript = TranscriptCapture()
        let finalTranscript = expectation(description: "final transcript")
        finalTranscript.assertForOverFulfill = false
        let disconnected = expectation(description: "disconnected")
        client.setEventHandler { event, _ in
            switch event {
            case .connected:
                for chunk in chunks {
                    client.sendAudioChunk(chunk)
                }
                client.sendCommit(final: true)
            case .partialTranscript(let delta):
                transcript.append(delta: delta)
            case .finalTranscript(let text):
                transcript.append(doneText: text)
                finalTranscript.fulfill()
            case .disconnected:
                disconnected.fulfill()
            default:
                break
            }
        }
        try client.connect(configuration: RealtimeSessionConfiguration(
            endpoint: URL(string: "ws://127.0.0.1:\(Self.testPort)/v1/realtime")!,
            apiKey: "",
            model: model
        ))
        await fulfillment(of: [finalTranscript], timeout: 120)
        client.disconnect()
        await fulfillment(of: [disconnected], timeout: 5)

        let snapshot = transcript.snapshot()
        let doneText = try XCTUnwrap(snapshot.doneTexts.only)
        print("speechd integration: short phrase word count \(doneText.split(separator: " ").count)")
        XCTAssertFalse(
            doneText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "Empty final on two seconds of speech. Helper log tail:\n\(stderrLog.tail(10))"
        )
        XCTAssertEqual(snapshot.deltas.joined(), doneText)
        XCTAssertTrue(process.isRunning)
        process.terminate()
    }

    /// #314: the engine stops decoding once an utterance reaches its token cap and returns
    /// nothing from every later step. Before the fix the helper never noticed, so a long
    /// dictation simply stopped producing text with no error anywhere. A short limit here
    /// stands in for the real one: the stop must arrive as exactly one realtime error event
    /// naming the limit, and as one line in the helper's log.
    func testUtteranceLimitStopIsReportedOnceInsteadOfSilently() async throws {
        let (binary, model) = try helperConfiguration()
        try await ensureModelCached(model)
        let limitSeconds = 3
        let (process, stderrLog) = try await launchHelper(
            binary: binary,
            model: model,
            extraArguments: ["--max-utterance-seconds", "\(limitSeconds)"]
        )

        // The cap must cross while audio is still streaming (a crossing at the commit is
        // `testLimitCrossedByTheCommitRemainderIsReported`), so the speech has to outlast
        // the budget with room to spare. Voxtral's
        // cap is the widest: ceil(limit x 12.5) + 64 finish-padding tokens, with decoded
        // tokens trailing the audio by up to the 30-token maximum transcription delay.
        // Nemotron caps on the audio itself, so it stops at the limit — well inside this.
        let maxDecodedTokens = Int((Double(limitSeconds) * 12.5).rounded(.up)) + 64
        let secondsToCrossCap = Double(maxDecodedTokens + 30) / 12.5
        let phrase = [
            "this is a longer synthetic audio passage for integration testing.",
            "we are verifying that the realtime server reports when an utterance reaches its limit.",
            "the websocket client sends pcm sixteen audio at sixteen kilohertz in sequential chunks.",
            "every chunk after the limit must stay quiet instead of repeating the same report.",
        ].joined(separator: " ")
        let pcm16 = try IntegrationTestSupport.makeSpokenPCM16Data(phrase: phrase)
        let spokenSeconds = Double(pcm16.count) / 32_000
        XCTAssertGreaterThan(
            spokenSeconds,
            secondsToCrossCap + 3,
            "the TTS audio is too short to cross the cap while streaming"
        )
        let chunks = IntegrationTestSupport.splitPCM16IntoChunks(pcm16, chunkSizeBytes: 3_200)

        let client = RealtimeAPIWebSocketClient()
        let transcript = TranscriptCapture()
        let stops = TranscriptCapture()
        let errors = TranscriptCapture()
        let connected = expectation(description: "connected")
        let finalTranscript = expectation(description: "final transcript")
        finalTranscript.assertForOverFulfill = false
        let disconnected = expectation(description: "disconnected")

        client.setEventHandler { event, _ in
            switch event {
            case .connected:
                connected.fulfill()
                for chunk in chunks {
                    client.sendAudioChunk(chunk)
                }
                client.sendCommit(final: true)
            case .partialTranscript(let delta):
                transcript.append(delta: delta)
            case .finalTranscript(let text):
                transcript.append(doneText: text)
                finalTranscript.fulfill()
            case .transcriptionStopped(let message):
                stops.append(delta: message)
            case .error(let message):
                errors.append(delta: message)
            case .disconnected:
                disconnected.fulfill()
            case .status, .transcriptionFinalized, .sessionRolledOver, .serverStallEnded:
                break
            }
        }

        try client.connect(configuration: RealtimeSessionConfiguration(
            endpoint: URL(string: "ws://127.0.0.1:\(Self.testPort)/v1/realtime")!,
            apiKey: "",
            model: model
        ))
        await fulfillment(of: [connected, finalTranscript], timeout: 180)
        client.disconnect()
        await fulfillment(of: [disconnected], timeout: 5)

        XCTAssertEqual(
            stops.snapshot().deltas,
            ["\(limitSeconds)-second limit reached; start again."],
            "the limit stop must reach the client exactly once, as a transcription stop"
        )
        XCTAssertEqual(errors.snapshot().deltas, [], "no generic realtime error")
        let logTail = stderrLog.tail(50)
        XCTAssertTrue(
            logTail.contains("utterance reached the \(limitSeconds)s limit"),
            "the limit stop must be logged by the helper: \(logTail)"
        )
        // The transcript still ends cleanly with what was decoded before the stop.
        let doneText = try XCTUnwrap(transcript.snapshot().doneTexts.only)
        print(
            "speechd limit test: \(String(format: "%.1f", spokenSeconds))s spoken, "
                + "transcript: \(doneText)"
        )
        XCTAssertTrue(process.isRunning)
        process.terminate()
    }

    /// The limit can be crossed by the last sub-step fragment of audio, which the helper
    /// only feeds to the engine on the final commit. 3.05 s under a 3 s limit does exactly
    /// that at the default 100 ms step: thirty full steps fill the limit and the 50 ms
    /// remainder arrives with the commit. Nemotron caps the audio it accepts, so it drops
    /// that remainder and must say so; Voxtral caps decoded tokens, which 3 s of speech
    /// never reaches, so it must stay quiet.
    func testLimitCrossedByTheCommitRemainderIsReported() async throws {
        let (binary, model) = try helperConfiguration()
        try await ensureModelCached(model)
        let engine = SpeechModelCatalog.option(forRepoID: model)?.engine ?? .voxtral
        let limitSeconds = 3
        let (process, stderrLog) = try await launchHelper(
            binary: binary,
            model: model,
            extraArguments: ["--max-utterance-seconds", "\(limitSeconds)"]
        )

        let spoken = try IntegrationTestSupport.makeSpokenPCM16Data(
            phrase: "this passage runs a little past the limit, so its last fragment "
                + "arrives with the final commit instead of with a streaming step."
        )
        let byteCount = (limitSeconds * 16_000 + 800) * 2
        XCTAssertGreaterThanOrEqual(spoken.count, byteCount, "the TTS audio is too short")
        let chunks = IntegrationTestSupport.splitPCM16IntoChunks(
            Data(spoken.prefix(byteCount)), chunkSizeBytes: 3_200
        )

        let client = RealtimeAPIWebSocketClient()
        let stops = TranscriptCapture()
        let connected = expectation(description: "connected")
        let finalTranscript = expectation(description: "final transcript")
        finalTranscript.assertForOverFulfill = false
        let disconnected = expectation(description: "disconnected")

        client.setEventHandler { event, _ in
            switch event {
            case .connected:
                connected.fulfill()
                for chunk in chunks {
                    client.sendAudioChunk(chunk)
                }
                client.sendCommit(final: true)
            case .finalTranscript:
                finalTranscript.fulfill()
            case .transcriptionStopped(let message):
                stops.append(delta: message)
            case .disconnected:
                disconnected.fulfill()
            case .partialTranscript, .error, .status, .transcriptionFinalized, .sessionRolledOver, .serverStallEnded:
                break
            }
        }

        try client.connect(configuration: RealtimeSessionConfiguration(
            endpoint: URL(string: "ws://127.0.0.1:\(Self.testPort)/v1/realtime")!,
            apiKey: "",
            model: model
        ))
        await fulfillment(of: [connected, finalTranscript], timeout: 120)
        client.disconnect()
        await fulfillment(of: [disconnected], timeout: 5)

        switch engine {
        case .nemotron, .cohere:
            XCTAssertEqual(
                stops.snapshot().deltas,
                ["\(limitSeconds)-second limit reached; start again."],
                "audio dropped at the commit must be reported, once"
            )
            XCTAssertTrue(
                stderrLog.tail(50).contains("utterance reached the \(limitSeconds)s limit"),
                "the helper must log the stop: \(stderrLog.tail(50))"
            )
        case .voxtral:
            XCTAssertEqual(stops.snapshot().deltas, [], "3 s of speech is under Voxtral's token cap")
        }
        print("speechd commit-remainder test (\(engine)): stops \(stops.snapshot().deltas)")
        XCTAssertTrue(process.isRunning)
        process.terminate()
    }

    /// The real helper's /health names the pid the supervisor launched, so
    /// the owner check (#1760) accepts it and the backend runs.
    func testSupervisorAcceptsTheHelpersOwnReadiness() async throws {
        let (binary, model) = try helperConfiguration()
        try await ensureModelCached(model)

        var arguments = ["--model", model, "--port", "\(Self.testPort)"]
        if let revision = SpeechModelCatalog.option(forRepoID: model)?.revision {
            arguments.append(contentsOf: ["--model-revision", revision])
        }
        let supervisor = BackendProcessSupervisor(
            configuration: BackendProcessConfiguration(
                name: "speechd-integration",
                executableURL: binary,
                arguments: arguments,
                environment: ProcessInfo.processInfo.environment,
                readinessURL: URL(string: "http://127.0.0.1:\(Self.testPort)/health")!,
                readinessTimeout: .seconds(Int64(Self.readyTimeout)),
                maxConsecutiveRestartFailures: 1,
                readinessReportsOwnerPID: true
            )
        )
        let updates = supervisor.stateUpdates
        await supervisor.start()

        var settled: BackendProcessSupervisor.State?
        for await state in updates {
            switch state {
            case .running, .failed, .stopped:
                settled = state
            default:
                continue
            }
            break
        }
        await supervisor.stop()
        XCTAssertEqual(settled, .running, "recent output: \(supervisor.recentOutput.suffix(20))")
    }

    func testHelperExitsWhenParentPIDDies() async throws {
        let (binary, model) = try helperConfiguration()
        try await ensureModelCached(model)

        let decoyParent = Process()
        decoyParent.executableURL = URL(fileURLWithPath: "/bin/cat")
        decoyParent.standardInput = Pipe()
        try decoyParent.run()
        addTeardownBlock {
            if decoyParent.isRunning {
                decoyParent.terminate()
            }
        }

        let (helper, _) = try await launchHelper(
            binary: binary,
            model: model,
            extraArguments: ["--parent-pid", "\(decoyParent.processIdentifier)"]
        )
        let helperExited = expectation(description: "speech helper exited after parent death")
        helper.terminationHandler = { _ in helperExited.fulfill() }

        decoyParent.terminate()
        await fulfillment(of: [helperExited], timeout: 30)
        XCTAssertFalse(helper.isRunning)
    }
}

private final class TranscriptCapture: @unchecked Sendable {
    struct Snapshot {
        let deltas: [String]
        let doneTexts: [String]
    }

    private let lock = NSLock()
    private var deltas: [String] = []
    private var doneTexts: [String] = []

    func append(delta: String) {
        lock.lock()
        deltas.append(delta)
        lock.unlock()
    }

    func append(doneText: String) {
        lock.lock()
        doneTexts.append(doneText)
        lock.unlock()
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(deltas: deltas, doneTexts: doneTexts)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !storage else { return false }
        storage = true
        return true
    }
}

private final class LineLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    func tail(_ count: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        return lines.suffix(count).joined(separator: "\n")
    }
}

private extension Array {
    var only: Element? { count == 1 ? self[0] : nil }
}
