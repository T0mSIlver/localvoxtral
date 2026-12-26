import XCTest
@testable import localvoxtral
import localvoxtralTestSupport

/// Every timer a session arms sleeps on `Dependencies.clock`. Each test here
/// advances a `ManualSessionClock` to just short of a deadline, sees nothing
/// happen, then to the deadline, and sees the timer fire. No test in this
/// file waits on the wall clock.
@MainActor
final class SessionClockTests: XCTestCase {
    private func makeViewModel(
        clock: ManualSessionClock,
        presenter: RecordingConnectionFailurePresenter = RecordingConnectionFailurePresenter(),
        microphone: FakeMicrophoneCaptureService? = nil
    ) -> DictationViewModel {
        let viewModel = DictationViewModel(
            settings: makeSettings(outputMode: .overlayBuffer),
            overlayBufferCoordinator: MockOverlayCoordinator(),
            startRuntimeServices: false,
            dependencies: DictationViewModel.Dependencies(
                microphone: microphone.map { microphone in { microphone } },
                connectionFailurePresenter: presenter,
                clock: clock.clock
            )
        )
        retainForTestProcessLifetime(viewModel)
        return viewModel
    }

    func testConnectTimeoutWaitsForTheClockThenTheSocketErrorGrace() async {
        let clock = ManualSessionClock()
        let presenter = RecordingConnectionFailurePresenter()
        let viewModel = makeViewModel(clock: clock, presenter: presenter)
        viewModel.phase = .connecting
        viewModel.session.scheduleConnectTimeout()
        let timeoutTask = viewModel.session.connectTimeoutTask

        await clock.waitForSleepers(1)
        clock.advance(by: TimingConstants.connectTimeout - 0.01)
        XCTAssertEqual(clock.pendingSleepers, 1, "one hundredth short, the timeout has not fired")
        XCTAssertTrue(viewModel.isConnectingRealtimeSession)

        clock.advance(by: 0.01)
        await clock.waitForSleepers(1)
        XCTAssertTrue(
            viewModel.isConnectingRealtimeSession,
            "the timeout first waits out the socket-error grace, on the same clock"
        )

        clock.advance(by: TimingConstants.connectTimeoutSocketErrorGrace)
        await timeoutTask?.value

        XCTAssertFalse(viewModel.isConnectingRealtimeSession)
        XCTAssertEqual(viewModel.statusText, "Connection timed out.")
        XCTAssertEqual(presenter.presented.count, 1, "the failure reaches the presenter")
    }

    /// Mistral's hosted upgrade often takes over a second (#2080): a
    /// Mistral session must still be connecting at 1 s and time out only at
    /// the hosted timeout.
    func testAMistralSessionWaitsTheHostedConnectTimeout() async {
        let clock = ManualSessionClock()
        let presenter = RecordingConnectionFailurePresenter()
        let viewModel = makeViewModel(clock: clock, presenter: presenter)
        viewModel.phase = .connecting
        viewModel.session.sessionRealtimeConfiguration = RealtimeSessionConfiguration(
            endpoint: URL(string: "wss://api.mistral.ai/v1/audio/transcriptions/realtime")!,
            apiKey: "k", model: "m", usageBackend: .mistral)
        viewModel.session.scheduleConnectTimeout()
        let timeoutTask = viewModel.session.connectTimeoutTask

        await clock.waitForSleepers(1)
        clock.advance(by: TimingConstants.hostedConnectTimeout - 0.01)
        XCTAssertEqual(clock.pendingSleepers, 1, "one hundredth short, the timeout has not fired")
        XCTAssertTrue(viewModel.isConnectingRealtimeSession)
        XCTAssertTrue(presenter.presented.isEmpty)

        clock.advance(by: 0.01)
        await clock.waitForSleepers(1)
        clock.advance(by: TimingConstants.connectTimeoutSocketErrorGrace)
        await timeoutTask?.value

        XCTAssertFalse(viewModel.isConnectingRealtimeSession)
        XCTAssertEqual(viewModel.statusText, "Connection timed out.")
        XCTAssertTrue(
            viewModel.lastError?.contains("No connection response received in 5 seconds") == true,
            viewModel.lastError ?? "no error")
    }

