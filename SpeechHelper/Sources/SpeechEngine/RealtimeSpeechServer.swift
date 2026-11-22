import Foundation
import MLX
import MLXAudioSTT
import Network
import os
import SpeechEngineText
import Synchronization

/// Loopback OpenAI-Realtime-compatible ASR server: a drop-in for the Python `voxmlx`
/// process. Serves `GET /health` (the supervisor's readiness probe) and a WebSocket
/// `/v1/realtime` on the same port, driving one `SpeechASRStreamingSession` per connection.
/// Which engine backs that session (Voxtral, Nemotron) is `SpeechModelLoader`'s decision.
///
/// All model/session access is confined to one serial queue — MLX inference is not
/// concurrency-safe, and dictation uses one connection at a time anyway. The Network
/// callbacks (also serialized per connection) only parse bytes and hand decoded messages to
/// that queue in order.
public final class RealtimeSpeechServer: @unchecked Sendable {
    private let engine: SpeechASREngine
    private let transcriptionDelayMs: Int?
    private let stepMilliseconds: Int
    private let utteranceLimit: UtteranceLimit
    private let listener: NWListener
    private let netQueue = DispatchQueue(label: "localvoxtral.speechd.net")
    private let inferenceQueue = DispatchQueue(label: "localvoxtral.speechd.inference")

    /// Called when the listener dies after serving began; the supervised helper passes
    /// `{ exit(1) }` so a dead port gets the process restarted (mirrors PolishHelper).
    public var onListenerFailure: (@Sendable (Error) -> Void)?

    /// Load the model and build a server ready to `start()`. Public entry point for the
    /// executable target, which cannot see the (module-internal) model types. Sets the MLX GPU
    /// cache limit and loads from an HF id or a local directory.
    public static func load(
        modelID: String?,
        modelRevision: String?,
        modelDirectory: String?,
        engine: SpeechASREngineKind? = nil,
        port: UInt16,
        transcriptionDelayMs: Int?,
        cacheLimitMB: Int,
        stepMilliseconds: Int = 80,
        utteranceLimit: UtteranceLimit = UtteranceLimit(),
        pauseGate: PauseGate.Mode? = nil
    ) async throws -> RealtimeSpeechServer {
        Memory.cacheLimit = cacheLimitMB * 1024 * 1024
        let engine = try await SpeechModelLoader.load(
            modelID: modelID,
            modelRevision: modelRevision,
            modelDirectory: modelDirectory,
            engine: engine,
            lockWeights: true,
            pauseGate: pauseGate
        )
        let started = ContinuousClock.now
        let steps = EngineWarmUp.run(
            engine,
            transcriptionDelayMs: transcriptionDelayMs,
            stepSamples: stepMilliseconds * 16,
            utteranceLimit: utteranceLimit
        )
        if steps > 0 {
            // The warm-up session is gone; return its buffers, as after a dictation.
            Memory.clearCache()
            FileHandle.standardError.write(Data(
                "speechd: warm-up \(steps) steps in \(ContinuousClock.now - started)\n".utf8))
        }
        return try RealtimeSpeechServer(
            engine: engine,
            port: port,
            transcriptionDelayMs: transcriptionDelayMs,
            stepMilliseconds: stepMilliseconds,
            utteranceLimit: utteranceLimit
        )
    }

    public enum ServerError: Error { case noModelSpecified }

    init(
        engine: SpeechASREngine,
        port: UInt16,
        transcriptionDelayMs: Int?,
        stepMilliseconds: Int,
        utteranceLimit: UtteranceLimit
    ) throws {
        self.engine = engine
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
                    // Pre-ready fails start(); post-ready means the listener died under us —
                    // cancel and escalate so the supervised helper exits and is restarted.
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

    /// A continuation resumes once, but the listener can emit several terminal transitions —
    /// collapse them to the first. `run` returns whether THIS call was first (the body ran).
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

    /// Mutable state for one connection, touched only on the network queue (buffer/phase) and
    /// the inference queue (session). @unchecked because it crosses those queue boundaries;
    /// the two never touch the same field concurrently.
    private final class Connection: @unchecked Sendable {
        var phase: Phase = .http
        var buffer = Data()
        var session: SpeechASRStreamingSession?
        /// The client's `context_bias` list, handed to every session this
        /// connection opens from now on. Inference queue only, like `session`.
        var terms = SessionTerms.empty
        /// The client's dictation language (ISO 639-1), nil for the model's own
        /// detection. Same lifetime and queue as `terms`.
        var language: String?
        let feed: CoalescingStepFeed
        // Append-only delta contract lives in OUR layer now (the engine is an upstream
        // dependency whose raw `Delta` re-emits the whole transcript on a non-prefix step).
        // Feed it the session's full-transcript snapshot after each step/finish; emit only
        // its append-only delta. Touched only on the inference queue, like `session`.
        var deltas = TranscriptDeltaEmitter()
        // Latches an early engine stop (length cap or end-of-stream) so it is reported once
        // per engine session. Inference queue only, like `session`.
        var stopReporter = UtteranceStopReporter()
        // Step timings for the helper log (LVX-33). Inference queue only, like `session`.
        var stepStats = UtteranceStepStats()
        enum Phase { case http, webSocket }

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
            if error != nil || isComplete { self.close(connection, ctx); return }
            self.receive(connection, ctx)
        }
    }

