import Foundation
import MLX
import MLXAudioSTT
import Network
import os
import SpeechEngineText
import Synchronization

/// Loopback OpenAI-Realtime + `/v1/audio/transcriptions` ASR server.
/// Serves `GET /health` (supervisor readiness probe), `POST /v1/audio/transcriptions`
/// (offline whole-utterance transcription for `.cohere` on the shared serial MLX queue),
/// and WebSocket `/v1/realtime` on the same port.
///
/// All model/session access is confined to one serial queue (`inferenceQueue`) — MLX
/// inference is not concurrency-safe, and dictation uses one request at a time anyway.
public final class RealtimeSpeechServer: @unchecked Sendable {
    private let engine: SpeechASREngine
    private let engineKind: SpeechASREngineKind
    private let transcriptionDelayMs: Int?
    private let stepMilliseconds: Int
    private let utteranceLimit: UtteranceLimit
    private let listener: NWListener
    private let netQueue = DispatchQueue(label: "localvoxtral.speechd.net")
    private let inferenceQueue = DispatchQueue(label: "localvoxtral.speechd.inference")

    public var onListenerFailure: (@Sendable (Error) -> Void)?

    public static func load(
        modelID: String?,
        modelRevision: String?,
        modelDirectory: String?,
        engine: SpeechASREngineKind? = nil,
        port: UInt16,
        transcriptionDelayMs: Int?,
        transcriptMode: SpeechTranscriptMode? = nil,
        trailingSilenceMilliseconds: Int? = nil,
        wordNudgeWindow: Int? = nil,
        wordNudgeThreshold: Float? = nil,
        cacheLimitMB: Int,
        stepMilliseconds: Int = 80,
        utteranceLimit: UtteranceLimit = UtteranceLimit()
    ) async throws -> RealtimeSpeechServer {
        Memory.cacheLimit = cacheLimitMB * 1024 * 1024
        let resolvedKind = SpeechASREngineKind.resolve(
            named: engine, modelID: modelID, modelDirectory: modelDirectory
        )
        let loaded = try await SpeechModelLoader.load(
            modelID: modelID,
            modelRevision: modelRevision,
            modelDirectory: modelDirectory,
            engine: resolvedKind,
            transcriptMode: transcriptMode,
            trailingSilenceMilliseconds: trailingSilenceMilliseconds,
            wordNudgeWindow: wordNudgeWindow,
            wordNudgeThreshold: wordNudgeThreshold,
            lockWeights: true
        )
        let started = ContinuousClock.now
        let steps = EngineWarmUp.run(
            loaded,
            transcriptionDelayMs: transcriptionDelayMs,
            stepSamples: stepMilliseconds * 16,
            utteranceLimit: utteranceLimit
        )
        if steps > 0 {
            Memory.clearCache()
            FileHandle.standardError.write(Data(
                "speechd: warm-up \(steps) steps in \(ContinuousClock.now - started)\n".utf8))
        }
        return try RealtimeSpeechServer(
            engine: loaded,
            engineKind: resolvedKind,
            port: port,
            transcriptionDelayMs: transcriptionDelayMs,
            stepMilliseconds: stepMilliseconds,
            utteranceLimit: utteranceLimit
        )
    }

    public enum ServerError: Error { case noModelSpecified }

