import Foundation
import SpeechEngine
import SpeechEngineText

/// localvoxtral's bundled ASR helper: loads the MLX model named by `--model` (or
/// `--model-dir`) and serves OpenAI-Realtime WebSocket `/v1/realtime` plus offline
/// `POST /v1/audio/transcriptions` (Cohere Transcribe 2) on loopback.
@main
struct SpeechdMain {
    static func main() async {
        do {
            try await run(SpeechdOptionParser.parse(Array(CommandLine.arguments.dropFirst())))
        } catch {
            FileHandle.standardError.write(Data("speechd: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run(_ options: SpeechdLaunchOptions) async throws {
        FileHandle.standardError.write(Data("\(try SpeechMetalLibrary.useBundledKernels())\n".utf8))

        if options.benchmark != nil {
            try await StreamingSpeechBenchmark.run(options)
            return
        }

        try await ParentProcessWatchdog.guarding(
            parentPID: options.parentPID,
            onParentExit: { [parentPID = options.parentPID] in
                FileHandle.standardError.write(
                    Data("speechd: parent \(parentPID.map(String.init) ?? "?") exited; stopping\n".utf8))
                exit(0)
            }
        ) {
            let server = try await RealtimeSpeechServer.load(
                modelID: options.modelID,
                modelRevision: options.modelRevision,
                modelDirectory: options.modelDirectory,
                engine: options.engine,
                port: options.port,
                transcriptionDelayMs: options.transcriptionDelayMs,
                transcriptMode: options.transcriptMode,
                trailingSilenceMilliseconds: options.trailingSilenceMilliseconds,
                wordNudgeWindow: options.wordNudgeWindow,
                wordNudgeThreshold: options.wordNudgeThreshold,
                cacheLimitMB: options.cacheLimitMB,
                stepMilliseconds: options.stepMilliseconds,
                utteranceLimit: options.utteranceLimit
            )

            server.onListenerFailure = { error in
                FileHandle.standardError.write(Data("speechd: listener failed: \(error)\n".utf8))
                exit(1)
            }
            try await server.start()
            FileHandle.standardError.write(
                Data("speechd: ready on 127.0.0.1:\(server.boundPort)\n".utf8))

            try await withUnsafeThrowingContinuation { (_: UnsafeContinuation<Void, Error>) in }
        }
    }
}
