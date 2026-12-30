import Darwin
import Foundation
import Observation

struct ManagedBackendStatusUpdate: Equatable, Sendable {
    let spec: ManagedBackendSpec
    let status: ManagedBackendStatus
}

enum ManagedBackendManagerError: LocalizedError {
    case backendFailed(name: String, summary: String, detail: String?)

    var errorDescription: String? {
        switch self {
        case .backendFailed(let name, let summary, _):
            return "\(name) failed: \(summary)"
        }
    }

    var technicalDetails: String? {
        switch self {
        case .backendFailed(_, _, let detail):
            return detail
        }
    }

    var backendName: String {
        switch self {
        case .backendFailed(let name, _, _):
            return name
        }
    }
}

@MainActor
protocol ManagedBackendSupervising: AnyObject {
    var state: BackendProcessSupervisor.State { get }
    var stateUpdates: AsyncStream<BackendProcessSupervisor.State> { get }
    /// Ring buffer of recent stdout/stderr lines (capped by the supervisor).
    /// Surfaced for local diagnostics export only.
    var recentOutput: [String] { get }

    func start() async
    func stop() async
    /// The child's pid while one is running.
    var processID: pid_t? { get }
}

extension ManagedBackendSupervising {
    var processID: pid_t? { nil }
}

extension BackendProcessSupervisor: ManagedBackendSupervising {}

@MainActor
protocol ManagedBackendManaging: AnyObject {
    var speechdStatus: ManagedBackendStatus { get }
    var polishdStatus: ManagedBackendStatus { get }
    var statusUpdates: AsyncStream<ManagedBackendStatusUpdate> { get }

    func ensureReady(dictation: Bool, polishing: Bool) async throws
    func stopAll() async
    /// Stop only the managed speechd (dictation) process, leaving polishd
    /// (polishing) untouched. A no-op if speechd was never started.
    func stopDictation() async
    /// Stop only the managed polishd (polishing) process, leaving speechd
    /// (dictation) untouched. A no-op if polishd was never started.
    func stopPolishing() async
    /// Pause this backend's in-flight model download, keeping the bytes already
    /// transferred. A no-op unless the status is `.preparingModel`. The next
    /// `ensureReady` for the backend continues the paused file.
    func pauseModelDownload(for spec: ManagedBackendSpec) async
    /// Cancel this backend's model download and throw away the in-flight file's
    /// bytes. Files that already landed in the Hugging Face cache stay — the
    /// next download skips them. Leaves the backend `.stopped`.
    func cancelModelDownload(for spec: ManagedBackendSpec) async
    /// Recent supervisor output lines for the given backend, or empty if the
    /// supervisor has not been created yet (backend never started). For local
    /// diagnostics export only.
    func recentOutput(for spec: ManagedBackendSpec) -> [String]
    /// The running helper's pid, for the widgets' memory reading; nil while
    /// it is not running.
    func processID(for spec: ManagedBackendSpec) -> pid_t?
}

extension ManagedBackendManaging {
    func processID(for spec: ManagedBackendSpec) -> pid_t? { nil }
}

@MainActor
@Observable
final class BackendManager: ManagedBackendManaging {
    typealias SupervisorFactory = @MainActor (BackendProcessConfiguration) -> any ManagedBackendSupervising
    typealias PolishingModelProvider = @MainActor () -> String
    /// Catalog entry the managed dictation helper downloads and loads.
    typealias SpeechModelProvider = @MainActor () -> SpeechModelOption
    /// Optional local `--model-dir` override for `do_not_publish` checkpoints.
    typealias LocalSpeechCheckpointProvider = @MainActor () -> SpeechLocalCheckpointOverride?
    /// Megabytes speechd passes to `--cache-limit-mb`. It caps MLX's buffer
    /// cache (freed GPU buffers kept for reuse), not the weights. Voxtral's cache
    /// fills to whatever cap is set while time per step stays flat (#486), so a
    /// higher cap only costs RAM. `speechd-bench` picked this value (#963):
    /// 512 MB matches 2048 MB's step time and lag with ~1.5 GB less footprint.
    /// Nemotron's cache stays near 10 MB, so the cap never binds for it.
    static let speechdCacheLimitMB = 512

    private(set) var speechdStatus: ManagedBackendStatus
    private(set) var polishdStatus: ManagedBackendStatus