    func testMicrophonePromptTimeoutRunsOnTheClock() async {
        let clock = ManualSessionClock()
        let microphone = FakeMicrophoneCaptureService()
        microphone.authorization = .notDetermined
        let viewModel = makeViewModel(clock: clock, microphone: microphone)

        viewModel.startDictation()
        XCTAssertTrue(viewModel.isAwaitingMicrophonePermission)
        XCTAssertEqual(microphone.pendingAccessRequestCount, 1, "the prompt is up and nobody answers")
        let promptTimeout = viewModel.session.microphonePermissionTimeoutTask

        await clock.waitForSleepers(1)
        clock.advance(by: TimingConstants.microphonePermissionPromptTimeout - 0.1)
        XCTAssertEqual(clock.pendingSleepers, 1)
        XCTAssertTrue(viewModel.isAwaitingMicrophonePermission)

        clock.advance(by: 0.1)
        await promptTimeout?.value

        XCTAssertFalse(viewModel.isAwaitingMicrophonePermission)
        XCTAssertEqual(viewModel.statusText, DictationViewModel.StatusStrings.ready)
    }

    /// Push-to-talk held on first use, released while the prompt is up, and
    /// the prompt left unanswered past its timeout: the attempt is over, so
    /// a grant that lands afterwards must not start a session the user is
    /// no longer holding the key for.
    func testAGrantAfterThePromptTimedOutStartsNothing() async {
        let clock = ManualSessionClock()
        let microphone = FakeMicrophoneCaptureService()
        microphone.authorization = .notDetermined
        let viewModel = makeViewModel(clock: clock, microphone: microphone)
        viewModel.settings.dictationShortcutMode = .pushToTalk

        viewModel.shortcuts.handleDictationShortcutPress()
        viewModel.shortcuts.handleDictationShortcutRelease()
        XCTAssertTrue(viewModel.isAwaitingMicrophonePermission)
        let promptTimeout = viewModel.session.microphonePermissionTimeoutTask

        await clock.waitForSleepers(1)
        clock.advance(by: TimingConstants.microphonePermissionPromptTimeout)
        await promptTimeout?.value
        XCTAssertFalse(viewModel.isAwaitingMicrophonePermission, "the prompt timed out")

        microphone.resolvePendingAccess(granted: true)
        // The grant queues its main-actor hop before this barrier, and
        // same-priority jobs run FIFO: once the barrier runs, the hop has.
        await Task { @MainActor in }.value

        XCTAssertFalse(viewModel.isConnectingRealtimeSession, "the expired attempt must not connect")
        XCTAssertNil(viewModel.session.managedStartupTask, "nor begin startup")
        XCTAssertFalse(viewModel.isDictating)
        XCTAssertEqual(microphone.startCount, 0, "nor capture audio")
        XCTAssertEqual(viewModel.statusText, DictationViewModel.StatusStrings.ready)
    }

    /// A second prompt cancels the first prompt's timeout, and a cancelled
    /// sleep returns at once: that timeout must not then clear the second
    /// prompt's flag (GLM's review of this step).
    func testACancelledPromptTimeoutLeavesTheNewerPromptAlone() async {
        let clock = ManualSessionClock()
        let microphone = FakeMicrophoneCaptureService()
        microphone.authorization = .notDetermined
        let viewModel = makeViewModel(clock: clock, microphone: microphone)

        viewModel.startDictation()
        let firstTimeout = viewModel.session.microphonePermissionTimeoutTask
        await clock.waitForSleepers(1)
        // Declined: the flag drops, and the authorization stays notDetermined.
        await awaitNextWrite(of: { viewModel.statusText }) {
            microphone.resolvePendingAccess(granted: false)
        }
        XCTAssertFalse(viewModel.isAwaitingMicrophonePermission)

        viewModel.startDictation()
        XCTAssertTrue(viewModel.isAwaitingMicrophonePermission, "a second prompt is up")
        await firstTimeout?.value

        XCTAssertTrue(
            viewModel.isAwaitingMicrophonePermission,
            "the first prompt's cancelled timeout must not clear the second prompt"
        )
        XCTAssertEqual(viewModel.statusText, DictationViewModel.StatusStrings.requestingMicrophonePermission)
    }

    func testRecentFailureIndicatorResetsWhenTheClockSaysSo() async {
        let clock = ManualSessionClock()
        let viewModel = makeViewModel(clock: clock)

        viewModel.session.markRecentConnectionFailureIndicator()
        let resetTask = viewModel.session.recentFailureResetTask
        XCTAssertEqual(viewModel.realtimeSessionIndicatorState, .recentFailure)

        await clock.waitForSleepers(1)
        clock.advance(by: TimingConstants.recentFailureIndicatorDuration - 0.01)
        XCTAssertEqual(clock.pendingSleepers, 1)
        XCTAssertEqual(viewModel.realtimeSessionIndicatorState, .recentFailure)

        clock.advance(by: 0.01)
        await resetTask?.value

        XCTAssertEqual(viewModel.realtimeSessionIndicatorState, .idle)
    }