    /// The connection is done, by a close frame or a dropped socket: its queued
    /// appends skip their steps, so a dictation behind a cancelled voice memo waits
    /// for one step at most (#1317).
    private func close(_ connection: NWConnection, _ ctx: Connection, sendingCloseFrame: Bool = false) {
        guard !ctx.feed.isClosed else { return }
        ctx.feed.close()
        if sendingCloseFrame {
            rawSend(connection, WebSocketFrameCodec.close(), thenClose: true)
        } else {
            connection.cancel()
        }
        // A health probe never touched the engine.
        guard ctx.phase == .webSocket else { return }
        // A client that disconnects without a final commit (mid-utterance
        // cancel) would otherwise release its session's buffers into the
        // pool with no clear behind them. Serial queue: this lands after
        // the connection's already-queued work, which the closed feed skips.
        inferenceQueue.async {
            Self.logStepStats(ctx, ending: "close")
            ctx.session = nil
            ctx.stopReporter.reset()
            Memory.clearCache()
        }
    }

    /// Consume as much of `ctx.buffer` as forms complete units (the HTTP head, then whole WS
    /// frames).
    private func drain(_ connection: NWConnection, _ ctx: Connection) throws {
        if ctx.phase == .http {
            guard let (head, headerBytes) = WebSocketHandshake.parseRequestHead(ctx.buffer) else {
                return  // need more bytes
            }
            ctx.buffer.removeFirst(headerBytes)

            guard head.isWebSocketUpgrade, let key = head.header("sec-websocket-key") else {
                // Plain HTTP: the readiness probe. Anything else also gets a simple 200 so a
                // stray GET can't wedge the supervisor. The pid lets the supervisor tell
                // its own child from another process on the port (#1760).
                let json = #"{"status":"ok","pid":\#(ProcessInfo.processInfo.processIdentifier)}"#
                self.rawSend(connection, WebSocketHandshake.httpResponse(status: "200 OK", json: json),
                             thenClose: true)
                return
            }

            self.rawSend(connection, WebSocketHandshake.upgradeResponse(secWebSocketKey: key))
            ctx.phase = .webSocket
            // The client gates flushing its queued messages on session.created (with a 3s
            // fallback), so send it as soon as the socket is up.
            self.sendServer(connection, .sessionCreated)
        }

        // WebSocket phase: decode every complete frame currently buffered.
        while ctx.phase == .webSocket, !ctx.feed.isClosed {
            let result = try WebSocketFrameCodec.decode(ctx.buffer)
            guard case .frame(let frame, let consumed) = result else { break }
            ctx.buffer.removeFirst(consumed)
            try self.handle(frame, connection, ctx)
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
            // Decoded here, on the network queue, so every append the feed counts
            // reaches `receive`.
            guard let samples = PCM16.decode(base64: base64) else {
                sendServer(connection, .error(message: "Invalid PCM16 payload"))
                return
            }
            ctx.feed.audioQueued()
            inferenceQueue.async { [weak self] in
                guard let self, let batch = ctx.feed.receive(samples) else { return }
                let session = self.ensureSession(ctx)
                let stepTime = ContinuousClock().measure { session.step(batch) }
                // Emit the append-only delta from the full transcript snapshot, NOT the
                // engine's raw `Delta` (which re-emits the whole transcript on a non-prefix
                // step — our no-backspace insertion path would duplicate it).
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
                // A list or language sent mid-utterance takes effect at the next
                // one: the open session was built with what it started with.
                if let language { ctx.language = language }
                if let terms {
                    ctx.terms = terms
                    FileHandle.standardError.write(Data(
                        "speechd: session.update carries \(terms.terms.count) context_bias terms\n".utf8))
                }
                self.sendServer(connection, .sessionUpdated)
            case .audioAppend:
                break  // queued above
            case .commit(let final):
                guard final else { return }  // non-final commit is a no-op, matching voxmlx
                guard !ctx.feed.isClosed else { return }  // nobody to answer
                let session = self.ensureSession(ctx)
                let finished = FinalFlush.run(
                    session: session,
                    feed: ctx.feed,
                    deltas: &ctx.deltas,
                    send: { self.sendServer(connection, .transcriptDelta($0)) },
                    didStep: { Self.recordStep(ctx, $1, $0, producedText: $2) },
                    beforeFinish: {
                        self.reportGrownSteps(ctx)
                        // The remainder can be what crosses the limit (Nemotron then drops
                        // it). Check before finish(), which ends every Voxtral stream and
                        // would read as the model stopping early.
                        self.reportEarlyStopIfNeeded(session, connection, ctx)
                    }
                )
                // The client left mid-flush: `close` queued the session drop and cache
                // clear behind this work, and nobody is left to answer.
                guard finished else { return }
                // Use the append-only emitted text (== sum of every delta), so the final
                // payload can never contradict what was streamed on the wire.
                self.sendServer(connection, .transcriptDone(text: ctx.deltas.emittedText))
                Self.logStepStats(ctx, ending: "commit")
                ctx.session = nil  // ready for the next utterance
                ctx.deltas = TranscriptDeltaEmitter()
                ctx.stopReporter.reset()
                // The engine's finish() clears the buffer pool, but at that point the
                // session's KV caches and encoder state are still live — dropping the
                // session afterwards releases them INTO the pool, which then sits at
                // `Memory.cacheLimit` for as long as the helper idles (field-hit
                // 2026-07-17: ~5 GB resident between dictations at a 2 GB cap). Clear
                // AFTER the drop so idle footprint returns to the weight floor; the
                // next utterance re-warms the pool while it streams.
                Memory.clearCache()
            case .clear:
                Self.logStepStats(ctx, ending: "clear")
                ctx.session = nil
                ctx.deltas = TranscriptDeltaEmitter()
                ctx.stopReporter.reset()
                ctx.feed.clear()
                _ = ctx.feed.takeLargestStepSamples()
                // Same idle-footprint contract as the commit path above.
                Memory.clearCache()
            case .ignored:
                break
            }
        }
    }