    init(
        engine: SpeechASREngine,
        engineKind: SpeechASREngineKind = .voxtral,
        port: UInt16,
        transcriptionDelayMs: Int?,
        stepMilliseconds: Int,
        utteranceLimit: UtteranceLimit
    ) throws {
        self.engine = engine
        self.engineKind = engineKind
        self.transcriptionDelayMs = transcriptionDelayMs
        self.stepMilliseconds = stepMilliseconds
        self.utteranceLimit = utteranceLimit
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: port) ?? .any
        )
        self.listener = try NWListener(using: parameters)
    }

    public var boundPort: UInt16 { listener.port?.rawValue ?? 0 }

    public func start() async throws {
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        let resumeOnce = ResumeOnce()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    resumeOnce.run { cont.resume() }
                case .failed(let error), .waiting(let error):
                    let wasPreReady = resumeOnce.run { cont.resume(throwing: error) }
                    self?.listener.cancel()
                    if !wasPreReady { self?.onListenerFailure?(error) }
                case .cancelled:
                    resumeOnce.run { cont.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            listener.start(queue: netQueue)
        }
    }

    private final class ResumeOnce: Sendable {
        private let resumed = Mutex(false)
        @discardableResult
        func run(_ body: () -> Void) -> Bool {
            let first = resumed.withLock { v in let p = v; v = true; return !p }
            if first { body() }
            return first
        }
    }

    public func stop() { listener.cancel() }

    // MARK: - Per-connection state

    private final class Connection: @unchecked Sendable {
        var phase: Phase = .http
        var buffer = Data()
        var session: SpeechASRStreamingSession?
        var terms = SessionTerms.empty
        var language: String?
        let feed: CoalescingStepFeed
        var deltas = TranscriptDeltaEmitter()
        var stopReporter = UtteranceStopReporter()
        var stepStats = UtteranceStepStats()
        enum Phase {
            case http
            case httpBody(head: HTTPRequestHead, expectedBytes: Int)
            case httpDone
            case webSocket
        }

        init(stepMilliseconds: Int) {
            self.feed = CoalescingStepFeed(minimumMilliseconds: stepMilliseconds)
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: netQueue)
        receive(connection, Connection(stepMilliseconds: stepMilliseconds))
    }

    private func receive(_ connection: NWConnection, _ ctx: Connection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) {
            [weak self] data, _, isComplete, error in
            guard let self else { ctx.feed.close(); connection.cancel(); return }
            if let data, !data.isEmpty {
                ctx.buffer.append(data)
                do {
                    try self.drain(connection, ctx)
                } catch {
                    self.close(connection, ctx)
                    return
                }
            }
            guard !ctx.feed.isClosed else { return }
            if case .httpDone = ctx.phase { return }
            if error != nil || isComplete { self.close(connection, ctx); return }
            self.receive(connection, ctx)
        }
    }

    private func close(_ connection: NWConnection, _ ctx: Connection, sendingCloseFrame: Bool = false) {
        guard !ctx.feed.isClosed else { return }
        ctx.feed.close()
        if sendingCloseFrame {
            rawSend(connection, WebSocketFrameCodec.close(), thenClose: true)
        } else {
            connection.cancel()
        }
        guard case .webSocket = ctx.phase else { return }
        inferenceQueue.async {
            Self.logStepStats(ctx, ending: "close")
            ctx.session = nil
            ctx.stopReporter.reset()
            Memory.clearCache()
        }
    }

    private func drain(_ connection: NWConnection, _ ctx: Connection) throws {
        if case .http = ctx.phase {
            guard let (head, headerBytes) = WebSocketHandshake.parseRequestHead(ctx.buffer) else {
                return
            }
            ctx.buffer.removeFirst(headerBytes)

            if head.isWebSocketUpgrade, let key = head.header("sec-websocket-key") {
                self.rawSend(connection, WebSocketHandshake.upgradeResponse(secWebSocketKey: key))
                ctx.phase = .webSocket
                self.sendServer(connection, .sessionCreated)
            } else if Self.isOfflineTranscriptionPath(head.path) {
                guard head.method.uppercased() == "POST" else {
                    ctx.phase = .httpDone
                    self.rawSend(
                        connection,
                        WebSocketHandshake.httpResponse(
                            status: "405 Method Not Allowed",
                            json: HTTPMultipartTranscription.errorJSON("use POST for \(HTTPMultipartTranscription.endpointPath)")
                        ),
                        thenClose: true
                    )
                    return
                }
                guard let lenStr = head.header("content-length"),
                      let expected = Int(lenStr.trimmingCharacters(in: .whitespaces)),
                      expected > 0
                else {
                    ctx.phase = .httpDone
                    self.rawSend(
                        connection,
                        WebSocketHandshake.httpResponse(
                            status: "400 Bad Request",
                            json: HTTPMultipartTranscription.errorJSON("missing or invalid Content-Length")
                        ),
                        thenClose: true
                    )
                    return
                }
                guard expected <= HTTPMultipartTranscription.maxRequestBodyBytes else {
                    ctx.phase = .httpDone
                    self.rawSend(
                        connection,
                        WebSocketHandshake.httpResponse(
                            status: "413 Payload Too Large",
                            json: HTTPMultipartTranscription.errorJSON("request body exceeds \(HTTPMultipartTranscription.maxRequestBodyBytes) bytes")
                        ),
                        thenClose: true
                    )
                    return
                }
                if head.header("expect")?.lowercased().contains("100-continue") == true {
                    self.rawSend(connection, Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                }
                ctx.phase = .httpBody(head: head, expectedBytes: expected)
            } else {
                // Plain HTTP: readiness probe (`/health`). Include pid and engine kind.
                ctx.phase = .httpDone
                let json = #"{"engine":"\#(engineKind.rawValue)","pid":\#(ProcessInfo.processInfo.processIdentifier),"status":"ok"}"#
                self.rawSend(
                    connection,
                    WebSocketHandshake.httpResponse(status: "200 OK", json: json),
                    thenClose: true
                )
                return
            }
        }

        if case .httpBody(let head, let expectedBytes) = ctx.phase {
            guard ctx.buffer.count >= expectedBytes else { return }
            let body = Data(ctx.buffer.prefix(expectedBytes))
            ctx.buffer.removeAll(keepingCapacity: false)
            ctx.phase = .httpDone
            handleOfflineTranscription(head: head, body: body, connection: connection)
            return
        }

        while case .webSocket = ctx.phase, !ctx.feed.isClosed {
            let result = try WebSocketFrameCodec.decode(ctx.buffer)
            guard case .frame(let frame, let consumed) = result else { break }
            ctx.buffer.removeFirst(consumed)
            try self.handle(frame, connection, ctx)
        }
    }

    private static func isOfflineTranscriptionPath(_ path: String) -> Bool {
        path == HTTPMultipartTranscription.endpointPath
            || path.hasPrefix("\(HTTPMultipartTranscription.endpointPath)?")
    }

    /// Parse a `POST /v1/audio/transcriptions` request and execute it on the
    /// shared serial `inferenceQueue` so MLX never races concurrent WebSocket steps.
    private func handleOfflineTranscription(
        head: HTTPRequestHead,
        body: Data,
        connection: NWConnection
    ) {
        guard let offlineEngine = engine as? SpeechOfflineASREngine else {
            rawSend(
                connection,
                WebSocketHandshake.httpResponse(
                    status: "501 Not Implemented",
                    json: HTTPMultipartTranscription.errorJSON(
                        "engine '\(engineKind.rawValue)' does not support \(HTTPMultipartTranscription.endpointPath)"
                    )
                ),
                thenClose: true
            )
            return
        }

        let request: SpeechOfflineTranscriptionRequest
        do {
            request = try HTTPMultipartTranscription.parse(
                contentType: head.header("content-type"),
                body: body
            )
        } catch {
            rawSend(
                connection,
                WebSocketHandshake.httpResponse(
                    status: "400 Bad Request",
                    json: HTTPMultipartTranscription.errorJSON("\(error)")
                ),
                thenClose: true
            )
            return
        }

        inferenceQueue.async { [weak self] in
            guard let self else { connection.cancel(); return }
            let started = ContinuousClock.now
            do {
                let result = try offlineEngine.transcribeOffline(request)
                let elapsed = ContinuousClock.now - started
                let durS = Double(request.samples.count) / Double(max(1, request.sampleRate))
                // Privacy invariant: log numeric stats only, NEVER transcript text or terms.
                FileHandle.standardError.write(Data(
                    String(
                        format: "speechd: offline /v1/audio/transcriptions audio=%.2fs mode=%@ lang=%@ terms=%d segments=%d elapsed=%@\n",
                        durS,
                        request.transcriptMode?.rawValue ?? "default",
                        result.language ?? "auto",
                        request.contextTerms.count,
                        result.segments.count,
                        "\(elapsed)"
                    ).utf8
                ))
                let json = HTTPMultipartTranscription.responseJSON(for: result)
                self.rawSend(
                    connection,
                    WebSocketHandshake.httpResponse(status: "200 OK", json: json),
                    thenClose: true
                )
            } catch {
                Memory.clearCache()
                FileHandle.standardError.write(Data("speechd: offline transcription error: \(error)\n".utf8))
                self.rawSend(
                    connection,
                    WebSocketHandshake.httpResponse(
                        status: "500 Internal Server Error",
                        json: HTTPMultipartTranscription.errorJSON("\(error)")
                    ),
                    thenClose: true
                )
            }
        }
    }

    private func handle(_ frame: WebSocketFrame, _ connection: NWConnection, _ ctx: Connection) throws {
        switch frame.opcode {
        case .ping:
            rawSend(connection, WebSocketFrameCodec.pong(frame.payload))
        case .close:
            close(connection, ctx, sendingCloseFrame: true)
        case .pong, .continuation:
            break
        case .text, .binary:
            let message: RealtimeClientMessage
            do {
                message = try RealtimeClientMessage.parse(frame.payload)
            } catch {
                sendServer(connection, .error(message: "malformed message: \(error)"))
                return
            }
            dispatch(message, connection, ctx)
        }
    }

    // MARK: - Inference (serial queue)

    private func dispatch(_ message: RealtimeClientMessage, _ connection: NWConnection, _ ctx: Connection) {
        if case .audioAppend(let base64) = message {
            guard let samples = PCM16.decode(base64: base64) else {
                sendServer(connection, .error(message: "Invalid PCM16 payload"))
                return
            }
            ctx.feed.audioQueued()
            inferenceQueue.async { [weak self] in
                guard let self, let batch = ctx.feed.receive(samples) else { return }
                let session = self.ensureSession(ctx)
                let stepTime = ContinuousClock().measure { session.step(batch) }
                let delta = ctx.deltas.emit(fullText: session.text)
                if !delta.isEmpty { self.sendServer(connection, .transcriptDelta(delta)) }
                Self.recordStep(ctx, stepTime, batch, producedText: !delta.isEmpty)
                self.reportEarlyStopIfNeeded(session, connection, ctx)
            }
            return
        }
        inferenceQueue.async { [weak self] in
            guard let self else { return }
            switch message {
            case .sessionUpdate(let terms, let language):
                if let language { ctx.language = language }
                if let terms {
                    ctx.terms = terms
                    FileHandle.standardError.write(Data(
                        "speechd: session.update carries \(terms.terms.count) context_bias terms\n".utf8))
                }
                self.sendServer(connection, .sessionUpdated)
            case .audioAppend:
                break
            case .commit(let final):
                guard final else { return }
                guard !ctx.feed.isClosed else { return }
                let session = self.ensureSession(ctx)
                let finished = FinalFlush.run(
                    session: session,
                    feed: ctx.feed,
                    deltas: &ctx.deltas,
                    send: { self.sendServer(connection, .transcriptDelta($0)) },
                    didStep: { Self.recordStep(ctx, $1, $0, producedText: $2) },
                    beforeFinish: {
                        self.reportGrownSteps(ctx)
                        self.reportEarlyStopIfNeeded(session, connection, ctx)
                    }
                )
                guard finished else { return }
                self.sendServer(connection, .transcriptDone(text: ctx.deltas.emittedText))
                Self.logStepStats(ctx, ending: "commit")
                ctx.session = nil
                ctx.deltas = TranscriptDeltaEmitter()
                ctx.stopReporter.reset()
                Memory.clearCache()
            case .clear:
                Self.logStepStats(ctx, ending: "clear")
                ctx.session = nil
                ctx.deltas = TranscriptDeltaEmitter()
                ctx.stopReporter.reset()
                ctx.feed.clear()
                _ = ctx.feed.takeLargestStepSamples()
                Memory.clearCache()
            case .ignored:
                break
            }
        }
    }

    private static func recordStep(
        _ ctx: Connection, _ duration: Duration, _ samples: [Float], producedText: Bool
    ) {
        let milliseconds = Double(duration.components.seconds) * 1_000
            + Double(duration.components.attoseconds) / 1e15
        guard let line = ctx.stepStats.record(
            milliseconds: milliseconds, samples: samples, producedText: producedText
        ) else { return }
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    private static func logStepStats(_ ctx: Connection, ending: String) {
        guard let line = ctx.stepStats.finish(
            ending: ending, decodedTokens: ctx.session?.decodedTokenCount ?? 0
        ) else { return }
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    private func ensureSession(_ ctx: Connection) -> SpeechASRStreamingSession {
        if let s = ctx.session { return s }
        let s = engine.makeSession(
            transcriptionDelayMs: transcriptionDelayMs,
            utteranceLimit: utteranceLimit,
            terms: ctx.terms,
            language: ctx.language
        )
        ctx.session = s
        return s
    }

    private func reportGrownSteps(_ ctx: Connection) {
        let largest = ctx.feed.takeLargestStepSamples()
        guard largest > ctx.feed.minimumSamples else { return }
        FileHandle.standardError.write(Data(
            "speechd: steps grew to \(largest / 16) ms (minimum \(stepMilliseconds) ms); the GPU did not keep up with the minimum step\n".utf8))
    }

    private func reportEarlyStopIfNeeded(
        _ session: SpeechASRStreamingSession,
        _ connection: NWConnection,
        _ ctx: Connection
    ) {
        guard let stop = ctx.stopReporter.report(session.utteranceStop) else { return }
        switch stop {
        case .lengthLimit:
            FileHandle.standardError.write(Data(
                "speechd: utterance reached the \(utteranceLimit.seconds)s limit; later audio is not transcribed\n".utf8))
            sendServer(connection, .transcriptionStopped(message: utteranceLimit.reachedMessage))
        case .endOfStream:
            FileHandle.standardError.write(Data(
                "speechd: model ended the stream after \(session.decodedTokenCount) tokens; later audio is not transcribed\n".utf8))
            sendServer(
                connection,
                .transcriptionStopped(message: UtteranceLimit.endOfStreamMessage)
            )
        }
    }

    private func sendServer(_ connection: NWConnection, _ message: RealtimeServerMessage) {
        rawSend(connection, WebSocketFrameCodec.text(message.json()))
    }

    private func rawSend(_ connection: NWConnection, _ data: Data, thenClose: Bool = false) {
        connection.send(
            content: data,
            completion: .contentProcessed { _ in if thenClose { connection.cancel() } }
        )
    }
}

enum SpeechModelLoader {
    static func load(
        modelID: String?,
        modelRevision: String?,
        modelDirectory: String?,
        engine: SpeechASREngineKind?,
        transcriptMode: SpeechTranscriptMode? = nil,
        trailingSilenceMilliseconds: Int? = nil,
        wordNudgeWindow: Int? = nil,
        wordNudgeThreshold: Float? = nil,
        lockWeights: Bool = false
    ) async throws -> SpeechASREngine {
        switch SpeechASREngineKind.resolve(
            named: engine, modelID: modelID, modelDirectory: modelDirectory
        ) {
        case .voxtral:
            let model = try await loadModel(
                modelID: modelID,
                modelRevision: modelRevision,
                modelDirectory: modelDirectory,
                fromDirectory: { try VoxtralRealtimeModel.fromDirectory($0) },
                fromPretrained: { try await VoxtralRealtimeModel.fromPretrained($0) }
            )
            if lockWeights { logWeightLock(WeightPageLock.lock(model)) }
            let tuning = VoxtralDecodeTuning(
                trailingSilenceMsOverride: trailingSilenceMilliseconds,
                nudgeWindowOverride: wordNudgeWindow,
                nudgeThresholdOverride: wordNudgeThreshold
            )
            return VoxtralASREngine(model: model, tuning: tuning)
        case .nemotron:
            let model = try await loadModel(
                modelID: modelID,
                modelRevision: modelRevision,
                modelDirectory: modelDirectory,
                fromDirectory: { directory in
                    try NemotronASRModel.fromDirectory(
                        directory,
                        computeDType: NemotronUnifiedLayout.isBufferedCheckpoint(directory: directory)
                            ? .float16 : .bfloat16
                    )
                },
                fromPretrained: { id in
                    let model = try await NemotronASRModel.fromPretrained(id)
                    guard model.isBuffered else { return model }
                    return try await NemotronASRModel.fromPretrained(id, computeDType: .float16)
                }
            )
            if lockWeights { logWeightLock(WeightPageLock.lock(model)) }
            return NemotronASREngine(model: model)
        case .cohere:
            let model = try await loadModelAsync(
                modelID: modelID,
                modelRevision: modelRevision,
                modelDirectory: modelDirectory,
                fromDirectory: { try await CohereTranscribe2Model.fromModelDirectory($0) },
                fromPretrained: { try await CohereTranscribe2Model.fromPretrained($0) }
            )
            if lockWeights { logWeightLock(WeightPageLock.lock(model)) }
            return CohereASREngine(
                model: model,
                defaultTranscriptMode: transcriptMode ?? .clean
            )
        }
    }

    private static func logWeightLock(_ report: WeightPageLock.Report) {
        FileHandle.standardError.write(Data((report.logLine + "\n").utf8))
        backendsLog.notice("\(report.logLine, privacy: .public)")
    }

    private static let backendsLog = Logger(subsystem: "com.localvoxtral", category: "Backends")

    private static func loadModel<Model>(
        modelID: String?,
        modelRevision: String?,
        modelDirectory: String?,
        fromDirectory: (URL) throws -> Model,
        fromPretrained: (String) async throws -> Model
    ) async throws -> Model {
        if let dir = modelDirectory {
            return try fromDirectory(URL(fileURLWithPath: dir))
        }
        if let id = modelID, let revision = modelRevision {
            return try fromDirectory(try SpeechHFCacheModelLocator.locate(
                repoID: id,
                revision: revision,
                cacheRoot: SpeechHFCacheModelLocator.defaultCacheRoot()
            ))
        }
        if let id = modelID {
            return try await fromPretrained(id)
        }
        throw RealtimeSpeechServer.ServerError.noModelSpecified
    }

    private static func loadModelAsync<Model>(
        modelID: String?,
        modelRevision: String?,
        modelDirectory: String?,
        fromDirectory: (URL) async throws -> Model,
        fromPretrained: (String) async throws -> Model
    ) async throws -> Model {
        if let dir = modelDirectory {
            return try await fromDirectory(URL(fileURLWithPath: dir))
        }
        if let id = modelID, let revision = modelRevision {
            return try await fromDirectory(try SpeechHFCacheModelLocator.locate(
                repoID: id,
                revision: revision,
                cacheRoot: SpeechHFCacheModelLocator.defaultCacheRoot()
            ))
        }
        if let id = modelID {
            return try await fromPretrained(id)
        }
        throw RealtimeSpeechServer.ServerError.noModelSpecified
    }
}
