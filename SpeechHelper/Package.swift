// swift-tools-version: 6.1
import PackageDescription

// Standalone package (like PolishHelper) so the main app's `swift build` / `swift test`
// loop never compiles mlx-swift's C++/Metal core. The shippable helper is built with
// xcodebuild by scripts/package_app.sh; a plain `swift build` of this package compiles
// but produces a binary that cannot load Metal kernels at runtime — fine for the
// Metal-free unit tests (SpeechEngineTextTests), which is what CI's tier-0 lane runs here.
//
// SpeechEngine consumes mlx-audio-swift's VoxtralRealtime and NemotronASR engines (product
// `MLXAudioSTT`) from our fork of Neywa-Labs/mlx-audio-swift, pinned to a reviewed
// revision — see DEPENDENCY.md.
// The float32-leak fixes we previously carried as local patches were upstreamed in
// mlx-audio-swift#226. Only the append-only delta contract stays local, now in
// our own SpeechEngineText layer (TranscriptDeltaEmitter). Replaces the managed Python
// voxmlx backend.
let package = Package(
    name: "SpeechHelper",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "localvoxtral-speechd", targets: ["localvoxtral-speechd"]),
    ],
    dependencies: [
        // Pinned to mlx-audio-swift's own floors, except mlx-swift: its floor is 0.33.0, and
        // 0.33.1 carries MLX 0.32.5, whose 4-bit matmul reads each weight once for the 3 to 16
        // rows a Voxtral encoder step multiplies (ml-explore/mlx#4787). Both are past the #428
        // evalLock deadlock that 0.31.4 and 0.31.5 carry.
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.33.1"),
        // Pinned but not directly imported: a transitive dep of mlx-audio-swift, whose floor
        // is 1.4.0. (SPM warns it's "unused" — expected.)
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
        .package(url: "https://github.com/huggingface/swift-huggingface.git", exact: "1.0.1"),
        // The streaming ASR engines, consumed as a dependency (Voxtral Realtime was
        // vendored+patched before #226). Pinned to a full-SHA revision, not a tag, so the
        // exact reviewed tree is reproducible — see DEPENDENCY.md for the upgrade procedure.
        //
        // f487cdc is upstream's ea001a1 (2026-12-09) plus our own commits: Voxtral's
        // encoder window slides instead of starting over every 15 s, each token is emitted on
        // the step that decodes it, and a session takes the word nudge and the term prefix that
        // an 80 ms fine-tune needs (`VoxtralDecodeTuning`). It still carries #383 (float16
        // steps), the Nemotron Unified port (#374) and #232 (quantized-tied-embedding loader,
        // required by the catalog's -qhead model, SpeechModelCatalog).
        .package(
            url: "https://github.com/T0mSIlver/mlx-audio-swift.git",
            revision: "f487cdcd30bd0db55137ab982069872298ba3bf4"
        ),
    ],
    targets: [
        // Pure-Swift, Metal-free: the append-only delta contract (StreamingDelta +
        // TranscriptDeltaEmitter), the realtime wire protocol/codecs, and the watchdog.
        // Kept separate so its regression tests run in the tier-0 `swift test` lane
        // without touching MLX.
        .target(name: "SpeechEngineText"),
        .testTarget(
            name: "SpeechEngineTextTests",
            dependencies: ["SpeechEngineText"]
        ),
        // Our loopback OpenAI-Realtime server, driving the upstream Voxtral Realtime engine
        // (MLX; needs Metal at runtime).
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
