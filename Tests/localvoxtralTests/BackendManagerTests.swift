import Darwin
import Foundation
import Synchronization
import XCTest
import localvoxtralTestSupport
@testable import localvoxtral

@MainActor
final class BackendManagerTests: XCTestCase {
    /// The helpers load weights from the cache the downloader wrote them to,
    /// however the app's environment names it.
    func testHelpersLookForModelsInTheCacheTheDownloaderFilled() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        for inherited in [
            ["HF_HUB_CACHE": "/custom/hub", "HF_HOME": "/ignored"],
            ["HF_HOME": "/custom/hf"],
            [:],
        ] {
            let downloadedTo = HFModelDownloader.defaultCacheRoot(environment: inherited, home: home).path
            let helper = BackendManager.helperEnvironment(inherited: inherited, home: home)
            XCTAssertEqual(helper["HF_HUB_CACHE"], downloadedTo, "app environment: \(inherited)")
            XCTAssertNil(helper["HF_HOME"], "HF_HUB_CACHE alone names the cache")
        }
    }

    func testSpeechdConfigurationUsesBundlePathPinnedModelRevisionAndHFFileSet() async throws {
        let modelPreparer = FakeModelPreparer()
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        try await manager.ensureReady(dictation: true, polishing: false)

        XCTAssertEqual(modelPreparer.prepareCalls.map(\.backendID), [BackendCatalog.speechd.id])
        XCTAssertEqual(supervisorFactory.createdConfigurations.map(\.name), [BackendCatalog.speechd.displayName])
        XCTAssertEqual(manager.speechdStatus, .ready)

        let option = SpeechModelCatalog.defaultOption
        XCTAssertEqual(modelPreparer.prepareCalls.count, 1)
        let request = try XCTUnwrap(modelPreparer.prepareCalls.first)
        XCTAssertEqual(request.repoID, option.repoID)
        XCTAssertEqual(request.revision, option.revision)
        XCTAssertEqual(
            request.includePatterns,
            [
                "config.json",
                "tekken.json",
                "tokenizer*.json",
                "model*.safetensors",
                "model.safetensors.index.json",
            ]
        )

        XCTAssertEqual(supervisorFactory.createdConfigurations.count, 1)
        let configuration = try XCTUnwrap(supervisorFactory.createdConfigurations.first)
        XCTAssertEqual(configuration.executableURL.lastPathComponent, "localvoxtral-speechd")
        XCTAssertFalse(configuration.executableURL.path.contains("backends"))
        XCTAssertEqual(configuration.readinessURL.absoluteString, "http://127.0.0.1:8471/health")
        XCTAssertTrue(configuration.arguments.contains("--parent-pid"))
        let modelIndex = try XCTUnwrap(configuration.arguments.firstIndex(of: "--model"))
        XCTAssertEqual(configuration.arguments[modelIndex + 1], option.repoID)
        let revisionIndex = try XCTUnwrap(
            configuration.arguments.firstIndex(of: "--model-revision")
        )
        XCTAssertEqual(configuration.arguments[revisionIndex + 1], option.revision)
        // The step cadence is the helper's own default, so its flag is omitted.
        XCTAssertFalse(configuration.arguments.contains("--step-ms"))
    }

    func testSpeechdDownloadsAndLaunchesTheSelectedCatalogModel() async throws {
        let modelPreparer = FakeModelPreparer()
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let selected = try XCTUnwrap(
            SpeechModelCatalog.option(
                forRepoID: "mlx-community/nemotron-3.5-asr-streaming-0.6b-8bit"
            )
        )
        let manager = makeManager(
            modelPreparer: modelPreparer,
            speechModelProvider: { selected },
            supervisorFactory: supervisorFactory
        )

        try await manager.ensureReady(dictation: true, polishing: false)

        let request = try XCTUnwrap(modelPreparer.prepareCalls.first)
        XCTAssertEqual(request.repoID, selected.repoID)
        XCTAssertEqual(request.revision, selected.revision)
        let configuration = try XCTUnwrap(supervisorFactory.createdConfigurations.first)
        let modelIndex = try XCTUnwrap(configuration.arguments.firstIndex(of: "--model"))
        XCTAssertEqual(configuration.arguments[modelIndex + 1], selected.repoID)
        let revisionIndex = try XCTUnwrap(
            configuration.arguments.firstIndex(of: "--model-revision")
        )
        XCTAssertEqual(configuration.arguments[revisionIndex + 1], selected.revision)
    }

    /// A supervisor captures its argv once, so a model change under a running
    /// helper must stop it and relaunch — otherwise the next dictation attaches
    /// to the previous checkpoint.
    func testSpeechdRelaunchesWhenTheSelectedModelChangesUnderARunningHelper() async throws {
        let modelPreparer = FakeModelPreparer()
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let first = SpeechModelCatalog.defaultOption
        let second = try XCTUnwrap(
            SpeechModelCatalog.option(
                forRepoID: "mlx-community/nemotron-3.5-asr-streaming-0.6b-8bit"
            )
        )
        let selected = SpeechModelBox(first)
        let manager = makeManager(
            modelPreparer: modelPreparer,
            speechModelProvider: { selected.value },
            supervisorFactory: supervisorFactory
        )

        try await manager.ensureReady(dictation: true, polishing: false)
        selected.value = second
        try await manager.ensureReady(dictation: true, polishing: false)

        XCTAssertEqual(modelPreparer.prepareCalls.map(\.repoID), [first.repoID, second.repoID])
        XCTAssertEqual(supervisorFactory.createdConfigurations.count, 2)
        let relaunch = supervisorFactory.createdConfigurations[1].arguments
        let modelIndex = try XCTUnwrap(relaunch.firstIndex(of: "--model"))
        XCTAssertEqual(relaunch[modelIndex + 1], second.repoID)
    }

    /// A helper that failed to start is kept for a retry, but its argv still
    /// names the model it was launched for. After a model change the retry
    /// must launch the new selection, not restart the old supervisor.
    func testSpeechdRetryAfterAFailedLaunchUsesTheNewlySelectedModel() async throws {
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [
            .failed(summary: "crashed", detail: nil),
        ]
        let first = SpeechModelCatalog.defaultOption
        let second = try XCTUnwrap(
            SpeechModelCatalog.option(
                forRepoID: "mlx-community/nemotron-3.5-asr-streaming-0.6b-8bit"
            )
        )
        let selected = SpeechModelBox(first)
        let manager = makeManager(
            speechModelProvider: { selected.value },
            supervisorFactory: supervisorFactory
        )

        _ = try? await manager.ensureReady(dictation: true, polishing: false)
        selected.value = second
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        try await manager.ensureReady(dictation: true, polishing: false)

        XCTAssertEqual(supervisorFactory.createdConfigurations.count, 2)
        let retry = try XCTUnwrap(supervisorFactory.createdConfigurations.last).arguments
        let modelIndex = try XCTUnwrap(retry.firstIndex(of: "--model"))
        XCTAssertEqual(retry[modelIndex + 1], second.repoID)
    }

    /// Cancel discards the download it interrupts. If the selection changed
    /// while that download ran, the selected model is not the one whose
    /// partial bytes are on disk.
    func testCancelDiscardsTheInFlightModelNotTheNewSelection() async throws {
        let modelPreparer = FakeModelPreparer(suspendBackendIDs: [BackendCatalog.speechd.id])
        let first = SpeechModelCatalog.defaultOption
        let second = try XCTUnwrap(
            SpeechModelCatalog.option(
                forRepoID: "mlx-community/nemotron-3.5-asr-streaming-0.6b-8bit"
            )
        )
        let selected = SpeechModelBox(first)
        let manager = makeManager(
            modelPreparer: modelPreparer,
            speechModelProvider: { selected.value },
            supervisorFactory: FakeSupervisorFactory()
        )

        let ensure = Task { @MainActor in
            try await manager.ensureReady(dictation: true, polishing: false)
        }
        await modelPreparer.waitUntilPrepareStarted()
        selected.value = second

        await manager.cancelModelDownload(for: BackendCatalog.speechd)

        XCTAssertEqual(modelPreparer.discardedRepoIDs, [first.repoID])
        XCTAssertEqual(manager.speechdStatus, .stopped)
        _ = try? await ensure.value
    }

    /// The counterpart: an unchanged selection must not restart anything.
    func testSpeechdKeepsRunningWhenTheSelectedModelIsUnchanged() async throws {
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let manager = makeManager(supervisorFactory: supervisorFactory)

        try await manager.ensureReady(dictation: true, polishing: false)
        try await manager.ensureReady(dictation: true, polishing: false)

        XCTAssertEqual(supervisorFactory.createdConfigurations.count, 1)
    }

    /// The cap is fixed (#690): no setting feeds it, so every launch passes the
    /// same `--cache-limit-mb` after the model / revision / port / parent-pid.
    func testSpeechdLaunchesWithTheFixedCacheLimit() async throws {
        let option = SpeechModelCatalog.defaultOption
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let manager = makeManager(supervisorFactory: supervisorFactory)

        try await manager.ensureReady(dictation: true, polishing: false)

        let configuration = try XCTUnwrap(
            supervisorFactory.createdConfigurations
                .first { $0.name == BackendCatalog.speechd.displayName }
        )
        XCTAssertEqual(
            configuration.arguments,
            [
                "--model", option.repoID,
                "--model-revision", option.revision,
                "--engine", option.engine.rawValue,
                "--port", "8471",
                "--parent-pid", "\(Darwin.getpid())",
                "--cache-limit-mb", "\(BackendManager.speechdCacheLimitMB)",
            ]
        )
    }

    /// Regression: launch arguments are captured at supervisor creation, so a
    /// stop must DROP the supervisor — a kept one would relaunch with stale
    /// settings (field-hit 2026-07-17: changing a launch setting and toggling
    /// Managed → External → Managed silently kept the old argv). Speechd's only
    /// setting in its argv is the model, which `ensureReady` compares on its
    /// own, so polishd's model carries the check.
    func testStopAllDropsSupervisorsSoNextEnsureRebuildsArguments() async throws {
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let polishingModel = PolishingModelBox(SettingsStore.defaultLLMPolishingModel)
        let manager = makeManager(
            polishingModelProvider: { polishingModel.value },
            supervisorFactory: supervisorFactory
        )

        try await manager.ensureReady(dictation: false, polishing: true)
        await manager.stopAll()
        polishingModel.value = "example/new-polishing-model"
        try await manager.ensureReady(dictation: false, polishing: true)

        let configurations = supervisorFactory.createdConfigurations
            .filter { $0.name == BackendCatalog.polishd.displayName }
        XCTAssertEqual(
            configurations.count, 2,
            "stopAll must drop the supervisors so the next ensure rebuilds them"
        )
        XCTAssertEqual(
            Array(try XCTUnwrap(configurations.last).arguments.prefix(2)),
            ["--model", "example/new-polishing-model"]
        )
    }

    func testPolishingFlagControlsWhetherPolishdIsTouched() async throws {
        let modelPreparer = FakeModelPreparer()
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        try await manager.ensureReady(dictation: true, polishing: false)
        XCTAssertEqual(supervisorFactory.createdConfigurations.map(\.name), [BackendCatalog.speechd.displayName])
        XCTAssertEqual(modelPreparer.prepareCalls.map(\.backendID), [BackendCatalog.speechd.id])
        XCTAssertEqual(manager.speechdStatus, .ready)
        XCTAssertEqual(manager.polishdStatus, .stopped)

        try await manager.ensureReady(dictation: true, polishing: true)
        // Set + count, not positional (concurrent ensure tasks): exactly one
        // creation/prepare per backend, speechd not re-done by the second call.
        XCTAssertEqual(
            Set(supervisorFactory.createdConfigurations.map(\.name)),
            [BackendCatalog.speechd.displayName, BackendCatalog.polishd.displayName]
        )
        XCTAssertEqual(supervisorFactory.createdConfigurations.count, 2)
        XCTAssertEqual(
            Set(modelPreparer.prepareCalls.map(\.backendID)),
            [BackendCatalog.speechd.id, BackendCatalog.polishd.id]
        )
        XCTAssertEqual(modelPreparer.prepareCalls.count, 2)
        XCTAssertEqual(manager.polishdStatus, .ready)
        XCTAssertEqual(supervisorFactory.supervisors[BackendCatalog.polishd.displayName]?.startCallCount, 1)

        let polishdConfiguration = try XCTUnwrap(
            supervisorFactory.createdConfigurations
                .first { $0.name == BackendCatalog.polishd.displayName }
        )
        // The bundled helper owns prompt handling internally; the supervisor
        // contract is model id + port + parent-pid tethering.
        XCTAssertTrue(polishdConfiguration.arguments.contains("--parent-pid"))
        XCTAssertEqual(
            polishdConfiguration.arguments.prefix(2),
            ["--model", SettingsStore.defaultLLMPolishingModel]
        )
        XCTAssertFalse(polishdConfiguration.arguments.contains("--prompt-cache-size"))
        // The bundled executable resolves next to the app binary, never from
        // the uv tools tree.
        XCTAssertEqual(
            polishdConfiguration.executableURL.lastPathComponent,
            BackendCatalog.polishd.executableName
        )
        XCTAssertFalse(polishdConfiguration.executableURL.path.contains("backends"))
    }

    /// Regression, 2026-07-14: the catalog pinned only a repo id, so the
    /// download and the helper's load both resolved the repo's main ref.
    /// Upstream added the vision tower to model.safetensors.index.json and
    /// every polish start died on a weight file we never fetch. Download and
    /// load must name the SAME pinned commit.
    func testPolishdDownloadsAndLoadsThePinnedModelRevision() async throws {
        let modelPreparer = FakeModelPreparer()
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        try await manager.ensureReady(dictation: false, polishing: true)

        let pin = PolishModelCatalog.defaultOption.revision
        let request = try XCTUnwrap(
            modelPreparer.prepareCalls.first { $0.backendID == BackendCatalog.polishd.id }
        )
        XCTAssertEqual(request.repoID, SettingsStore.defaultLLMPolishingModel)
        XCTAssertEqual(request.revision, pin)

        let configuration = try XCTUnwrap(
            supervisorFactory.createdConfigurations
                .first { $0.name == BackendCatalog.polishd.displayName }
        )
        let arguments = configuration.arguments
        let flagIndex = try XCTUnwrap(arguments.firstIndex(of: "--model-revision"))
        XCTAssertEqual(arguments[arguments.index(after: flagIndex)], pin)
    }

    func testPolishingOnlyEnsureReadyDoesNotTouchSpeechd() async throws {
        let modelPreparer = FakeModelPreparer()
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        try await manager.ensureReady(dictation: false, polishing: true)

        XCTAssertEqual(supervisorFactory.createdConfigurations.map(\.name), [BackendCatalog.polishd.displayName])
        XCTAssertEqual(modelPreparer.prepareCalls.map(\.backendID), [BackendCatalog.polishd.id])
        XCTAssertEqual(manager.speechdStatus, .stopped)
        XCTAssertEqual(manager.polishdStatus, .ready)
    }

    func testConcurrentEnsureReadyDoesNotDoublePrepareOrStartSpeechd() async throws {
        let modelPreparer = FakeModelPreparer(suspendBackendIDs: [BackendCatalog.speechd.id])
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        let first = Task { @MainActor in
            try await manager.ensureReady(dictation: true, polishing: false)
        }
        await modelPreparer.waitUntilPrepareStarted()

        let second = Task { @MainActor in
            try await manager.ensureReady(dictation: true, polishing: false)
        }
        // The second ensure was queued on the main actor ahead of this
        // barrier, so it has joined or started a flight when the barrier runs.
        await Task { @MainActor in }.value

        XCTAssertEqual(modelPreparer.prepareCalls.map(\.backendID), [BackendCatalog.speechd.id])
        XCTAssertTrue(supervisorFactory.createdConfigurations.isEmpty)

        modelPreparer.resumePrepare()
        try await first.value
        try await second.value
        // Only the first prepare parks, so a second flight would have
        // prepared again by now.
        XCTAssertEqual(modelPreparer.prepareCalls.map(\.backendID), [BackendCatalog.speechd.id])
        XCTAssertEqual(
            supervisorFactory.supervisors[BackendCatalog.speechd.displayName]?.startCallCount,
            1
        )
    }

    /// A second caller and a dictation share one cold speechd start. Cancelling
    /// the second caller cancels only its wait: it returns at once, and the dictation
    /// still reaches ready (#1511).
    func testCancellingMemoWaiterPreservesDictationWaiter() async throws {
        let modelPreparer = FakeModelPreparer(suspendBackendIDs: [BackendCatalog.speechd.id])
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        let dictation = Task { @MainActor in
            try await manager.ensureReady(dictation: true, polishing: false)
        }
        await modelPreparer.waitUntilPrepareStarted()
        let memo = Task { @MainActor in
            try await manager.ensureReady(dictation: true, polishing: false)
        }
        // The memo's ensure was queued ahead of this barrier, so it waits on
        // the shared flight before the cancel lands.
        await Task { @MainActor in }.value

        memo.cancel()
        do {
            try await memo.value
            XCTFail("expected the cancelled memo wait to throw")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertTrue(modelPreparer.terminatedBackendIDs.isEmpty)

        modelPreparer.resumePrepare()
        try await dictation.value
        XCTAssertEqual(manager.speechdStatus, .ready)
        XCTAssertEqual(
            supervisorFactory.supervisors[BackendCatalog.speechd.displayName]?.startCallCount,
            1
        )
    }

    /// Each stop scope tears down exactly its own supervisors and leaves the
    /// other backend running.
    func testStopScopeStopsExactlyItsOwnSupervisors() async throws {
        let cases: [
            (label: String, stopsSpeechd: Bool, stopsPolishd: Bool,
             stop: (BackendManager) async -> Void)
        ] = [
            ("stopAll stops both supervisors", true, true, { await $0.stopAll() }),
            ("stopPolishing stops only polishd", false, true, { await $0.stopPolishing() }),
            ("stopDictation stops only speechd", true, false, { await $0.stopDictation() }),
        ]

        for row in cases {
            let supervisorFactory = FakeSupervisorFactory()
            supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
            supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
            let manager = makeManager(supervisorFactory: supervisorFactory)

            try await manager.ensureReady(dictation: true, polishing: true)
            XCTAssertEqual(manager.speechdStatus, .ready, row.label)
            XCTAssertEqual(manager.polishdStatus, .ready, row.label)

            await row.stop(manager)

            XCTAssertEqual(
                supervisorFactory.supervisors[BackendCatalog.speechd.displayName]?.stopCallCount,
                row.stopsSpeechd ? 1 : 0,
                row.label
            )
            XCTAssertEqual(
                supervisorFactory.supervisors[BackendCatalog.polishd.displayName]?.stopCallCount,
                row.stopsPolishd ? 1 : 0,
                row.label
            )
            XCTAssertEqual(
                manager.speechdStatus,
                row.stopsSpeechd ? ManagedBackendStatus.stopped : ManagedBackendStatus.ready,
                row.label
            )
            XCTAssertEqual(
                manager.polishdStatus,
                row.stopsPolishd ? ManagedBackendStatus.stopped : ManagedBackendStatus.ready,
                row.label
            )
        }
    }

    func testModelChangeStopsSupervisorAndNextEnsureUsesNewModel() async throws {
        let modelPreparer = FakeModelPreparer()
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let settings = SettingsStore(
            defaults: makeTestDefaults(),
            secretStore: InMemorySecretStore()
        )
        let manager = makeManager(
            modelPreparer: modelPreparer,
            polishingModelProvider: { settings.managedLLMPolishingModel },
            supervisorFactory: supervisorFactory
        )

        try await manager.ensureReady(dictation: false, polishing: true)
        let firstSupervisor = try XCTUnwrap(
            supervisorFactory.supervisors[BackendCatalog.polishd.displayName]
        )

        settings.managedLLMPolishingModel = "example/new-polishing-model"
        await manager.stopPolishing()
        XCTAssertEqual(firstSupervisor.stopCallCount, 1)

        try await manager.ensureReady(dictation: false, polishing: true)

        XCTAssertEqual(
            modelPreparer.prepareCalls.map(\.repoID),
            [SettingsStore.defaultLLMPolishingModel, "example/new-polishing-model"]
        )
        let relaunchedConfiguration = try XCTUnwrap(
            supervisorFactory.createdConfigurations.last
        )
        XCTAssertEqual(
            Array(relaunchedConfiguration.arguments.prefix(2)),
            ["--model", "example/new-polishing-model"]
        )
        // A custom repo id has no catalog pin: it tracks main, in the download
        // and in the helper's load alike. Pinning a revision we never chose
        // would point the helper at a snapshot that cannot exist.
        XCTAssertFalse(relaunchedConfiguration.arguments.contains("--model-revision"))
        XCTAssertNil(modelPreparer.prepareCalls.last?.revision)
    }

    func testFakePreparerCancelledBeforeSuspendingThrowsInsteadOfParking() async {
        // Hosted unit-suite hang (run 34163270101, 2026-09-07): the test above
        // cancels the ensure the instant it sees the prepare start, and on a
        // loaded 3-core VM that cancellation reached the fake BEFORE it parked
        // its resume continuation. The cancellation handler then found nothing,
        // the continuation parked afterwards was never resumed, and the async
        // test wrapper waited forever. A task that is already cancelled when
        // prepare suspends must observe the termination and throw, never park.
        let preparer = FakeModelPreparer(suspendBackendIDs: [BackendCatalog.polishd.id])
        let request = ModelPreparationRequest(
            backendID: BackendCatalog.polishd.id,
            displayName: "Polish engine",
            repoID: "org/model",
            revision: "0000000000000000000000000000000000000000",
            includePatterns: ["config.json"]
        )
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await preparer.prepare(request) { _ in }
        }
        // Red before the fix: this await never returns (the suite is killed at
        // the supervisor's 900 s bound with the runner parked in XCTWaiter).
        let result = await task.result
        guard case let .failure(error) = result else {
            return XCTFail("prepare returned normally in a cancelled task")
        }
        XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        XCTAssertEqual(preparer.terminatedBackendIDs, [BackendCatalog.polishd.id])
    }

    func testStopPolishingAwaitsCancelledEnsureSoASubsequentEnsureStartsFresh() async throws {
        // Field regression (PR #99): stop cancelled the in-flight ensure but
        // returned without awaiting it, so a model switch mid-download started
        // a second downloader process while the first was still terminating —
        // both writing the same HF cache blob. Stop must not return until the
        // cancelled ensure (and its downloader) fully unwound.
        let modelPreparer = FakeModelPreparer(suspendBackendIDs: [BackendCatalog.polishd.id])
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        let firstEnsure = Task { @MainActor in
            try await manager.ensureReady(dictation: false, polishing: true)
        }
        await modelPreparer.waitUntilPrepareStarted()

        await manager.stopPolishing()

        // The cancelled prepare observed its termination BEFORE stop returned…
        XCTAssertEqual(modelPreparer.terminatedBackendIDs, [BackendCatalog.polishd.id])
        // …so a new ensure starts fresh instead of joining the dead
        // single-flight task (which would rethrow its CancellationError).
        try await manager.ensureReady(dictation: false, polishing: true)
        XCTAssertEqual(modelPreparer.prepareCalls.count, 2)
        XCTAssertEqual(manager.polishdStatus, .ready)
        _ = await firstEnsure.result
    }

    func testSupervisorStateMirrorMarksLaterFailureAndNextEnsureDoesNotShortCircuit() async throws {
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let manager = makeManager(supervisorFactory: supervisorFactory)

        try await manager.ensureReady(dictation: true, polishing: false)
        let supervisor = try XCTUnwrap(supervisorFactory.supervisors[BackendCatalog.speechd.displayName])
        XCTAssertEqual(manager.speechdStatus, .ready)
        XCTAssertEqual(supervisor.startCallCount, 1)

        // Deterministic happens-before edge for the mirror's async consumption
        // task: subscribe BEFORE emitting, then drain the stream until the
        // failure lands. The previous single `Task.yield()` is not a
        // synchronization point — under scheduler load the mirror was still
        // `.ready` when asserted (pre-existing flake on main, surfaced by CI
        // load on 2026-07-11). Assertions unchanged.
        let statusUpdates = manager.statusUpdates
        supervisor.emit(.failed(summary: "process crashed after readiness", detail: nil))
        for await update in statusUpdates {
            if update.spec.id == BackendCatalog.speechd.id, case .failed = update.status {
                break
            }
        }

        XCTAssertEqual(manager.speechdStatus, .failed(summary: "process crashed after readiness", detail: nil))

        try await manager.ensureReady(dictation: true, polishing: false)

        XCTAssertEqual(supervisor.startCallCount, 2)
        XCTAssertEqual(manager.speechdStatus, .ready)
    }

    /// #1305: the retry found the helper restarting, and it became ready while
    /// the retry was checking the model. The supervisor reports only later
    /// transitions and ignores `start()` while active, so a retry that waits
    /// for the next state event waits until the helper changes state again.
    func testHelperBecomingReadyWhileItsModelIsCheckedDoesNotHangTheRetry() async throws {
        let modelPreparer = FakeModelPreparer()
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )
        try await manager.ensureReady(dictation: false, polishing: true)
        let supervisor = try XCTUnwrap(supervisorFactory.supervisors[BackendCatalog.polishd.displayName])

        supervisor.emit(.restarting(attempt: 1))
        modelPreparer.holdNextPrepare()
        let finished = BoundedWait()
        let retry = Task { @MainActor in
            defer { finished.resolve() }
            try await manager.ensureReady(dictation: false, polishing: true)
        }
        await modelPreparer.waitUntilPrepareStarted(calls: 2)
        supervisor.emit(.running)
        modelPreparer.resumePrepare()

        let completed = await finished.value(failAfter: 10)
        if !completed {
            // Unblocks the hung retry so the failure is reported, not a hang.
            await manager.stopPolishing()
        }
        XCTAssertTrue(completed, "the retry kept waiting for a state event after the helper was ready")
        try await retry.value
        XCTAssertEqual(manager.polishdStatus, .ready)
    }

    /// The retry ran the port defense after the model check, by which time
    /// the restarting helper had bound its port; the defense knows only the
    /// retired voxmlx paths, so it called the app's own speechd foreign.
    func testRetryDoesNotTreatItsOwnRestartingSpeechdAsAPortConflict() async throws {
        let modelPreparer = FakeModelPreparer()
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let portDefense = SwitchableLegacyPortDefense()
        let manager = makeManager(
            modelPreparer: modelPreparer,
            legacyPortDefense: portDefense,
            supervisorFactory: supervisorFactory
        )
        try await manager.ensureReady(dictation: true, polishing: false)
        let supervisor = try XCTUnwrap(supervisorFactory.supervisors[BackendCatalog.speechd.displayName])

        supervisor.emit(.restarting(attempt: 1))
        portDefense.outcome = .occupiedByOther(ListeningProcess(
            pid: 4242,
            executableURL: URL(fileURLWithPath: "/Applications/localvoxtral.app/Contents/Helpers/localvoxtral-speechd")
        ))
        modelPreparer.holdNextPrepare()
        let retry = Task { @MainActor in
            try await manager.ensureReady(dictation: true, polishing: false)
        }
        await modelPreparer.waitUntilPrepareStarted(calls: 2)
        supervisor.emit(.running)
        modelPreparer.resumePrepare()

        try await retry.value
        XCTAssertEqual(manager.speechdStatus, .ready)
    }

    func testBundledBackendConfigurationsUseModelLoadReadinessTimeouts() async throws {
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(supervisorFactory: supervisorFactory)

        try await manager.ensureReady(dictation: true, polishing: true)

        // Keyed by backend, not positional: the two ensure tasks run
        // concurrently, so their creation order is not a contract.
        XCTAssertEqual(
            Dictionary(
                uniqueKeysWithValues: supervisorFactory.createdConfigurations
                    .map { ($0.name, $0.readinessTimeout) }
            ),
            [
                BackendCatalog.speechd.displayName: .seconds(300),
                BackendCatalog.polishd.displayName: .seconds(300),
            ]
        )
    }

    func testEnsureReadySurfacesModelPreparationBeforeStarting() async throws {
        let modelPreparer = FakeModelPreparer(
            scriptedProgress: [
                BackendCatalog.speechd.id: [
                    ModelDownloadProgress(downloadedBytes: 0, totalBytes: 100),
                    ModelDownloadProgress(downloadedBytes: 40, totalBytes: 100),
                ],
            ]
        )
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )
        var speechdStatuses: [ManagedBackendStatus] = []
        manager.debugStatusChangeSink = { spec, status in
            guard spec.id == BackendCatalog.speechd.id else { return }
            speechdStatuses.append(status)
        }

        try await manager.ensureReady(dictation: true, polishing: false)

        XCTAssertEqual(
            modelPreparer.prepareCalls.map(\.repoID),
            [SpeechModelCatalog.defaultOption.repoID]
        )
        XCTAssertTrue(speechdStatuses.contains(.preparingModel(progress: ModelDownloadProgress(downloadedBytes: 40, totalBytes: 100))))
        XCTAssertTrue(speechdStatuses.contains(.starting))
        XCTAssertEqual(speechdStatuses.last, .ready)
        XCTAssertLessThan(
            try XCTUnwrap(speechdStatuses.firstIndex(of: .preparingModel(progress: ModelDownloadProgress(downloadedBytes: 40, totalBytes: 100)))),
            try XCTUnwrap(speechdStatuses.firstIndex(of: .starting))
        )
    }

    func testEnsureReadyWithPolishingPreparesBothModels() async throws {
        let modelPreparer = FakeModelPreparer()
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        try await manager.ensureReady(dictation: true, polishing: true)

        // Keyed by backend, not positional (concurrent ensure tasks), which
        // also pins each backend to ITS model rather than just the order.
        XCTAssertEqual(
            Dictionary(
                uniqueKeysWithValues: modelPreparer.prepareCalls
                    .map { ($0.backendID, $0.repoID) }
            ),
            [
                BackendCatalog.speechd.id: SpeechModelCatalog.defaultOption.repoID,
                BackendCatalog.polishd.id: SettingsStore.defaultLLMPolishingModel,
            ]
        )
    }

    func testCancellingEnsureReadyDuringModelPreparationTerminatesAndDoesNotMarkReady() async throws {
        let modelPreparer = FakeModelPreparer(suspendBackendIDs: [BackendCatalog.speechd.id])
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        let task = Task { @MainActor in
            try await manager.ensureReady(dictation: true, polishing: false)
        }
        await modelPreparer.waitUntilPrepareStarted()

        task.cancel()

        do {
            try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }

        XCTAssertEqual(modelPreparer.terminatedBackendIDs, [BackendCatalog.speechd.id])
        XCTAssertTrue(supervisorFactory.createdConfigurations.isEmpty)
        XCTAssertEqual(manager.speechdStatus, .stopped)
    }

    /// A cancelled caller that was the ensure's only waiter throws only after
    /// the ensure has unwound, so it reads `.stopped`. The fake parks the
    /// cancelled prepare; before the fix the caller threw while the status
    /// still read `.preparingModel` (#1611).
    func testCancelledLastWaiterThrowsOnlyAfterTheEnsureUnwinds() async throws {
        let modelPreparer = FakeModelPreparer(suspendBackendIDs: [BackendCatalog.speechd.id])
        modelPreparer.holdCancelledPrepare()
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: FakeSupervisorFactory()
        )

        let ensure = Task { @MainActor () -> ManagedBackendStatus? in
            do {
                try await manager.ensureReady(dictation: true, polishing: false)
                return nil
            } catch {
                XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
                return manager.speechdStatus
            }
        }
        await modelPreparer.waitUntilPrepareStarted()

        ensure.cancel()
        await modelPreparer.waitUntilCancelledPrepareParked()
        modelPreparer.releaseCancelledPrepare()

        let statusWhenCallerThrew = await ensure.value
        XCTAssertEqual(statusWhenCallerThrew, ManagedBackendStatus.stopped)
    }

    /// A cancel that lands just as the download finishes leaves `.stopped`,
    /// not the `.preparingModel` the last progress reading set (#1614). The
    /// fake's prepare returns normally once cancelled, as a download that
    /// completed under the cancel does.
    func testACancelAfterThePrepareFinishesLeavesStopped() async throws {
        let modelPreparer = FakeModelPreparer(suspendBackendIDs: [BackendCatalog.speechd.id])
        modelPreparer.completeSuspendedPrepareOnCancel()
        let supervisorFactory = FakeSupervisorFactory()
        let manager = makeManager(modelPreparer: modelPreparer, supervisorFactory: supervisorFactory)

        let ensure = Task { @MainActor () -> ManagedBackendStatus? in
            do {
                try await manager.ensureReady(dictation: true, polishing: false)
                return nil
            } catch {
                XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
                return manager.speechdStatus
            }
        }
        await modelPreparer.waitUntilPrepareStarted()

        ensure.cancel()

        let statusWhenCallerThrew = await ensure.value
        XCTAssertEqual(statusWhenCallerThrew, ManagedBackendStatus.stopped)
        XCTAssertTrue(supervisorFactory.createdConfigurations.isEmpty, "no helper starts after the cancel")
    }

    /// A cancel while the helper starts stops it and leaves `.stopped`, not
    /// the `.failed` an ended state stream used to report (#1614).
    func testACancelDuringTheSupervisorStartStopsTheHelperAndLeavesStopped() async throws {
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.launching]
        let manager = makeManager(supervisorFactory: supervisorFactory)
        var updates = manager.statusUpdates.makeAsyncIterator()

        let ensure = Task { @MainActor () -> ManagedBackendStatus? in
            do {
                try await manager.ensureReady(dictation: true, polishing: false)
                return nil
            } catch {
                XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
                return manager.speechdStatus
            }
        }
        // The ensure's own `.starting`, then the launching supervisor's.
        var startingUpdates = 0
        while startingUpdates < 2, let update = await updates.next() {
            if update.spec.id == BackendCatalog.speechd.id, update.status == .starting {
                startingUpdates += 1
            }
        }

        ensure.cancel()

        let statusWhenCallerThrew = await ensure.value
        XCTAssertEqual(statusWhenCallerThrew, ManagedBackendStatus.stopped)
        XCTAssertEqual(
            supervisorFactory.supervisors[BackendCatalog.speechd.displayName]?.stopCallCount, 1,
            "the half-started helper is stopped"
        )
    }

    func testStopPolishingCancelsInFlightEnsureBeforeSupervisorCanStart() async throws {
        let modelPreparer = FakeModelPreparer(suspendBackendIDs: [BackendCatalog.polishd.id])
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        let task = Task { @MainActor in
            try await manager.ensureReady(dictation: false, polishing: true)
        }
        await modelPreparer.waitUntilPrepareStarted()

        await manager.stopPolishing()

        do {
            try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }

        XCTAssertEqual(modelPreparer.terminatedBackendIDs, [BackendCatalog.polishd.id])
        XCTAssertTrue(supervisorFactory.createdConfigurations.isEmpty)
        XCTAssertEqual(manager.polishdStatus, .stopped)
    }

    // MARK: - Model download pause / resume / cancel

    /// Pause keeps the download's last reading (the row keeps its bar) and, like
    /// every other ensure teardown, does not return until the cancelled ensure
    /// has finished unwinding — two live downloaders would corrupt the same HF
    /// blob (PR #99).
    func testPauseKeepsLastProgressAndAwaitsTheCancelledEnsure() async throws {
        let inFlight = ModelDownloadProgress(downloadedBytes: 40, totalBytes: 100)
        let modelPreparer = FakeModelPreparer(
            scriptedProgress: [BackendCatalog.speechd.id: [inFlight]],
            suspendBackendIDs: [BackendCatalog.speechd.id]
        )
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )
        var speechdStatuses: [ManagedBackendStatus] = []
        manager.debugStatusChangeSink = { spec, status in
            guard spec.id == BackendCatalog.speechd.id else { return }
            speechdStatuses.append(status)
        }

        let ensure = Task { @MainActor in
            try await manager.ensureReady(dictation: true, polishing: false)
        }
        await modelPreparer.waitUntilPrepareStarted()
        await waitUntilStatus(of: BackendCatalog.speechd, on: manager) {
            $0 == .preparingModel(progress: inFlight)
        }

        await manager.pauseModelDownload(for: BackendCatalog.speechd)

        // The preparer saw the cancellation, and the pause waited for it.
        XCTAssertEqual(modelPreparer.terminatedBackendIDs, [BackendCatalog.speechd.id])
        XCTAssertEqual(manager.speechdStatus, .pausedModelDownload(progress: inFlight))
        // Paused, not stopped: nothing was launched and nothing flickered
        // through `.stopped` on the way (the Settings row mirrors this stream).
        XCTAssertTrue(supervisorFactory.createdConfigurations.isEmpty)
        XCTAssertFalse(speechdStatuses.contains(.stopped))
        XCTAssertEqual(speechdStatuses.last, .pausedModelDownload(progress: inFlight))
        // Pause keeps the bytes: nothing is discarded.
        XCTAssertTrue(modelPreparer.discardedRepoIDs.isEmpty)

        do {
            try await ensure.value
            XCTFail("expected the paused ensure to cancel")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }

    /// Resume is an ordinary ensure: it runs a fresh prepare for the same
    /// backend and carries it through to ready.
    func testResumeAfterPauseRunsANewEnsureThroughToReady() async throws {
        let inFlight = ModelDownloadProgress(downloadedBytes: 40, totalBytes: 100)
        let modelPreparer = FakeModelPreparer(
            scriptedProgress: [BackendCatalog.polishd.id: [inFlight]],
            suspendBackendIDs: [BackendCatalog.polishd.id]
        )
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        let ensure = Task { @MainActor in
            try await manager.ensureReady(dictation: false, polishing: true)
        }
        await modelPreparer.waitUntilPrepareStarted()
        await waitUntilStatus(of: BackendCatalog.polishd, on: manager) {
            $0 == .preparingModel(progress: inFlight)
        }
        await manager.pauseModelDownload(for: BackendCatalog.polishd)
        _ = try? await ensure.value
        XCTAssertEqual(manager.polishdStatus, .pausedModelDownload(progress: inFlight))

        // What the Resume button reaches, through the view model's warmup path.
        try await manager.ensureReady(dictation: false, polishing: true)

        XCTAssertEqual(manager.polishdStatus, .ready)
        XCTAssertEqual(modelPreparer.prepareCalls.count, 2)
        XCTAssertEqual(
            supervisorFactory.supervisors[BackendCatalog.polishd.displayName]?.startCallCount,
            1
        )
    }

    /// A dictation that needs the paused engine resumes it on its own: the
    /// paused status holds no lock on the ensure slot.
    func testDictationEnsureResumesAPausedPolishingDownload() async throws {
        let inFlight = ModelDownloadProgress(downloadedBytes: 1, totalBytes: 4)
        let modelPreparer = FakeModelPreparer(
            scriptedProgress: [BackendCatalog.polishd.id: [inFlight]],
            suspendBackendIDs: [BackendCatalog.polishd.id]
        )
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        let ensure = Task { @MainActor in
            try await manager.ensureReady(dictation: false, polishing: true)
        }
        await modelPreparer.waitUntilPrepareStarted()
        await waitUntilStatus(of: BackendCatalog.polishd, on: manager) {
            $0 == .preparingModel(progress: inFlight)
        }
        await manager.pauseModelDownload(for: BackendCatalog.polishd)
        _ = try? await ensure.value

        // The dictation-time backstop, exactly as a session start calls it.
        try await manager.ensureReady(dictation: true, polishing: true)

        XCTAssertEqual(manager.speechdStatus, .ready)
        XCTAssertEqual(manager.polishdStatus, .ready)
    }

    /// Cancel drops the in-flight file's bytes and leaves the backend stopped.
    func testCancelStopsTheBackendAndDiscardsThePartialDownload() async throws {
        let modelPreparer = FakeModelPreparer(
            suspendBackendIDs: [BackendCatalog.polishd.id]
        )
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        let ensure = Task { @MainActor in
            try await manager.ensureReady(dictation: false, polishing: true)
        }
        await modelPreparer.waitUntilPrepareStarted()

        await manager.cancelModelDownload(for: BackendCatalog.polishd)

        XCTAssertEqual(modelPreparer.terminatedBackendIDs, [BackendCatalog.polishd.id])
        XCTAssertEqual(manager.polishdStatus, .stopped)
        XCTAssertTrue(supervisorFactory.createdConfigurations.isEmpty)
        XCTAssertEqual(
            modelPreparer.discardedRepoIDs,
            [SettingsStore.defaultLLMPolishingModel]
        )
        _ = try? await ensure.value
    }

    /// Cancel from the paused state has no ensure left to tear down, but must
    /// still drop the retained bytes and land on `.stopped`.
    func testCancelFromPausedDiscardsRetainedBytesAndReportsStopped() async throws {
        let inFlight = ModelDownloadProgress(downloadedBytes: 40, totalBytes: 100)
        let modelPreparer = FakeModelPreparer(
            scriptedProgress: [BackendCatalog.polishd.id: [inFlight]],
            suspendBackendIDs: [BackendCatalog.polishd.id]
        )
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: supervisorFactory
        )

        let ensure = Task { @MainActor in
            try await manager.ensureReady(dictation: false, polishing: true)
        }
        await modelPreparer.waitUntilPrepareStarted()
        await waitUntilStatus(of: BackendCatalog.polishd, on: manager) {
            $0 == .preparingModel(progress: inFlight)
        }
        await manager.pauseModelDownload(for: BackendCatalog.polishd)
        _ = try? await ensure.value

        await manager.cancelModelDownload(for: BackendCatalog.polishd)

        XCTAssertEqual(manager.polishdStatus, .stopped)
        XCTAssertEqual(
            modelPreparer.discardedRepoIDs,
            [SettingsStore.defaultLLMPolishingModel]
        )
    }

    /// Pause on an engine that is not downloading must not tear down a running
    /// backend — the buttons are hidden then, but the API is reachable.
    func testPauseIsANoOpWhenNoDownloadIsInFlight() async throws {
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(supervisorFactory: supervisorFactory)
        try await manager.ensureReady(dictation: false, polishing: true)

        await manager.pauseModelDownload(for: BackendCatalog.polishd)

        XCTAssertEqual(manager.polishdStatus, .ready)
        XCTAssertEqual(
            supervisorFactory.supervisors[BackendCatalog.polishd.displayName]?.stopCallCount,
            0
        )
    }

    /// A transport failure that is NOT a cancellation must still land on
    /// `.failed` — the pause mapping in `HFModelDownloader` has to stay narrow
    /// enough that a dead network is still reported as a failure.
    func testNonCancellationPrepareFailureStillMarksTheBackendFailed() async {
        let modelPreparer = FakeModelPreparer(
            failures: [BackendCatalog.polishd.id: URLError(.timedOut)]
        )
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: FakeSupervisorFactory()
        )

        do {
            try await manager.ensureReady(dictation: false, polishing: true)
            XCTFail("expected ensureReady to throw")
        } catch is CancellationError {
            XCTFail("a timeout must not be reported as a cancellation")
        } catch {}

        guard case .failed = manager.polishdStatus else {
            return XCTFail("expected .failed, got \(manager.polishdStatus)")
        }
        XCTAssertTrue(modelPreparer.discardedRepoIDs.isEmpty)
    }

    /// Returns once the backend reaches the wanted status, re-reading it after
    /// each write: the preparer's scripted progress arrives through a
    /// `@MainActor` hop.
    private func waitUntilStatus(
        of spec: ManagedBackendSpec,
        on manager: BackendManager,
        matching predicate: @escaping (ManagedBackendStatus) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await awaitCondition(file: file, line: line) { predicate(manager.status(for: spec)) }
    }

    func testModelPreparationFailureMarksBackendFailedWithDetails() async {
        let marker = "HF_TRACE"
        let modelPreparer = FakeModelPreparer(
            failures: [
                BackendCatalog.speechd.id: ModelDownloadError.transport(
                    message: "Hugging Face rejected the request.",
                    detail: "stderr \(marker)"
                ),
            ]
        )
        let manager = makeManager(
            modelPreparer: modelPreparer,
            supervisorFactory: FakeSupervisorFactory()
        )

        do {
            try await manager.ensureReady(dictation: true, polishing: false)
            XCTFail("expected ensureReady to throw")
        } catch let error as ManagedBackendManagerError {
            XCTAssertEqual(
                error.localizedDescription,
                "Dictation engine failed: Hugging Face rejected the request."
            )
            XCTAssertEqual(error.technicalDetails, "stderr \(marker)")
        } catch {
            XCTFail("expected ManagedBackendManagerError, got \(error)")
        }

        XCTAssertEqual(
            manager.speechdStatus,
            .failed(summary: "Hugging Face rejected the request.", detail: "stderr \(marker)")
        )
    }

    func testSupervisorFailureErrorSplitsSummaryFromTechnicalDetails() async throws {
        let marker = "FAKE_STDERR_TRACEBACK"
        let supervisorFactory = FakeSupervisorFactory()
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = [.running]
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [
            .failed(
                summary: "polishd exited 5 consecutive times.",
                detail: "stderr: traceback \(marker)"
            ),
        ]
        let manager = makeManager(supervisorFactory: supervisorFactory)

        do {
            try await manager.ensureReady(dictation: true, polishing: true)
            XCTFail("expected ensureReady to throw")
        } catch let error as ManagedBackendManagerError {
            XCTAssertEqual(
                error.localizedDescription,
                "Polishing engine failed: polishd exited 5 consecutive times."
            )
            XCTAssertFalse(error.localizedDescription.contains(marker))
            XCTAssertTrue(error.technicalDetails?.contains(marker) == true)
        } catch {
            XCTFail("expected ManagedBackendManagerError, got \(error)")
        }

        XCTAssertEqual(
            manager.polishdStatus,
            .failed(
                summary: "polishd exited 5 consecutive times.",
                detail: "stderr: traceback \(marker)"
            )
        )
    }

    func testPolishingEnsureIsNotBlockedByAStuckDictationEnsure() async throws {
        let supervisorFactory = FakeSupervisorFactory()
        // speechd never reaches .running: its ensure blocks awaiting readiness.
        supervisorFactory.statesByName[BackendCatalog.speechd.displayName] = []
        supervisorFactory.statesByName[BackendCatalog.polishd.displayName] = [.running]
        let manager = makeManager(supervisorFactory: supervisorFactory)

        let stuckDictation = Task { try await manager.ensureReady(dictation: true, polishing: false) }
        while supervisorFactory.supervisors[BackendCatalog.speechd.displayName]?.startCallCount != 1 {
            await Task.yield()
        }

        // Field regression (2026-07-04): with one shared single-flight slot,
        // this joined the stuck dictation run — whose flags never covered
        // polishing — and silently never started polishd.
        try await manager.ensureReady(dictation: false, polishing: true)
        XCTAssertEqual(manager.polishdStatus, .ready)
        XCTAssertEqual(
            supervisorFactory.supervisors[BackendCatalog.polishd.displayName]?.startCallCount, 1
        )

        stuckDictation.cancel()
        _ = try? await stuckDictation.value
    }

    func testUnownedSpeechdPortOccupantSurfacesNormalConflictWithoutStarting() async {
        let supervisorFactory = FakeSupervisorFactory()
        let occupant = ListeningProcess(
            pid: 999,
            executableURL: URL(fileURLWithPath: "/Applications/Other.app/Contents/MacOS/server")
        )
        let manager = makeManager(
            legacyPortDefense: FixedLegacyPortDefense(outcome: .occupiedByOther(occupant)),
            supervisorFactory: supervisorFactory
        )

        do {
            try await manager.ensureReady(dictation: true, polishing: false)
            XCTFail("expected port conflict")
        } catch let error as ManagedBackendManagerError {
            XCTAssertTrue(error.localizedDescription.contains("port already in use"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertTrue(supervisorFactory.createdConfigurations.isEmpty)
    }

    func testLocalCheckpointOverrideSkipsDownloadAndPassesModelDir() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("lvx-bm-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: tmp) }

        try Data(#"{"model_type":"cohere_asr_v2"}"#.utf8)
            .write(to: tmp.appendingPathComponent("config.json"))
        try Data().write(to: tmp.appendingPathComponent("model.safetensors"))

        let preparer = FakeModelPreparer()
        let factory = FakeSupervisorFactory()
        let override = try XCTUnwrap(
            SpeechLocalCheckpointOverride.resolve(
                directoryPath: tmp.path,
                transcriptModeOverride: "verbatim"
            )
        )
        let manager = BackendManager(
            modelPreparer: preparer,
            layout: BackendInstallLayout(root: tmp),
            legacyPortDefense: FixedLegacyPortDefense(outcome: .available),
            localSpeechCheckpointProvider: { override },
            supervisorFactory: { configuration in
                factory.makeSupervisor(configuration: configuration)
            }
        )

        try await manager.ensureReady(dictation: true, polishing: false)
        XCTAssertTrue(preparer.prepareCalls.isEmpty, "local --model-dir override must never invoke HFModelDownloader")
        let config = try XCTUnwrap(factory.createdConfigurations.first)
        XCTAssertTrue(config.arguments.contains("--model-dir"))
        XCTAssertTrue(config.arguments.contains(tmp.path))
        XCTAssertFalse(config.arguments.contains("--model"))
        XCTAssertTrue(config.arguments.contains("--engine"))
        XCTAssertTrue(config.arguments.contains("cohere"))
        XCTAssertTrue(config.arguments.contains("--transcript-mode"))
        XCTAssertTrue(config.arguments.contains("verbatim"))
    }

    private func makeManager(
        modelPreparer: FakeModelPreparer = FakeModelPreparer(),
        legacyPortDefense: any LegacyVoxmlxPortDefending = FixedLegacyPortDefense(outcome: .available),
        polishingModelProvider: @escaping BackendManager.PolishingModelProvider = {
            SettingsStore.defaultLLMPolishingModel
        },
        speechModelProvider: @escaping BackendManager.SpeechModelProvider = {
            SpeechModelCatalog.defaultOption
        },
        supervisorFactory: FakeSupervisorFactory
    ) -> BackendManager {
        BackendManager(
            modelPreparer: modelPreparer,
            layout: BackendInstallLayout(root: URL(fileURLWithPath: "/tmp/localvoxtral-backend-manager-tests")),
            legacyPortDefense: legacyPortDefense,
            polishingModelProvider: polishingModelProvider,
            speechModelProvider: speechModelProvider,
            supervisorFactory: { configuration in
                supervisorFactory.makeSupervisor(configuration: configuration)
            }
        )
    }
}

/// Mutable value for settings-provider closures in tests. The providers are
/// `@MainActor` and the tests mutate on the main actor too, but a captured
/// `var` still trips the sendable-capture warning — box it instead.
@MainActor
private final class PolishingModelBox {
    var value: String

    init(_ value: String) {
        self.value = value
    }
}

/// Same idea for the speech-model provider.
@MainActor
private final class SpeechModelBox {
    var value: SpeechModelOption

    init(_ value: SpeechModelOption) {
        self.value = value
    }
}

private struct FixedLegacyPortDefense: LegacyVoxmlxPortDefending {
    let outcome: LegacyVoxmlxPortOutcome

    func clearLegacyOccupantIfNeeded(port: Int) async -> LegacyVoxmlxPortOutcome {
        outcome
    }
}

private final class SwitchableLegacyPortDefense: LegacyVoxmlxPortDefending, @unchecked Sendable {
    private let state = Mutex<LegacyVoxmlxPortOutcome>(.available)

    var outcome: LegacyVoxmlxPortOutcome {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    func clearLegacyOccupantIfNeeded(port: Int) async -> LegacyVoxmlxPortOutcome {
        outcome
    }
}

// `prepare` is nonisolated async, so ensureReady's concurrent per-backend
// tasks call it off the main actor simultaneously — the recorded state must
// be lock-protected or appends race and can be lost (flaked on the runner
// under dogfooding load, PR #94).
private final class FakeModelPreparer: ModelPreparing, @unchecked Sendable {
    private struct State {
        var prepareCalls: [ModelPreparationRequest] = []
        var terminatedBackendIDs: [String] = []
        var discardedRepoIDs: [String] = []
        var alreadySuspendedBackendIDs: Set<String> = []
        var prepareStartedWaiter: (calls: Int, continuation: CheckedContinuation<Void, Never>)?
        var prepareResumeContinuation: CheckedContinuation<Void, Error>?
        var holdNextPrepare = false
        /// A `resumePrepare` that came before the held prepare parked.
        var resumeRequested = false
        var holdCancelledPrepare = false
        var cancelledPrepareWaiter: CheckedContinuation<Void, Never>?
        var cancelledPrepareParked = false
        var cancelledPrepareRelease: CheckedContinuation<Void, Never>?
        var cancelledPrepareReleaseRequested = false
        var completeSuspendedPrepareOnCancel = false
    }

    private let scriptedProgress: [String: [ModelDownloadProgress]]
    private let failures: [String: Error]
    private let suspendBackendIDs: Set<String>
    private let state = Mutex(State())

    var prepareCalls: [ModelPreparationRequest] { state.withLock { $0.prepareCalls } }
    var terminatedBackendIDs: [String] { state.withLock { $0.terminatedBackendIDs } }
    var discardedRepoIDs: [String] { state.withLock { $0.discardedRepoIDs } }

    init(
        scriptedProgress: [String: [ModelDownloadProgress]] = [:],
        failures: [String: Error] = [:],
        suspendBackendIDs: Set<String> = []
    ) {
        self.scriptedProgress = scriptedProgress
        self.failures = failures
        self.suspendBackendIDs = suspendBackendIDs
    }

    func prepare(
        _ request: ModelPreparationRequest,
        progress: @MainActor @Sendable @escaping (ModelDownloadProgress) -> Void
    ) async throws {
        let (started, held): (CheckedContinuation<Void, Never>?, Bool) = state.withLock {
            $0.prepareCalls.append(request)
            let held = $0.holdNextPrepare
            $0.holdNextPrepare = false
            guard let waiter = $0.prepareStartedWaiter, $0.prepareCalls.count >= waiter.calls else {
                return (nil, held)
            }
            $0.prepareStartedWaiter = nil
            return (waiter.continuation, held)
        }
        started?.resume()
        if held {
            try await withCheckedThrowingContinuation { continuation in
                let released: Bool = state.withLock {
                    if $0.resumeRequested {
                        $0.resumeRequested = false
                        return true
                    }
                    $0.prepareResumeContinuation = continuation
                    return false
                }
                if released { continuation.resume() }
            }
        }

        for event in scriptedProgress[request.backendID] ?? [] {
            await progress(event)
        }

        // Suspend only the FIRST prepare per backend: retry-after-stop tests
        // need the follow-up prepare to complete normally.
        let shouldSuspend = suspendBackendIDs.contains(request.backendID)
            && state.withLock { $0.alreadySuspendedBackendIDs.insert(request.backendID).inserted }
        if shouldSuspend {
            do {
                try await suspendUntilCancelled(request)
            } catch is CancellationError where state.withLock({ $0.holdCancelledPrepare }) {
                await parkCancelledPrepare()
                throw CancellationError()
            } catch is CancellationError where state.withLock({ $0.completeSuspendedPrepareOnCancel }) {
                return
            }
        }

        if let failure = failures[request.backendID] {
            throw failure
        }
    }

    private func suspendUntilCancelled(_ request: ModelPreparationRequest) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Cancellation can land BEFORE this continuation exists:
                // `stop` cancels the ensure the moment the test sees the
                // prepare start, and on a loaded host the handler above
                // then runs first, finds nothing to resume, and the
                // continuation parked here would never be resumed (the
                // hosted unit-suite hang, run 34163270101). Park it only
                // when the task is still live; the check and the store
                // share the lock with the handler, so no interleaving
                // resumes twice or not at all.
                let orphaned: CheckedContinuation<Void, Error>? = state.withLock {
                    if Task.isCancelled { return continuation }
                    $0.prepareResumeContinuation = continuation
                    return nil
                }
                orphaned?.resume(throwing: CancellationError())
            }
        } onCancel: {
            let continuation: CheckedContinuation<Void, Error>? = self.state.withLock {
                $0.terminatedBackendIDs.append(request.backendID)
                let continuation = $0.prepareResumeContinuation
                $0.prepareResumeContinuation = nil
                return continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    /// Parks a cancelled prepare before it throws, until
    /// `releaseCancelledPrepare`, so a test can look at the manager while the
    /// ensure task has not unwound yet.
    private func parkCancelledPrepare() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let (waiter, released): (CheckedContinuation<Void, Never>?, Bool) = state.withLock {
                $0.cancelledPrepareParked = true
                let waiter = $0.cancelledPrepareWaiter
                $0.cancelledPrepareWaiter = nil
                if $0.cancelledPrepareReleaseRequested { return (waiter, true) }
                $0.cancelledPrepareRelease = continuation
                return (waiter, false)
            }
            waiter?.resume()
            if released { continuation.resume() }
        }
    }

    /// Makes the suspended prepare return normally once cancelled: the
    /// download finished as the cancel landed.
    func completeSuspendedPrepareOnCancel() {
        state.withLock { $0.completeSuspendedPrepareOnCancel = true }
    }

    /// Makes the suspended prepare park once cancelled instead of throwing.
    func holdCancelledPrepare() {
        state.withLock { $0.holdCancelledPrepare = true }
    }

    /// Returns once a cancelled prepare has parked.
    func waitUntilCancelledPrepareParked() async {
        await withCheckedContinuation { continuation in
            let parked: Bool = state.withLock {
                if $0.cancelledPrepareParked { return true }
                $0.cancelledPrepareWaiter = continuation
                return false
            }
            if parked { continuation.resume() }
        }
    }

    func releaseCancelledPrepare() {
        let continuation: CheckedContinuation<Void, Never>? = state.withLock {
            let continuation = $0.cancelledPrepareRelease
            $0.cancelledPrepareRelease = nil
            if continuation == nil { $0.cancelledPrepareReleaseRequested = true }
            return continuation
        }
        continuation?.resume()
    }

    func discardPartialDownloads(for request: ModelPreparationRequest) {
        state.withLock { $0.discardedRepoIDs.append(request.repoID) }
    }

    /// Holds the next `prepare` until `resumePrepare`, whichever call it is.
    func holdNextPrepare() {
        state.withLock { $0.holdNextPrepare = true }
    }

    /// Returns once `calls` prepares have started.
    func waitUntilPrepareStarted(calls: Int = 1) async {
        await withCheckedContinuation { continuation in
            let alreadyStarted: Bool = state.withLock {
                if $0.prepareCalls.count < calls {
                    $0.prepareStartedWaiter = (calls, continuation)
                    return false
                }
                return true
            }
            if alreadyStarted {
                continuation.resume()
            }
        }
    }

    func resumePrepare() {
        let continuation: CheckedContinuation<Void, Error>? = state.withLock {
            let continuation = $0.prepareResumeContinuation
            $0.prepareResumeContinuation = nil
            if continuation == nil { $0.resumeRequested = true }
            return continuation
        }
        continuation?.resume()
    }
}

@MainActor
private final class FakeSupervisorFactory {
    var statesByName: [String: [BackendProcessSupervisor.State]] = [:]
    private(set) var createdConfigurations: [BackendProcessConfiguration] = []
    private(set) var supervisors: [String: FakeBackendSupervisor] = [:]

    func makeSupervisor(configuration: BackendProcessConfiguration) -> FakeBackendSupervisor {
        createdConfigurations.append(configuration)
        let supervisor = FakeBackendSupervisor(
            statesOnStart: statesByName[configuration.name] ?? [.running]
        )
        supervisors[configuration.name] = supervisor
        return supervisor
    }
}

@MainActor
private final class FakeBackendSupervisor: ManagedBackendSupervising {
    private let statesOnStart: [BackendProcessSupervisor.State]
    private var stateContinuations: [UUID: AsyncStream<BackendProcessSupervisor.State>.Continuation] = [:]

    private(set) var state: BackendProcessSupervisor.State = .idle
    var recentOutput: [String] = []
    var stateUpdates: AsyncStream<BackendProcessSupervisor.State> {
        let id = UUID()
        let stream = AsyncStream<BackendProcessSupervisor.State>.makeStream(of: BackendProcessSupervisor.State.self)
        stateContinuations[id] = stream.continuation
        stream.continuation.onTermination = { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stateContinuations[id] = nil
            }
        }
        return stream.stream
    }
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0

    init(statesOnStart: [BackendProcessSupervisor.State]) {
        self.statesOnStart = statesOnStart
    }

    func start() async {
        startCallCount += 1
        // As the real supervisor: an active one ignores a second start.
        switch state {
        case .launching, .waitingForReady, .running, .restarting:
            return
        case .idle, .stopped, .failed:
            break
        }
        for state in statesOnStart {
            emit(state)
        }
    }

    func stop() async {
        stopCallCount += 1
        emit(.stopped)
    }

    func emit(_ state: BackendProcessSupervisor.State) {
        self.state = state
        for continuation in stateContinuations.values {
            continuation.yield(state)
        }
    }
}
