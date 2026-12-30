// swift-tools-version: 6.1
import PackageDescription

// Standalone package (like PolishHelper) so the main app's `swift build` / `swift test`
// loop never compiles mlx-swift's C++/Metal core. The shippable helper is built with
// xcodebuild by scripts/package_app.sh; a plain `swift build` of this package compiles
// but produces a binary that cannot load Metal kernels at runtime — fine for the
// Metal-free unit tests (SpeechEngineTextTests), which is what CI's tier-0 lane runs here.
//
// SpeechEngine consumes T0mSIlver/mlx-audio-swift's staging own-voice branch (product
// `MLXAudioSTT`) on top of upstream v0.2.2 (`ea001a1`), carrying:
//   - Cohere Transcribe 2 (`cohere_asr_v2`) + `<|startofcontext|>` term packing (`929d1ed`)
//   - Voxtral Realtime 80 ms prefix biasing, `VoxtralRealtimeWordNudge`, same-step stream
//     emission (`667be9f`, fixes LVX-130)
//   - Voxtral Realtime sliding encoder window fix (`fa3e638`, upstream #420, fixes LVX-131)
// See DEPENDENCY.md.
let package = Package(
    name: "SpeechHelper",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "localvoxtral-speechd", targets: ["localvoxtral-speechd"]),
    ],
    dependencies: [
        // Pinned to mlx-audio-swift staging/own-voice-2026-12-30's resolved graph:
        // mlx-swift 0.33.x (0.33.1 carries MLX 0.32.5 4-bit matmul fix),
        // swift-transformers 1.4.0, swift-huggingface 1.0.1.
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.33.1"),
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
        .package(url: "https://github.com/huggingface/swift-huggingface.git", exact: "1.0.1"),
        .package(
            url: "https://github.com/T0mSIlver/mlx-audio-swift.git",
            revision: "f487cdcd30bd0db55137ab982069872298ba3bf4"
        ),
    ],
    targets: [
        // Pure-Swift, Metal-free: the append-only delta contract (StreamingDelta +
        // TranscriptDeltaEmitter), the realtime wire protocol/codecs, multipart offline
        // transcription parsing, and the watchdog. Kept separate so its regression tests
        // run in the tier-0 `swift test` lane without touching MLX.
        .target(name: "SpeechEngineText"),
        .testTarget(
            name: "SpeechEngineTextTests",
            dependencies: ["SpeechEngineText"]
        ),
        // Our loopback OpenAI-Realtime + `/v1/audio/transcriptions` server, driving
        // Voxtral Realtime, Nemotron ASR, and Cohere Transcribe 2 (MLX; needs Metal).
        .target(
            name: "SpeechEngine",
            dependencies: [
                "SpeechEngineText",
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
            ]
        ),
        .executableTarget(
            name: "localvoxtral-speechd",
            dependencies: ["SpeechEngine", "SpeechEngineText"]
        ),
    ]
)