    /// One step into the utterance's stats, and the slow-step line the first time one
    /// is slow. Must be called on `inferenceQueue`.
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

    /// The utterance's step summary, once, for the helper log. Must be called on
    /// `inferenceQueue`, before the session is dropped.
    private static func logStepStats(_ ctx: Connection, ending: String) {
        guard let line = ctx.stepStats.finish(
            ending: ending, decodedTokens: ctx.session?.decodedTokenCount ?? 0,
            pauseGate: ctx.session?.pauseGateStats
        ) else { return }
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    /// Must be called on `inferenceQueue`.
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

    /// Steps grow past the minimum only when one step took longer than the audio it
    /// covered: the GPU is not keeping up at the minimum. Say so once per utterance.
    /// Must be called on `inferenceQueue`.
    private func reportGrownSteps(_ ctx: Connection) {
        let largest = ctx.feed.takeLargestStepSamples()
        guard largest > ctx.feed.minimumSamples else { return }
        FileHandle.standardError.write(Data(
            "speechd: steps grew to \(largest / 16) ms (minimum \(stepMilliseconds) ms); the GPU did not keep up with the minimum step\n".utf8))
    }

    /// An engine session that stops before the client's final commit returns nothing from
    /// every later step, so the app would see deltas simply stop (#314). Say so once: an
    /// `error` event the app shows on its status line, and a stderr line for the helper log.
    /// Must be called on `inferenceQueue`.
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

    // MARK: - Send helpers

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

/// Resolves the checkpoint the app pinned into a loaded engine. The engine is the one
/// the app's catalog names with `--engine`, else inferred from the model
/// (`SpeechASREngineKind.resolve`).
enum SpeechModelLoader {
    /// `lockWeights`: keep the weights in RAM for the life of the process
    /// (`WeightPageLock`). The server does; a benchmark measures without it.
    static func load(
        modelID: String?,
        modelRevision: String?,
        modelDirectory: String?,
        engine: SpeechASREngineKind?,
        lockWeights: Bool = false,
        pauseGate: PauseGate.Mode? = nil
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
            let cast = VoxtralParameterPrecision.castToFloat16(model)
            FileHandle.standardError.write(Data(
                "speechd: \(cast) float32 parameters cast to float16\n".utf8))
            if lockWeights { logWeightLock(WeightPageLock.lock(model)) }
            if let pauseGate {
                FileHandle.standardError.write(Data("speechd: pause gate \(pauseGate.rawValue)\n".utf8))
            }
            return VoxtralASREngine(model: model, pauseGate: pauseGate)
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
                    // Development only. The checkpoint's kind is known after the download,
                    // so a Unified one loads again from the cache with the app's float16.
                    let model = try await NemotronASRModel.fromPretrained(id)
                    guard model.isBuffered else { return model }
                    return try await NemotronASRModel.fromPretrained(id, computeDType: .float16)
                }
            )
            if lockWeights { logWeightLock(WeightPageLock.lock(model)) }
            if pauseGate != nil {
                // A Nemotron step costs a tenth of a Voxtral one; its sessions are not gated.
                FileHandle.standardError.write(Data(
                    "speechd: --pause-gate applies to Voxtral only; ignored for this model\n".utf8))
            }
            return NemotronASREngine(model: model)
        }
    }

    /// On stderr and in the unified log beside the app's own Backends lines, so a field
    /// report shows whether the lock held: an `mlock` refused by the sandbox or past
    /// `vm.user_wire_limit` must not pass for "locking does nothing".
    private static func logWeightLock(_ report: WeightPageLock.Report) {
        FileHandle.standardError.write(Data((report.logLine + "\n").utf8))
        backendsLog.notice("\(report.logLine, privacy: .public)")
    }

    private static let backendsLog = Logger(subsystem: "com.localvoxtral", category: "Backends")

    /// The same three-way resolution for every engine: an explicit directory, the
    /// app-pinned revision already in the shared Hugging Face cache, or — development
    /// only — whatever the repo's `main` resolves to.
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
}