    @ObservationIgnored private let modelPreparer: any ModelPreparing
    @ObservationIgnored private let legacyPortDefense: any LegacyVoxmlxPortDefending
    @ObservationIgnored private let supervisorFactory: SupervisorFactory
    @ObservationIgnored private let polishingModelProvider: PolishingModelProvider
    @ObservationIgnored private let speechModelProvider: SpeechModelProvider
    @ObservationIgnored private let localSpeechCheckpointProvider: LocalSpeechCheckpointProvider
    @ObservationIgnored private var speechdSupervisor: (any ManagedBackendSupervising)?
    /// The catalog entry the RUNNING speechd was launched with.
    @ObservationIgnored private var speechdLaunchedModel: SpeechModelOption?
    /// The local `--model-dir` override the RUNNING speechd was launched with.
    @ObservationIgnored private var speechdLaunchedLocalCheckpoint: SpeechLocalCheckpointOverride?
    /// The speech model whose download started and has not finished. Set until
    /// it completes, so a paused or interrupted download still names its bytes.
    @ObservationIgnored private var speechdPreparingModel: SpeechModelOption?
    @ObservationIgnored private var polishdSupervisor: (any ManagedBackendSupervising)?
    // Per-backend single-flight slots. A global shared slot (the previous
    // design) let a lingering dictation run swallow a polishing request whose
    // flags it never covered — field-hit 2026-07-04: enabling polishing did
    // nothing while an old ensure task lingered. Disjoint backends must never
    // share a slot.
    @ObservationIgnored private var dictationEnsureTask: Task<Void, Error>?
    @ObservationIgnored private var polishingEnsureTask: Task<Void, Error>?
    /// Callers parked on each shared ensure task. A cancelled caller leaves at
    /// once; the task itself is cancelled only when its last caller leaves, so
    /// one caller leaving no longer aborts a dictation start waiting on the
    /// same helper (#1511).
    @ObservationIgnored private var ensureWaiters: [Task<Void, Error>: [UUID: CheckedContinuation<Void, Error>]] = [:]
    /// Backend ids whose in-flight ensure is being cancelled BY a pause, so the
    /// download's unwinding knows to land on `.pausedModelDownload` instead of
    /// `.stopped`. Held only for the duration of `pauseModelDownload`.
    @ObservationIgnored private var pauseRequestedBackendIDs: Set<String> = []
    @ObservationIgnored private var speechdStateMirrorTask: Task<Void, Never>?
    @ObservationIgnored private var polishdStateMirrorTask: Task<Void, Never>?
    @ObservationIgnored private var statusUpdateContinuations: [UUID: AsyncStream<ManagedBackendStatusUpdate>.Continuation] = [:]
    #if DEBUG
    @ObservationIgnored var debugStatusChangeSink: ((ManagedBackendSpec, ManagedBackendStatus) -> Void)?
    #endif

    init(
        modelPreparer: (any ModelPreparing)? = nil,
        layout: BackendInstallLayout = BackendInstallLayout(),
        legacyPortDefense: (any LegacyVoxmlxPortDefending)? = nil,
        polishingModelProvider: @escaping PolishingModelProvider = {
            SettingsStore.defaultLLMPolishingModel
        },
        speechModelProvider: @escaping SpeechModelProvider = {
            SpeechModelCatalog.defaultOption
        },
        localSpeechCheckpointProvider: @escaping LocalSpeechCheckpointProvider = {
            SpeechLocalCheckpointOverride.fromEnvironment()
        },
        supervisorFactory: @escaping SupervisorFactory = { configuration in
            BackendProcessSupervisor(configuration: configuration)
        }
    ) {
        self.modelPreparer = modelPreparer ?? HFModelDownloader()
        self.legacyPortDefense = legacyPortDefense ?? LegacyVoxmlxPortDefense(layout: layout)
        self.polishingModelProvider = polishingModelProvider
        self.speechModelProvider = speechModelProvider
        self.localSpeechCheckpointProvider = localSpeechCheckpointProvider
        self.supervisorFactory = supervisorFactory
        self.speechdStatus = .stopped
        self.polishdStatus = .stopped
    }