    func testFinalizationWatchdogPollsOnTheClock() async {
        let clock = ManualSessionClock()
        let viewModel = makeViewModel(clock: clock)
        viewModel.phase = .finalizing
        viewModel.session.sessionOutputMode = .liveAutoPaste

        viewModel.session.startStopFinalizationWatchdog()
        let watchdog = viewModel.session.finalizationWatchdogTask

        await clock.waitForSleepers(1)
        XCTAssertTrue(viewModel.isFinalizingStop, "no poll has run before the first interval")

        clock.advance(by: TimingConstants.finalizationPollInterval)
        await watchdog?.value

        XCTAssertFalse(
            viewModel.isFinalizingStop,
            "the first poll finds no socket and finishes the stop"
        )
    }

    func testStopFinalizationClosesAnIdleSocketOnTheClock() async {
        let clock = ManualSessionClock()
        let viewModel = makeViewModel(clock: clock)
        let client = FakeRealtimeClient()
        client.setConnected(true)
        viewModel.session.activeRealtimeClient = client
        viewModel.phase = .finalizing
        viewModel.session.sessionOutputMode = .liveAutoPaste

        viewModel.session.scheduleStopFinalization()
        let finalization = viewModel.session.stopFinalizationTask

        // The socket stays silent, so the poll closes it at the first poll
        // that finds it open for the minimum AND idle for the threshold.
        // Counted the way the clock adds time, one interval at a time, so the
        // count carries the same floating-point sums the production check sees.
        var elapsed: TimeInterval = 0
        var polls = 0
        repeat {
            polls += 1
            elapsed += TimingConstants.finalizationPollInterval
        } while elapsed < TimingConstants.finalizationMinimumOpen
            || elapsed < TimingConstants.finalizationInactivityThreshold
        for _ in 0..<(polls - 1) {
            await clock.waitForSleepers(1)
            clock.advance(by: TimingConstants.finalizationPollInterval)
        }
        await clock.waitForSleepers(1)
        XCTAssertEqual(client.disconnectCount, 0, "one poll short, the socket is still open")
        XCTAssertTrue(viewModel.isFinalizingStop)

        clock.advance(by: TimingConstants.finalizationPollInterval)
        await finalization?.value

        XCTAssertEqual(client.commits, [true], "the final commit went out once, at the start")
        XCTAssertEqual(client.disconnectCount, 1)
        XCTAssertFalse(viewModel.isFinalizingStop)
    }

    /// Voxtral Realtime 3 goes quiet for up to 1.2 s between its last delta
    /// and its done (LVX-86). A client that asks for a longer idle keeps the
    /// socket open past the app's 0.7 s, and closes once its own has passed.
    func testStopFinalizationWaitsTheClientsOwnIdleThreshold() async {
        let clock = ManualSessionClock()
        let viewModel = makeViewModel(clock: clock)
        let client = FakeRealtimeClient()
        client.setConnected(true)
        client.setFinalizationInactivityThreshold(1.5)
        viewModel.session.activeRealtimeClient = client
        viewModel.phase = .finalizing
        viewModel.session.sessionOutputMode = .liveAutoPaste

        viewModel.session.scheduleStopFinalization()
        let finalization = viewModel.session.stopFinalizationTask
        func poll(_ count: Int) async {
            for _ in 0..<count {
                await clock.waitForSleepers(1)
                clock.advance(by: TimingConstants.finalizationPollInterval)
            }
            await clock.waitForSleepers(1)
        }

        // A last delta 1 s after the final commit, then silence.
        await poll(10)
        viewModel.session.realtimeFinalizationLastActivityAt = clock.now
        // 1.2 s later: past the minimum open and the app's threshold.
        await poll(12)
        XCTAssertEqual(client.disconnectCount, 0, "closed on the app's idle threshold, not the client's")
        XCTAssertTrue(viewModel.isFinalizingStop)

        // The poll that closes it, counted with the clock's own sums.
        var elapsed: TimeInterval = 0
        for _ in 0..<10 { elapsed += TimingConstants.finalizationPollInterval }
        let lastActivity = elapsed
        var polls = 10
        repeat {
            polls += 1
            elapsed += TimingConstants.finalizationPollInterval
        } while elapsed - lastActivity < 1.5
        await poll(polls - 22 - 1)
        XCTAssertEqual(client.disconnectCount, 0, "one poll short of the client's 1.5 s, the socket is still open")

        clock.advance(by: TimingConstants.finalizationPollInterval)
        await finalization?.value
        XCTAssertEqual(client.disconnectCount, 1)
        XCTAssertFalse(viewModel.isFinalizingStop)
    }

