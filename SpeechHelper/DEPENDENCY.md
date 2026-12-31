# Dependency: mlx-audio-swift streaming ASR

`SpeechEngine` drives the VoxtralRealtime and NemotronASR engines of
[`Neywa-Labs/mlx-audio-swift`](https://github.com/Neywa-Labs/mlx-audio-swift) (formerly
`Blaizzy/mlx-audio-swift`; the old links redirect) as a **SwiftPM dependency** (product
`MLXAudioSTT`, MIT-licensed), pinned to our fork
[`T0mSIlver/mlx-audio-swift`](https://github.com/T0mSIlver/mlx-audio-swift) while it carries
commits upstream lacks (see below). VoxtralRealtime used to be vendored into
`Sources/SpeechEngine/` with local patches; those were upstreamed, so we depend instead of vendor.

Which engine a launch drives is decided by `SpeechModelLoader` from the repo id (or a
`--model-dir` checkpoint's `model_type`), and both are adapted to one local contract,
`SpeechASREngine` / `SpeechASRStreamingSession` — see "What stays local" below.

The app now consumes this package as its production managed ASR backend:
`BackendCatalog.speechd` launches the bundled `localvoxtral-speechd`, and the
app pre-downloads the catalog-pinned HF snapshot that the helper loads exactly.

Attribution: the dependency ships its own `LICENSE` (MIT, © 2025 Prince Canuma) in its SwiftPM
checkout — we no longer keep a copy here.

## The pin

```
.package(
    url: "https://github.com/T0mSIlver/mlx-audio-swift.git",
    revision: "f487cdcd30bd0db55137ab982069872298ba3bf4"
)
```

`f487cdc` is the fork's `staging/own-voice-2026-12-30` branch: upstream's `ea001a1` (2026-12-09)
plus three commits.

- The Voxtral encoder's attention window slides past 750 frames, as in Transformers and vLLM.
  Upstream empties it every 15 s, and the words right after are wrong more often. Open upstream as
  [#420](https://github.com/Neywa-Labs/mlx-audio-swift/pull/420).
- A Voxtral stream session emits each token on the step that decodes it, 80 ms sooner, and skips
  a decoder pass at the end. Open upstream as
  [#432](https://github.com/Neywa-Labs/mlx-audio-swift/pull/432). The same commit adds
  `VoxtralRealtimeWordNudge` and `prefixTokenIds`, which stay on the fork: they exist for
  fine-tuned checkpoints that run at an 80 ms delay (`VoxtralDecodeTuning`).
- Cohere Transcribe 2 takes a list of terms. speechd loads that model for the second
  pass, when it is started with `--second-pass-model-dir`.

When #420 and #432 are in a release, the fork carries only the 80 ms parts and the term list.

The 26 upstream commits since the last pin leave the two engines' files alone but for four lines
of the Voxtral encoder. They raise the floors to swift-transformers 1.4.0 and swift-huggingface
1.0.1.

The pin before, `3b7a255`, was upstream's merge of
[#383](https://github.com/Neywa-Labs/mlx-audio-swift/pull/383) (2026-11-09): `sanitize` casts a
checkpoint's float32 weights to the dtype of its first conv weight. The catalog's 4-bit `-qhead`
checkpoint stores that conv in float16 and 300 norm and bias tensors in float32, which made every
activation float32 and each 4-bit matmul convert its scales and biases on every call. speechd
used to cast them itself after loading (#2075); upstream now does it while loading, so that cast
is gone. The five other commits since `3736445` touch other models only.

The pin before, `3736445`, was upstream's merge of the Nemotron Unified port
([#374](https://github.com/Neywa-Labs/mlx-audio-swift/pull/374), 2026-11-07), 67 commits past
`902920c`. Against the fork commit the Unified entry was measured on (`c793e5c`), review changed
the port in four ways speechd sees: the buffered encoder is no longer `MLX.compile`d per window
shape, it keeps its audio buffer as an `MLXArray`, per-feature mel normalization always zeroes
the frames past `samples / hop`, and an unknown prompt language falls back to the default
silently instead of warning on stderr. The rest of the range adds other models, moves Voxtral
Realtime onto the shared `TekkenTokenizer`, and raises the floor to mlx-swift 0.33.0 and adds
zstd to the graph.

Pinned to a full-SHA **revision**, not a tag, so the exact reviewed tree is reproducible and
can't move under us.

The pin before, `902920c`, was upstream main on 2026-10-23. Over its previous pin it carried:

- Voxtral Realtime streaming: encoder KV rows written into preallocated storage
  ([#272](https://github.com/Blaizzy/mlx-audio-swift/pull/272)), the mel Hann window reused per
  append ([#271](https://github.com/Blaizzy/mlx-audio-swift/pull/271)), and one GPU sync per
  decoded token instead of two ([#273](https://github.com/Blaizzy/mlx-audio-swift/pull/273)).
  #273 also builds `generateStream`'s deltas from token bytes; the stream session already did,
  and its `text` is still the full transcript, so the delta routing below is unchanged.
- Nemotron streaming: only new mel frames computed
  ([#274](https://github.com/Blaizzy/mlx-audio-swift/pull/274)) and unchanged decoder and encoder
  work reused ([#275](https://github.com/Blaizzy/mlx-audio-swift/pull/275)). The session now
  keeps MLX's buffer cache between steps and clears it only in `finish()`; the helper still
  clears it when a session ends.
- Downloads: a partial snapshot no longer counts as cached
  ([#291](https://github.com/Blaizzy/mlx-audio-swift/pull/291)), and `loadModel` forwards its
  cache to every loader ([#293](https://github.com/Blaizzy/mlx-audio-swift/pull/293)).
- The graph: mlx-swift-lm is gone ([#287](https://github.com/Blaizzy/mlx-audio-swift/pull/287)),
  and mlx-swift's floor is 0.32.3.

The pin before, `01dec7c`, was upstream main at the merge of
[Blaizzy/mlx-audio-swift#265](https://github.com/Blaizzy/mlx-audio-swift/pull/265), the last of
three PRs that bound streaming memory over long sessions: #263 drops conv and adapter rows once
consumed, #264 appends decoder KV rows in place instead of rebuilding the window, #265 decodes
the transcript one token at a time instead of re-detokenizing it every step. `session.text` is
still the full transcript, so the append-only delta routing below is unchanged.

The same tree already carries NVIDIA Nemotron ASR streaming (the catalog ships Nemotron Unified) — #195/#196 port the model,
#208 adds the incremental `NemotronASRStreamSession`, #236 widens the checkpoint loader — so
adding the second catalog entry (#463) needed no pin change. Two Nemotron facts the adapter
in `SpeechASREngines.swift` depends on:

- It is an **RNN-T**: it only ever appends text, and it never emits end-of-stream on its own,
  so the append-only delta contract carries it unchanged and there is no `maxTokens` to cap.
  `UtteranceLimit` is therefore enforced by our adapter, on the audio the session accepts.
- Its session decodes in fixed chunks of 80 ms encoder frames; the Nemotron 3.5 card publishes
  WER for 80/160/320/560/1120 ms, and `NemotronChunkLadder` maps `--transcription-delay-ms` onto
  those rungs. Nemotron Unified skips the ladder: `NemotronUnifiedLayout` takes the delay itself,
  any 80 ms step from 160 to 2080 ms (320 ms by default). Its decoder strips the model's
  `<xx-XX>` language tag itself. The `language` of the client's `session.update` becomes the
  session's prompt key by NeMo's rule (`NemotronPromptLanguage`); without one, the checkpoint's
  default prompt (`auto` for Unified).

Its `advance()` recomputes the whole mel from the raw buffer on every `step`, which is
O(utterance) per step — upstream calls it negligible at utterance scale and a future
optimization. `speechd-bench` at the production cadence is how to check that claim before
raising the limit on this engine.

The pin before that, `8ed8188`, was the merge of
[Blaizzy/mlx-audio-swift#232](https://github.com/Blaizzy/mlx-audio-swift/pull/232): the
quantized-tied-embedding loader fix, required to load the catalog-pinned `-qhead` checkpoint
(4-bit/g64-quantized tied embedding/LM head — see `SpeechModelCatalog.swift`); without it the
loader rejects the checkpoint's `tok_embeddings.scales`/`.biases` under `verify: .all`. Its
merge ended the temporary `T0mSIlver/mlx-audio-swift` fork pin that had staged the fix — every
optimization the fork ever carried is upstream now (#229: Metal-pool clear cadence, #230:
incremental mel/conv front end, #231: hoisted attention invariants, #232 above). Note the
merged #232 is a review-evolved variant of the fork commit (module-routed
`embedToken`/`logits` instead of raw-weight access, plus upstream regression tests), so the
switchback re-ran the live speechd integration lane rather than assuming equivalence.

## What #226 upstreamed

All four dtype-cast families that were previously our `LOCAL FIX` sites — the float32 leak
that ran the decoder in float32 and cost ~3x (RTF 1.84 → 0.62 at identical word accuracy):

- **adaScale cast** (`VoxtralRealtimeDecoder.swift`): cast the float32 time-conditioning
  scale down to the activation dtype so it doesn't promote the fp16 hidden state.
- **RoPE cos/sin cast** (`VoxtralRealtimeEncoder.swift`): cast the float32-computed rotation
  factors down before rotating fp16 q/k.
- **conv-stem mel cast** (`VoxtralRealtimeEncoder.swift`): cast the float32 mel to the conv
  weight dtype at the conv-stem seam.
- **SDPA additive-mask cast** (encoder + decoder): build the additive attention mask in the
  activation dtype — required once q/k/v are fp16, or `scaledDotProductAttention` aborts with
  "Mask type must promote to output type float16".

Equivalence was verified at adoption time by diffing every vendored engine file against the
`3b0b114` tree: `VoxtralRealtime.swift`, `VoxtralRealtimeAudio.swift`,
`VoxtralRealtimeConfig.swift`, `VoxtralRealtimeTokenizer.swift`, `Generation.swift`, and
`STTOutput.swift` were byte-identical; `VoxtralRealtimeDecoder.swift` and
`VoxtralRealtimeEncoder.swift` differed only in the comment prose around the (now upstreamed)
casts; `VoxtralRealtimeStreamSession.swift` differed only in the delta routing below.

## What stays local (and why)

- **Append-only delta contract** — `SpeechEngineText.StreamingDelta` +
  `TranscriptDeltaEmitter`. Upstream's `VoxtralRealtimeStreamSession.Delta` re-emits the ENTIRE
  transcript on any non-prefix step (routinely: a multi-byte UTF-8 char split across two
  tokens first decodes to a trailing U+FFFD that the next token replaces). Our insertion path
  has no backspaces (terminals can't support them), so re-emission would duplicate text on
  screen. `RealtimeSpeechServer` therefore ignores the engine's raw `Delta` and instead feeds
  each `session.text` full-transcript snapshot through `TranscriptDeltaEmitter`, emitting only
  its held-back, forward-only delta. This reproduces exactly what the vendored engine did
  internally (old LOCAL FIX #6), but now in a Metal-free, unit-testable layer
  (`SpeechEngineTextTests`). `transcript.done` carries `emitter.emittedText` (== the sum of
  every delta) so the final payload can never contradict the streamed wire output.
- **The engine seam** — `SpeechEngineText/SpeechASREngineContract.swift` (pure, tested in the
  tier-0 lane) plus the MLX-bound adapters in `SpeechEngine/SpeechASREngines.swift`. Upstream
  has no common protocol across its models, so the server talks to one of ours: feed audio,
  read the growing transcript, flush the tail, and say why the session stopped decoding.
- **Our loopback server** — `RealtimeSpeechServer.swift`: the OpenAI-Realtime websocket subset
  consumed by the app's production realtime client. Original code, never
  upstream.
- **Watchdog / CLI** — `SpeechEngineText/ParentProcessWatchdog.swift`,
  `Sources/localvoxtral-speechd/SpeechdMain.swift`.

## Version constraints (both risky deps pinned exact)

Upstream's manifest uses `.upToNextMajor` for every dependency, so unconstrained resolution can
drift onto known-bad versions. We pin the two risky ones exactly:

- **mlx-swift `exact: "0.33.1"`** — one patch past upstream's own `Package.resolved` and its
  manifest floor (0.33.0). It carries MLX 0.32.5, whose `affine_qmv_mma` kernel
  ([mlx#4787](https://github.com/ml-explore/mlx/pull/4787)) reads each 4-bit weight once for
  the 3 to 16 rows a Voxtral encoder step multiplies instead of once a row, and whose ops keep
  the caller's stream ([mlx#4746](https://github.com/ml-explore/mlx/pull/4746)). Never resolve to 0.31.4 or 0.31.5, which carry the `evalLock` deadlock
  ([mlx-swift#428](https://github.com/ml-explore/mlx-swift/issues/428), fixed in 0.31.6). Its
  manifest needs swift-tools-version 6.3.
- **swift-transformers `exact: "1.4.0"`** — upstream's floor. Versions from 1.2 failed to
  compile under Xcode 26; 1.4.0 builds under Xcode 27, which the packaging lane runs. Not
  directly imported here — it's a transitive dep of mlx-audio-swift — so SPM warns it's
  "unused"; that's expected, the pin exists to freeze the graph.

This mlx-swift may differ from `PolishHelper`'s (0.31.6). Both helpers share the app's
`mlx-swift_Cmlx.bundle`, which holds the polishing helper's Metal kernels. So `package_app.sh`
ships this helper's kernels as `localvoxtral-speechd.metallib`, and the helper sets
`GPU.metallib` to them at launch (`SpeechMetalLibrary`, which needs mlx-swift 0.32 or later).
On the shared kernels, Nemotron emitted no tokens with mlx-swift 0.32.3 (#1947).

`swift-huggingface` (`exact: "1.0.1"`) is upstream's floor. Its swift-xet
dependency sits behind the `Xet` trait, which nothing here enables, so the graph no longer pulls
swift-xet or the swift-nio stack. `Package.resolved` is checked in (as in `PolishHelper`) to lock
the full transitive closure.

## Upgrade procedure

1. Bump the `revision:` to the new upstream SHA (and re-pin the three graph deps to whatever the
   new upstream `Package.resolved` uses, keeping the two `exact` constraints above satisfied —
   never let mlx-swift reach 0.31.4/0.31.5).
2. Re-run the equivalence checklist: diff the new `Models/VoxtralRealtime/` and
   `Models/NemotronASR/` trees (plus `Generation.swift` / `GLMASR/STTOutput.swift`) against the
   previous SHA and confirm nothing we depend on regressed, and that the delta-routing
   assumption still holds (upstream's `session.text` is the full transcript; its raw `Delta`
   is not append-only).
3. Run the lanes: `./scripts/remote-build.sh test --package-path SpeechHelper` (Metal-free unit
   tier) and `./scripts/remote-build.sh package` followed by
   `./scripts/remote-build.sh integration-speechd` (the packaged real-model Metal gate for the
   upstream engine, append-only wire contract, and parent tether) — once per catalog entry,
   passing the repo id as the lane's argument.