    var statusUpdates: AsyncStream<ManagedBackendStatusUpdate> {
        let id = UUID()
        let stream = AsyncStream<ManagedBackendStatusUpdate>.makeStream(of: ManagedBackendStatusUpdate.self)
        statusUpdateContinuations[id] = stream.continuation
        stream.continuation.onTermination = { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in
                self?.statusUpdateContinuations[id] = nil
            }
        }
        return stream.stream
    }

    func ensureReady(dictation: Bool, polishing: Bool) async throws {
        guard dictation || polishing else { return }
        Log.backends.info(
            "ensureReady requested dictation=\(dictation, privacy: .public) polishing=\(polishing, privacy: .public)"
        )
        var tasks: [Task<Void, Error>] = []
        if dictation {
            tasks.append(singleFlightEnsureTask(for: BackendCatalog.speechd))
        }
        if polishing {
            tasks.append(singleFlightEnsureTask(for: BackendCatalog.polishd))
        }
        for task in tasks {
            try await awaitEnsureReadyTask(task)
        }
    }

    /// Returns the in-flight ensure task for the backend, or starts one. Each
    /// backend has its own slot so concurrent callers join per-backend work
    /// and requests for different backends never block or swallow each other.
    private func singleFlightEnsureTask(for spec: ManagedBackendSpec) -> Task<Void, Error> {
        if spec.id == BackendCatalog.speechd.id, let dictationEnsureTask {
            return dictationEnsureTask
        }
        if spec.id == BackendCatalog.polishd.id, let polishingEnsureTask {
            return polishingEnsureTask
        }
        let task = Task { @MainActor in
            defer { self.clearEnsureTask(for: spec) }
            do {
                try await self.ensureReady(spec)
                Log.backends.info("\(spec.displayName, privacy: .public) ensure finished ready")
            } catch is CancellationError {
                Log.backends.info("\(spec.displayName, privacy: .public) ensure cancelled")
                throw CancellationError()
            } catch {
                Log.backends.error(
                    "\(spec.displayName, privacy: .public) ensure failed: \(error.localizedDescription, privacy: .public)"
                )
                throw error
            }
        }
        if spec.id == BackendCatalog.speechd.id {
            dictationEnsureTask = task
        } else {
            polishingEnsureTask = task
        }
        return task
    }

    private func clearEnsureTask(for spec: ManagedBackendSpec) {
        if spec.id == BackendCatalog.speechd.id {
            dictationEnsureTask = nil
        } else {
            polishingEnsureTask = nil
        }
    }

    private func awaitEnsureReadyTask(_ task: Task<Void, Error>) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // The cancel hop below runs on the main actor after this
                // closure, so a cancel that landed earlier is only visible here.
                guard !Task.isCancelled else {
                    // A superseded caller can arrive cancelled with the task
                    // it just created; with nobody else waiting, stop it.
                    if ensureWaiters[task]?.isEmpty ?? true {
                        cancelAndResumeAfterUnwinding(task, continuation)
                    } else {
                        continuation.resume(throwing: CancellationError())
                    }
                    return
                }
                ensureWaiters[task, default: [:]][waiterID] = continuation
                Task { @MainActor in
                    let result = await task.result
                    self.resumeEnsureWaiter(waiterID, of: task, with: result)
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.cancelEnsureWaiter(waiterID, of: task)
            }
        }
    }

    private func resumeEnsureWaiter(
        _ waiterID: UUID,
        of task: Task<Void, Error>,
        with result: Result<Void, Error>
    ) {
        guard let continuation = ensureWaiters[task]?.removeValue(forKey: waiterID) else { return }
        if ensureWaiters[task]?.isEmpty == true {
            ensureWaiters[task] = nil
        }
        continuation.resume(with: result)
    }

    private func cancelEnsureWaiter(_ waiterID: UUID, of task: Task<Void, Error>) {
        guard let continuation = ensureWaiters[task]?.removeValue(forKey: waiterID) else { return }
        guard ensureWaiters[task]?.isEmpty == true else {
            continuation.resume(throwing: CancellationError())
            Log.backends.info("ensure waiter cancelled; the shared ensure keeps running for its other waiters")
            return
        }
        ensureWaiters[task] = nil
        cancelAndResumeAfterUnwinding(task, continuation)
    }

    /// The last waiter cancels the shared task and throws only once it has
    /// unwound, so a caller that sees `CancellationError` also sees the status
    /// the unwinding set (`.stopped`), not the `.preparingModel` it replaces
    /// (#1611).
    private func cancelAndResumeAfterUnwinding(
        _ task: Task<Void, Error>,
        _ continuation: CheckedContinuation<Void, Error>
    ) {
        task.cancel()
        Task { @MainActor in
            _ = await task.result
            continuation.resume(throwing: CancellationError())
        }
    }

    func stopAll() async {
        let cancelledDictationEnsure = await cancelEnsureTaskAndAwaitCompletion(for: BackendCatalog.speechd)
        let cancelledPolishingEnsure = await cancelEnsureTaskAndAwaitCompletion(for: BackendCatalog.polishd)
        let hadDictationSupervisor = speechdSupervisor != nil
        let hadPolishingSupervisor = polishdSupervisor != nil
        await speechdSupervisor?.stop()
        await polishdSupervisor?.stop()
        // Drop the supervisors, not just stop them: launch arguments are
        // captured at supervisor creation, so a kept supervisor would relaunch
        // with stale settings — field-hit 2026-07-17: changing a launch
        // setting and toggling Managed → External → Managed silently kept the
        // old argv.
        speechdSupervisor = nil
        speechdLaunchedModel = nil
        polishdSupervisor = nil
        speechdStateMirrorTask?.cancel()
        speechdStateMirrorTask = nil
        polishdStateMirrorTask?.cancel()
        polishdStateMirrorTask = nil
        if cancelledDictationEnsure || hadDictationSupervisor {
            setStatus(.stopped, for: BackendCatalog.speechd)
        }
        if cancelledPolishingEnsure || hadPolishingSupervisor {
            setStatus(.stopped, for: BackendCatalog.polishd)
        }
    }

    func stopDictation() async {
        await stopBackend(BackendCatalog.speechd)
    }

    func stopPolishing() async {
        // Stop only the polishing supervisor: speechd (dictation) keeps running
        // and its state mirror is left intact.
        await stopBackend(BackendCatalog.polishd)
    }

    /// One backend's stop, shared by `stopDictation` / `stopPolishing` and by
    /// the download Cancel button. `forceStoppedStatus` pins `.stopped` even
    /// when there was nothing to cancel or stop, for callers that already tore
    /// the ensure task down themselves and must not leave a stale status
    /// behind.
    private func stopBackend(
        _ spec: ManagedBackendSpec,
        forceStoppedStatus: Bool = false
    ) async {
        let cancelledEnsure = await cancelEnsureTaskAndAwaitCompletion(for: spec)
        let supervisor = supervisorIfCreated(for: spec)
        await supervisor?.stop()
        // See stopAll(): drop the supervisor so the next ensure rebuilds the
        // launch arguments from the current settings providers.
        setSupervisor(nil, for: spec)
        cancelStateMirrorTask(for: spec)
        if forceStoppedStatus || cancelledEnsure || supervisor != nil {
            setStatus(.stopped, for: spec)
        }
    }

    func pauseModelDownload(for spec: ManagedBackendSpec) async {
        guard case .preparingModel = status(for: spec) else {
            Log.backends.info(
                "\(spec.displayName, privacy: .public) download pause ignored: no download in flight"
            )
            return
        }
        Log.backends.info("\(spec.displayName, privacy: .public) model download pause requested")
        // Latched across the cancellation so prepareModel's unwinding lands on
        // .pausedModelDownload rather than flashing .stopped through the status
        // stream (the Settings row and the onboarding wizard both mirror it).
        pauseRequestedBackendIDs.insert(spec.id)
        // Same discipline as stopPolishing(): the ensure task must finish
        // unwinding before anything else touches this repo's cache (PR #99).
        let cancelledEnsure = await cancelEnsureTaskAndAwaitCompletion(for: spec)
        pauseRequestedBackendIDs.remove(spec.id)

        guard cancelledEnsure, case .pausedModelDownload(let progress) = status(for: spec) else {
            // The download finished while the click was in flight, so there is
            // nothing to resume; unwind to a plain stop instead of leaving the
            // backend half-started.
            Log.backends.info(
                "\(spec.displayName, privacy: .public) download pause arrived after the download ended; stopping instead"
            )
            await stopBackend(spec, forceStoppedStatus: true)
            return
        }
        Log.backends.info(
            "\(spec.displayName, privacy: .public) model download paused at \(progress.downloadedBytes, privacy: .public) bytes"
        )
    }

    func cancelModelDownload(for spec: ManagedBackendSpec) async {
        Log.backends.info("\(spec.displayName, privacy: .public) model download cancel requested")
        // The download being cancelled, which the selection may have moved
        // away from since it started. Read it before the stop clears it.
        let interrupted = spec.id == BackendCatalog.speechd.id ? speechdPreparingModel : nil
        // Stop first and await the unwinding: discarding resume data while a
        // downloader is still live would race the transfer that owns it.
        await stopBackend(spec, forceStoppedStatus: true)
        // nil falls back to the current selection.
        modelPreparer.discardPartialDownloads(
            for: modelPreparationRequest(for: spec, speechModel: interrupted)
        )
        if spec.id == BackendCatalog.speechd.id { speechdPreparingModel = nil }
        Log.backends.info(
            "\(spec.displayName, privacy: .public) model download cancelled; in-flight file discarded"
        )
    }

    private func supervisorIfCreated(for spec: ManagedBackendSpec) -> (any ManagedBackendSupervising)? {
        spec.id == BackendCatalog.speechd.id ? speechdSupervisor : polishdSupervisor
    }

    private func setSupervisor(_ supervisor: (any ManagedBackendSupervising)?, for spec: ManagedBackendSpec) {
        if spec.id == BackendCatalog.speechd.id {
            speechdSupervisor = supervisor
            if supervisor == nil {
                speechdLaunchedModel = nil
                speechdLaunchedLocalCheckpoint = nil
            }
        } else {
            polishdSupervisor = supervisor
        }
    }

    private func cancelStateMirrorTask(for spec: ManagedBackendSpec) {
        if spec.id == BackendCatalog.speechd.id {
            speechdStateMirrorTask?.cancel()
            speechdStateMirrorTask = nil
        } else {
            polishdStateMirrorTask?.cancel()
            polishdStateMirrorTask = nil
        }
    }

    /// Cancels the in-flight ensure task AND waits for it to finish unwinding.
    /// Returning before it completes let a new ensure start while the old
    /// one's model-download process was still terminating — two downloaders
    /// writing the same HF cache blob corrupt the partial file and force a
    /// restart (field finding: inflated "6 GB / 3.3 GB" progress, PR #99).
    private func cancelEnsureTaskAndAwaitCompletion(for spec: ManagedBackendSpec) async -> Bool {
        let task: Task<Void, Error>?
        if spec.id == BackendCatalog.speechd.id {
            task = dictationEnsureTask
        } else {
            task = polishingEnsureTask
        }
        guard let task else { return false }
        task.cancel()
        _ = try? await task.value
        return true
    }

    func status(for spec: ManagedBackendSpec) -> ManagedBackendStatus {
        switch spec.id {
        case BackendCatalog.speechd.id:
            return speechdStatus
        case BackendCatalog.polishd.id:
            return polishdStatus
        default:
            return .failed(summary: "Unknown managed backend '\(spec.id)'.", detail: nil)
        }
    }

    func recentOutput(for spec: ManagedBackendSpec) -> [String] {
        switch spec.id {
        case BackendCatalog.speechd.id:
            return speechdSupervisor?.recentOutput ?? []
        case BackendCatalog.polishd.id:
            return polishdSupervisor?.recentOutput ?? []
        default:
            return []
        }
    }

    func processID(for spec: ManagedBackendSpec) -> pid_t? {
        switch spec.id {
        case BackendCatalog.speechd.id:
            return speechdSupervisor?.processID
        case BackendCatalog.polishd.id:
            return polishdSupervisor?.processID
        default:
            return nil
        }
    }

    private func ensureReady(_ spec: ManagedBackendSpec) async throws {
        // One snapshot per launch: the selection can change while the model
        // downloads, and the downloader and the helper argv must not disagree.
        let speechModel = spec.id == BackendCatalog.speechd.id ? speechModelProvider() : nil
        let localCheckpoint = spec.id == BackendCatalog.speechd.id ? localSpeechCheckpointProvider() : nil

        let launchedForAnotherModel = spec.id == BackendCatalog.speechd.id
            && supervisorIfCreated(for: spec) != nil
            && (speechdLaunchedModel != speechModel || speechdLaunchedLocalCheckpoint != localCheckpoint)
        if isReady(spec), !launchedForAnotherModel {
            setStatus(.ready, for: spec)
            return
        }
        if launchedForAnotherModel {
            // A supervisor keeps the argv it was created with, whether it is
            // running or kept after a failed start, so a new selection needs a
            // new one. Stop it here rather than through stopDictation(), which
            // would cancel and await the ensure task this call is running inside.
            await stopSupervisorKeepingEnsureTask(for: spec)
        }

        try await prepareModel(for: spec, speechModel: speechModel, localCheckpoint: localCheckpoint)
        try checkCancellationLeavingStopped(spec)

        // A supervisor that is launching, restarting or running owns the
        // port's likely occupant: its own helper, which binds while the model
        // is checked and which the defense would call foreign.
        if spec.id == BackendCatalog.speechd.id,
           !Self.ownsLiveProcess(supervisorIfCreated(for: spec))
        {
            let outcome = await legacyPortDefense.clearLegacyOccupantIfNeeded(port: spec.port)
            if case .occupiedByOther = outcome {
                let summary = "\(spec.displayName) port already in use; refusing to adopt an existing backend process."
                setStatus(.failed(summary: summary, detail: nil), for: spec)
                throw ManagedBackendManagerError.backendFailed(
                    name: spec.displayName,
                    summary: summary,
                    detail: nil
                )
            }
        }

        setStatus(.starting, for: spec)
        try checkCancellationLeavingStopped(spec)
        let supervisor = supervisor(for: spec, speechModel: speechModel, localCheckpoint: localCheckpoint)
        do {
            try await startAndWaitUntilReady(supervisor, spec: spec)
        } catch where Task.isCancelled {
            // Nobody waits for this helper any more: stop it, so `.stopped`
            // is true.
            await stopSupervisorKeepingEnsureTask(for: spec)
            setStatus(.stopped, for: spec)
            Log.backends.info("\(spec.displayName, privacy: .public) start cancelled; helper stopped")
            throw CancellationError()
        }
    }

    /// A cancel that lands between the phases of `ensureReady` leaves
    /// `.stopped`, not the last phase's status (#1614). A pause caught in the
    /// download sets `.pausedModelDownload` there; one that lands here found
    /// the download done, and `pauseModelDownload` stops the backend.
    private func checkCancellationLeavingStopped(_ spec: ManagedBackendSpec) throws {
        guard Task.isCancelled else { return }
        setStatus(.stopped, for: spec)
        throw CancellationError()
    }

    private static func ownsLiveProcess(_ supervisor: (any ManagedBackendSupervising)?) -> Bool {
        switch supervisor?.state {
        case .launching, .waitingForReady, .running, .restarting:
            return true
        case .idle, .stopped, .failed, nil:
            return false
        }
    }

    /// `stopBackend` without the ensure-task cancellation, for a caller that is
    /// itself the ensure task.
    private func stopSupervisorKeepingEnsureTask(for spec: ManagedBackendSpec) async {
        await supervisorIfCreated(for: spec)?.stop()
        setSupervisor(nil, for: spec)
        cancelStateMirrorTask(for: spec)
    }

    private func prepareModel(
        for spec: ManagedBackendSpec,
        speechModel: SpeechModelOption?,
        localCheckpoint: SpeechLocalCheckpointOverride? = nil
    ) async throws {
        if spec.id == BackendCatalog.speechd.id, let localCheckpoint {
            do {
                try localCheckpoint.validate()
                speechdPreparingModel = nil
                return
            } catch {
                setStatus(.failed(summary: error.localizedDescription, detail: nil), for: spec)
                throw error
            }
        }
        let request = modelPreparationRequest(for: spec, speechModel: speechModel)
        setStatus(
            .preparingModel(progress: ModelDownloadProgress(downloadedBytes: 0, totalBytes: nil)),
            for: spec
        )
        if spec.id == BackendCatalog.speechd.id {
            speechdPreparingModel = speechModel ?? speechModelProvider()
        }
        do {
            try await modelPreparer.prepare(request) { [weak self] progress in
                guard let self else { return }
                self.setStatus(.preparingModel(progress: progress), for: spec)
            }
            if spec.id == BackendCatalog.speechd.id { speechdPreparingModel = nil }
        } catch is CancellationError {
            // A pause cancels this task too, but keeps the bytes and the last
            // progress reading so the row stays on its bar instead of resetting
            // to "Stopped".
            if pauseRequestedBackendIDs.contains(spec.id),
               case .preparingModel(let progress) = status(for: spec)
            {
                setStatus(.pausedModelDownload(progress: progress), for: spec)
            } else {
                setStatus(.stopped, for: spec)
            }
            throw CancellationError()
        } catch {
            let summary = error.localizedDescription.trimmed.isEmpty
                ? "Model download failed."
                : error.localizedDescription
            let detail = (error as? ModelDownloadError)?.technicalDetails
            setStatus(.failed(summary: summary, detail: detail), for: spec)
            throw ManagedBackendManagerError.backendFailed(
                name: spec.displayName,
                summary: summary,
                detail: detail
            )
        }
    }

    private func startAndWaitUntilReady(
        _ supervisor: any ManagedBackendSupervising,
        spec: ManagedBackendSpec
    ) async throws {
        let updates = supervisor.stateUpdates
        await supervisor.start()
        // The stream carries only later transitions, and start() does nothing
        // for a supervisor already active. One that became ready while the
        // model was being checked would never be reported again (#1305).
        if supervisor.state == .running {
            mirrorSupervisorState(.running, for: spec)
            return
        }

        for await state in updates {
            switch state {
            case .launching, .waitingForReady, .restarting:
                mirrorSupervisorState(state, for: spec)
            case .running:
                mirrorSupervisorState(state, for: spec)
                return
            case .failed(let summary, let detail):
                mirrorSupervisorState(state, for: spec)
                throw ManagedBackendManagerError.backendFailed(
                    name: spec.displayName,
                    summary: summary,
                    detail: detail
                )
            case .stopped:
                let message = "\(spec.displayName) stopped before it became ready."
                setStatus(.failed(summary: message, detail: nil), for: spec)
                throw ManagedBackendManagerError.backendFailed(
                    name: spec.displayName,
                    summary: message,
                    detail: nil
                )
            case .idle:
                break
            }
        }

        // The stream also ends when the ensure is cancelled; its caller
        // sets the status then.
        try Task.checkCancellation()
        let message = "\(spec.displayName) stopped reporting status before it became ready."
        setStatus(.failed(summary: message, detail: nil), for: spec)
        throw ManagedBackendManagerError.backendFailed(
            name: spec.displayName,
            summary: message,
            detail: nil
        )
    }

    private func supervisor(
        for spec: ManagedBackendSpec,
        speechModel: SpeechModelOption?,
        localCheckpoint: SpeechLocalCheckpointOverride? = nil
    ) -> any ManagedBackendSupervising {
        switch spec.id {
        case BackendCatalog.speechd.id:
            if let speechdSupervisor {
                startStateMirrorIfNeeded(supervisor: speechdSupervisor, spec: spec)
                return speechdSupervisor
            }
            let supervisor = supervisorFactory(
                configuration(for: spec, speechModel: speechModel, localCheckpoint: localCheckpoint)
            )
            speechdSupervisor = supervisor
            speechdLaunchedModel = speechModel
            speechdLaunchedLocalCheckpoint = localCheckpoint
            startStateMirrorIfNeeded(supervisor: supervisor, spec: spec)
            return supervisor
        case BackendCatalog.polishd.id:
            if let polishdSupervisor {
                startStateMirrorIfNeeded(supervisor: polishdSupervisor, spec: spec)
                return polishdSupervisor
            }
            let supervisor = supervisorFactory(
                configuration(for: spec, speechModel: speechModel)
            )
            polishdSupervisor = supervisor
            startStateMirrorIfNeeded(supervisor: supervisor, spec: spec)
            return supervisor
        default:
            preconditionFailure("Unknown managed backend '\(spec.id)'.")
        }
    }

    private func configuration(
        for spec: ManagedBackendSpec,
        speechModel: SpeechModelOption?,
        localCheckpoint: SpeechLocalCheckpointOverride? = nil
    ) -> BackendProcessConfiguration {
        BackendProcessConfiguration(
            name: spec.displayName,
            executableURL: executableURL(for: spec),
            arguments: arguments(for: spec, speechModel: speechModel, localCheckpoint: localCheckpoint),
            environment: processEnvironment(),
            readinessURL: URL(string: "http://127.0.0.1:\(spec.port)/health")!,
            readinessTimeout: readinessTimeout(for: spec),
            // Both helpers name their pid on /health (#1760, #1786).
            readinessReportsOwnerPID: true
        )
    }

    private func executableURL(for spec: ManagedBackendSpec) -> URL {
        // Packaged app: Contents/MacOS next to the main binary (where
        // package_app.sh copies both helpers).
        if let auxiliary = Bundle.main.url(forAuxiliaryExecutable: spec.executableName) {
            return auxiliary
        }
        // Dev runs outside a packaged bundle: sibling of the main binary.
        return (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .deletingLastPathComponent()
            .appendingPathComponent(spec.executableName)
    }

    private func arguments(
        for spec: ManagedBackendSpec,
        speechModel: SpeechModelOption?,
        localCheckpoint: SpeechLocalCheckpointOverride? = nil
    ) -> [String] {
        let parentPID = "\(Darwin.getpid())"
        switch spec.id {
        case BackendCatalog.speechd.id:
            if let localCheckpoint {
                var args = [
                    "--model-dir",
                    localCheckpoint.directoryPath,
                    "--engine",
                    localCheckpoint.engine.rawValue,
                    "--port",
                    "\(spec.port)",
                    "--parent-pid",
                    parentPID,
                    "--cache-limit-mb",
                    "\(Self.speechdCacheLimitMB)",
                ]
                if let delayMs = localCheckpoint.transcriptionDelayMs {
                    args.append(contentsOf: ["--transcription-delay-ms", "\(delayMs)"])
                }
                if localCheckpoint.engine == .cohere, let mode = localCheckpoint.transcriptMode {
                    args.append(contentsOf: ["--transcript-mode", mode])
                }
                return args
            }
            let option = speechModel ?? speechModelProvider()
            return [
                "--model",
                option.repoID,
                "--model-revision",
                option.revision,
                "--engine",
                option.engine.rawValue,
                "--port",
                "\(spec.port)",
                "--parent-pid",
                parentPID,
                "--cache-limit-mb",
                "\(Self.speechdCacheLimitMB)",
            ]
        case BackendCatalog.polishd.id:
            let repoID = polishingModelProvider()
            var arguments = [
                "--model",
                repoID,
                "--port",
                "\(spec.port)",
                "--parent-pid",
                parentPID,
            ]
            // Load exactly the snapshot we downloaded. Without this the helper
            // resolves the repo's main ref, which can point at a revision we
            // never fetched (upstream index rewrite, 2026-07-14).
            if let revision = PolishModelCatalog.option(forRepoID: repoID)?.revision {
                arguments.append(contentsOf: ["--model-revision", revision])
            }
            return arguments
        default:
            return []
        }
    }

    private func modelPreparationRequest(
        for spec: ManagedBackendSpec,
        speechModel: SpeechModelOption?
    ) -> ModelPreparationRequest {
        // Keep these include patterns in sync with:
        // - mlx-audio-swift's VoxtralRealtimeModel.fromDirectory loader:
        //   config.json, every model*.safetensors file, and tekken.json.
        //   The index is included so sharded revisions remain complete.
        //   NemotronASRModel.fromDirectory reads config.json and the
        //   safetensors only — its vocabulary is inside config.json — so the
        //   same list covers both speech engines.
        // - PolishHelper's loader (MLXLLM loadContainer + AutoTokenizer):
        //   config.json, generation_config.json, model*.safetensors,
        //   tokenizer.json/tokenizer_config.json, chat template *.jinja —
        //   the list below is a superset kept identical to the old mlx-lm
        //   one so existing HF snapshots stay valid.
        switch spec.id {
        case BackendCatalog.speechd.id:
            let option = speechModel ?? speechModelProvider()
            return ModelPreparationRequest(
                backendID: spec.id,
                displayName: spec.displayName,
                repoID: option.repoID,
                revision: option.revision,
                includePatterns: [
                    "config.json",
                    "tekken.json",
                    "tokenizer*.json",
                    "model*.safetensors",
                    "model.safetensors.index.json",
                ]
            )
        case BackendCatalog.polishd.id:
            let repoID = polishingModelProvider()
            return ModelPreparationRequest(
                backendID: spec.id,
                displayName: spec.displayName,
                repoID: repoID,
                revision: PolishModelCatalog.option(forRepoID: repoID)?.revision,
                includePatterns: [
                    "*.json",
                    "model*.safetensors",
                    "*.py",
                    "tokenizer.model",
                    "*.tiktoken",
                    "tiktoken.model",
                    "*.txt",
                    "*.jsonl",
                    "*.jinja",
                ]
            )
        default:
            preconditionFailure("Unknown managed backend '\(spec.id)'.")
        }
    }

    private func processEnvironment() -> [String: String] {
        Self.helperEnvironment(inherited: ProcessInfo.processInfo.environment)
    }

    static func helperEnvironment(
        inherited: [String: String],
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String: String] {
        var environment: [String: String] = [:]
        for key in ["PATH", "HOME"] {
            if let value = inherited[key] {
                environment[key] = value
            }
        }
        // The cache HFModelDownloader filled, which honours HF_HUB_CACHE and
        // HF_HOME. Both helpers read HF_HUB_CACHE first; without it they would
        // look in the default cache whatever the app downloaded to.
        environment["HF_HUB_CACHE"] = HFModelDownloader.defaultCacheRoot(environment: inherited, home: home).path
        return environment
    }

    private func readinessTimeout(for spec: ManagedBackendSpec) -> Duration {
        switch spec.id {
        case BackendCatalog.speechd.id:
            // Model weights are downloaded by prepareModel before the helper
            // spawns; /health waits only on strict model load + Metal setup.
            return .seconds(300)
        case BackendCatalog.polishd.id:
            // Model weights are downloaded by prepareModel before the helper
            // spawns; /health waits only on model load + first Metal JIT
            // compile (seconds, not minutes).
            return .seconds(300)
        default:
            return .seconds(600)
        }
    }

    private func isReady(_ spec: ManagedBackendSpec) -> Bool {
        switch spec.id {
        case BackendCatalog.speechd.id:
            return speechdSupervisor?.state == .running
        case BackendCatalog.polishd.id:
            return polishdSupervisor?.state == .running
        default:
            return false
        }
    }

    private func startStateMirrorIfNeeded(
        supervisor: any ManagedBackendSupervising,
        spec: ManagedBackendSpec
    ) {
        switch spec.id {
        case BackendCatalog.speechd.id:
            guard speechdStateMirrorTask == nil else { return }
            speechdStateMirrorTask = makeStateMirrorTask(supervisor: supervisor, spec: spec)
        case BackendCatalog.polishd.id:
            guard polishdStateMirrorTask == nil else { return }
            polishdStateMirrorTask = makeStateMirrorTask(supervisor: supervisor, spec: spec)
        default:
            break
        }
    }

    private func makeStateMirrorTask(
        supervisor: any ManagedBackendSupervising,
        spec: ManagedBackendSpec
    ) -> Task<Void, Never> {
        Task { @MainActor [weak self, supervisor, spec] in
            for await state in supervisor.stateUpdates {
                guard let self, !Task.isCancelled else { return }
                self.mirrorSupervisorState(state, for: spec)
            }
        }
    }

    private func mirrorSupervisorState(
        _ state: BackendProcessSupervisor.State,
        for spec: ManagedBackendSpec
    ) {
        switch state {
        case .idle:
            break
        case .launching, .waitingForReady, .restarting:
            setStatus(.starting, for: spec)
        case .running:
            setStatus(.ready, for: spec)
        case .failed(let summary, let detail):
            setStatus(.failed(summary: summary, detail: detail), for: spec)
        case .stopped:
            setStatus(.stopped, for: spec)
        }
    }

    private func setStatus(_ status: ManagedBackendStatus, for spec: ManagedBackendSpec) {
        switch spec.id {
        case BackendCatalog.speechd.id:
            speechdStatus = status
        case BackendCatalog.polishd.id:
            polishdStatus = status
        default:
            break
        }
        #if DEBUG
        debugStatusChangeSink?(spec, status)
        #endif
        let update = ManagedBackendStatusUpdate(spec: spec, status: status)
        for continuation in statusUpdateContinuations.values {
            continuation.yield(update)
        }
    }
}