    func testAudioSendLoopDrainsTheBufferOnTheClock() async {
        let clock = ManualSessionClock()
        let viewModel = makeViewModel(clock: clock)
        let client = FakeRealtimeClient()
        client.setConnected(true)
        viewModel.audio.audioChunkBuffer.append(Data(count: 320))

        viewModel.audio.restartAudioSendTask(
            client: client, debugLoggingEnabled: false, sleep: clock.clock.sleep
        )
        await clock.waitForSleepers(1)
        XCTAssertEqual(client.sentAudioBytes, 0)

        clock.advance(by: TimingConstants.audioSendInterval)
        await clock.waitForSleepers(1)
        XCTAssertEqual(client.sentAudioBytes, 320, "one tick sends what was buffered")

        viewModel.audio.cancelSendAndCommitTasks()
    }

    /// The managed helper gets 90 ms, then 80 ms appends, each sent once the
    /// mic has captured it, whatever the mic's buffer size (#1670).
    func testAlignedSendLoopCutsTheAudioOnTheHelpersStepBoundaries() async {
        let clock = ManualSessionClock()
        let viewModel = makeViewModel(clock: clock)
        let client = FakeRealtimeClient()
        client.setConnected(true)
        let buffer = viewModel.audio.audioChunkBuffer

        viewModel.audio.restartAudioSendTask(
            client: client, debugLoggingEnabled: false,
            alignedToSpeechHelperSteps: true, sleep: clock.clock.sleep
        )
        // 512 frames at 48 kHz come out as about 171 samples (342 bytes).
        var sends: [Int] = []
        for _ in 0..<16 {
            await clock.waitForSleepers(1)
            buffer.append(Data(count: 342))
            clock.advance(by: 0.0107)
            await clock.waitForSleepers(1)
            if client.sentAudioBytes > sends.reduce(0, +) {
                sends.append(client.sentAudioBytes - sends.reduce(0, +))
            }
        }

        XCTAssertEqual(sends, [2_880, 2_560], "90 ms, then 80 ms")
        viewModel.audio.cancelSendAndCommitTasks()
    }

    /// A socket that dies after the tick read it connected drops the chunk;
    /// the chunk stays buffered, ahead of later audio, for the reconnect to
    /// replay (#1458).
    func testAChunkTheClientDropsStaysBufferedAheadOfLaterAudio() async {
        let clock = ManualSessionClock()
        let viewModel = makeViewModel(clock: clock)
        let client = FakeRealtimeClient()
        client.setConnected(true)
        client.setRefusesAudio(true)
        let buffer = viewModel.audio.audioChunkBuffer
        buffer.append(Data(repeating: 1, count: 320))

        viewModel.audio.restartAudioSendTask(
            client: client, debugLoggingEnabled: false, sleep: clock.clock.sleep
        )
        await clock.waitForSleepers(1)
        clock.advance(by: TimingConstants.audioSendInterval)
        await clock.waitForSleepers(1)
        viewModel.audio.cancelSendAndCommitTasks()
        buffer.append(Data(repeating: 2, count: 320))

        XCTAssertEqual(client.sentAudioBytes, 0)
        XCTAssertEqual(
            buffer.takeAll(), Data(repeating: 1, count: 320) + Data(repeating: 2, count: 320),
            "the dropped chunk was lost")
    }

    func testPeriodicCommitLoopCommitsOnTheClock() async {
        let clock = ManualSessionClock()
        let viewModel = makeViewModel(clock: clock)
        let client = FakeRealtimeClient()

        viewModel.audio.restartCommitTask(client: client, sleep: clock.clock.sleep)
        await clock.waitForSleepers(1)
        clock.advance(by: TimingConstants.commitInterval - 0.01)
        XCTAssertEqual(client.commits, [])

        clock.advance(by: 0.01)
        await clock.waitForSleepers(1)
        XCTAssertEqual(client.commits, [false], "one interval, one partial commit")

        viewModel.audio.cancelSendAndCommitTasks()
    }
}
