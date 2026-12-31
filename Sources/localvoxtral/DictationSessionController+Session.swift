import AppKit
import Foundation
import Synchronization
import os

extension DictationSessionController {
    // MARK: - Session Lifecycle

    // Session metadata lifecycle:
    // - Set: prepareDictationSession(outputMode:) — captures values that should
    //   stay stable for the active session even if Settings are edited before commit finishes.
    // - Cleared: finishStoppedSession(), abortConnectingSession(), and early-return
    //   error paths in prepareDictationSession() where no session was established.
    // All session exit paths MUST clear these fields to nil.

    /// - Parameter warnsOfCopy: the caller replaces the status line at once,
    ///   so a copy of the cancelled dictation plays the warning sound instead
    ///   of showing its notice (#1887).
    @discardableResult
    func cancelPolishingForNewSessionIfNeeded(warnsOfCopy: Bool = false) -> Bool {
        guard polishAndCommitTask != nil else { return false }
        debugLog("cancel the pending commit: a new dictation or a cancel supersedes it")
        polishAndCommitTask?.cancel()
        polishAndCommitTask = nil
        // Before the cleanup below clears it: the dictation being polished
        // is not inserted, and History is where the user finds it again, or
        // the clipboard with History off.
        var copied = false
        if let saveInterruptedPolishCommit {
            Log.polishing.notice("pending commit cancelled; saving the transcript as not inserted")
            copied = keepUntypedDictation(savedBy: saveInterruptedPolishCommit)
            if copied, warnsOfCopy { warnOfAnUnseenCopy(of: sessionStartGeneration) }
        }

        completeStoppedSessionCleanup(
            sessionMode: sessionOutputMode ?? settings.dictationOutputMode,
            overlayCommitOutcome: nil,
            shouldCommitOverlay: false
        )
        if copied { statusText = StatusStrings.overlayCopiedToClipboard }
        // Do not carry old overlay state into a freshly requested session.
        overlayBufferCoordinator.reset()
        return true
    }

    func clearLatchedSessionMetadata() {
        // A session with no socket is on no connection, so anything the socket
        // it just gave up still emits is refused from here on (#417).
        sessionConnectionGeneration = .none
        sessionOutputMode = nil
        sessionStartedAt = nil
        sessionStoppedAt = nil
        sessionCaptureTimeline = nil
        sessionProvider = nil
        sessionModelName = nil
        sessionReplacementDictionary = nil
        sessionRealtimeConfiguration = nil
        sessionUsesManagedSpeechHelper = false
        sessionStoresAudio = false
        sessionKeepsFullQualityAudio = false
        sessionHasStopSecondPass = false
        sessionStopSecondPassTurnedOff = false
        sessionHasStallBackfill = false
        stallBackfillTasks.forEach { $0.cancel() }
        stallBackfillTasks = []
        stallBackfillsInFlight = []
        earlyPolishRun?.cancel()
        earlyPolishRun = nil
    }

    /// Live Auto-Paste preflight for Secure Keyboard Entry: a live session
    /// whose every synthetic keystroke would be swallowed SILENTLY (posting
    /// reports success, delivery never happens) must not start — and must be
    /// refused BEFORE managed-backend startup, or a cold backend would run a
    /// lengthy install/download for a doomed session. Fires the refuse UX
    /// (sound + menu bar icon + popover line, from a fresh verdict capture),
    /// resets any overlay panel a prior failed commit intentionally left
    /// visible, and returns true when the start was refused. Overlay Buffer
    /// sessions are never refused: their pipeline still produces text and the
    /// commit falls back to the clipboard (#89 split behavior).
    ///
    /// While some Claude Code mod is attached, the refusal waits for the
    /// session's route (`afterRouteResolved`): a mod that takes the deltas
    /// posts no key, so Secure Keyboard Entry stops nothing (#1645).
    func refuseLiveStartForSecureInputIfNeeded(
        outputMode requestedOutputMode: DictationOutputMode,
        afterRouteResolved: Bool = false
    ) -> Bool {
        guard requestedOutputMode == .liveAutoPaste,
              TerminalTargetDetector.isSecureKeyboardEntryEnabled()
        else { return false }
        if afterRouteResolved {
            guard !(context.agentPromptRoute is ClaudeModPromptRoute) else {
                Log.target.notice("Secure Keyboard Entry is on; the session's mod takes the live text")
                return false
            }
        } else if context.claudeModChannels?.hasAttachedChannels == true,
                  let target = TerminalScreenContextSource.frontmostTarget(),
                  TerminalScreenAllowlist.isSupported(target.bundleID) {
            // Only a terminal can hold a session the mod takes.
            return false
        }
        captureSessionTargetVerdict()
        applyPreCapturedSessionTargetVerdict()
        statusText = StatusStrings.liveDictationBlockedBySecureInput
        overlayBufferCoordinator.reset()
        Log.target.warning(
            "live dictation start refused: Secure Keyboard Entry is enabled"
        )
        clearLatchedSessionMetadata()
        return true
    }

    func beginDictationAfterManagedBackendIfNeeded(outputMode: DictationOutputMode? = nil) {
        let requestedOutputMode = outputMode ?? settings.dictationOutputMode
        if refuseLiveStartForSecureInputIfNeeded(outputMode: requestedOutputMode) {
            return
        }
        let needsManagedDictation = settings.dictationBackendMode == .managedLocal
        let needsManagedPolishing = isManagedPolishingRequired(outputMode: requestedOutputMode)
        managedPolishingSkippedAtStart = false

        guard needsManagedDictation || needsManagedPolishing else {
            phase = .connecting
            managedStartupTask?.cancel()
            let startupTaskID = UUID()
            managedStartupTaskID = startupTaskID
            managedStartupTask = Task { @MainActor [weak self, startupTaskID] in
                guard let self else { return }
                defer {
                    if self.managedStartupTaskID == startupTaskID {
                        self.managedStartupTask = nil
                        self.managedStartupTaskID = nil
                    }
                }
                // Same staleness pre-check as the managed path below: a start
                // that was cancelled or superseded before this task ran must
                // not enter beginDictationSession at all — its cleanup would
                // otherwise run against the successor's freshly-latched state.
                guard !Task.isCancelled, self.managedStartupTaskID == startupTaskID
                else { return }
                await self.beginDictationSession(outputMode: outputMode)
            }
            return
        }

        phase = .connecting
        statusText = managedBackendStartupStatusText(
            dictation: needsManagedDictation,
            polishing: needsManagedPolishing
        )

        managedStartupTask?.cancel()
        let startupTaskID = UUID()
        managedStartupTaskID = startupTaskID
        managedStartupTask = Task { @MainActor [weak self, startupTaskID] in
            guard let self else { return }
            let statusUpdates = self.backendManager.statusUpdates
            let statusMirrorTask = Task { @MainActor [weak self, startupTaskID] in
                await self?.mirrorManagedStartupStatus(
                    statusUpdates,
                    startupTaskID: startupTaskID,
                    dictation: needsManagedDictation,
                    polishing: needsManagedPolishing
                )
            }
            await Task.yield()
            defer {
                statusMirrorTask.cancel()
                if self.managedStartupTaskID == startupTaskID {
                    self.managedStartupTask = nil
                    self.managedStartupTaskID = nil
                }
            }
            // With both helpers bundled, polishing gets ready beside the
            // dictation engine and never holds it while its model downloads
            // or after it failed: the dictation goes in unpolished instead of
            // waiting for gigabytes or refusing (#1933).
            let splitsPolishing = needsManagedDictation && needsManagedPolishing
            let polishingReady: Task<Void, Never>? = splitsPolishing
                ? Task { @MainActor [weak self] in
                    try? await self?.backendManager.ensureReady(dictation: false, polishing: true)
                }
                : nil
            do {
                try await withTaskCancellationHandler {
                    try await self.backendManager.ensureReady(
                        dictation: needsManagedDictation,
                        polishing: needsManagedPolishing && !splitsPolishing
                    )
                    // A helper that is only starting is seconds away: the
                    // dictation waits for it, as before.
                    if let polishingReady, self.backendManager.polishdStatus == .starting {
                        await polishingReady.value
                    }
                } onCancel: {
                    polishingReady?.cancel()
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.abortConnectingSession()
                // Someone else cancelled the work this session was waiting on —
                // the Engines pane's Pause/Cancel buttons, or a settings change
                // that stops the backend — and this task was not cancelled with
                // it. That is a user action, not a backend failure: unwind the
                // connect without an alert. The abort above still has to run,
                // or `isConnectingRealtimeSession` stays latched and blocks
                // every later start.
                if error is CancellationError {
                    self.statusText = StatusStrings.ready
                    return
                }
                self.handleManagedBackendStartupFailure(error)
                return
            }

            guard !Task.isCancelled else { return }
            // Polishing turned off while the helpers started: nothing is left
            // to wait for, so the dictation goes ahead unpolished. A backend
            // mode that moved off managed unwinds the connect; returning with
            // the latch set would refuse every later start (LVX-72).
            let polishingStillManaged = self.settings.llmPolishingEnabled
                && self.settings.polishingBackendMode == .managedLocal
            guard (!needsManagedDictation || self.settings.dictationBackendMode == .managedLocal),
                  (!needsManagedPolishing
                      || !self.settings.llmPolishingEnabled
                      || polishingStillManaged),
                  self.isConnectingRealtimeSession
            else {
                if self.isConnectingRealtimeSession {
                    Log.backends.notice("managed startup superseded by a settings change; connect aborted")
                    self.abortConnectingSession()
                    self.statusText = StatusStrings.ready
                }
                return
            }
            if splitsPolishing, polishingStillManaged, self.backendManager.polishdStatus != .ready {
                Log.polishing.notice("dictation starts before the polishing helper is ready")
                self.managedPolishingSkippedAtStart = true
            }
            await self.beginDictationSession(outputMode: outputMode)
            // beginDictationSession re-checks secure input and may refuse
            // HERE — long after the initiating gesture ended (a toggle tap
            // ends immediately; a hold may release while the backend boots).
            // With no gesture-end event left, the refusal signals would
            // wedge (Codex finding, round 8). Mirror the refused-tap
            // contract: the sound fired and the popover line stays; the
            // icon and "Blocked" status end with the attempt.
            if !self.shortcuts.isDictationAttemptGestureActive {
                self.clearSecureInputRefusalSignalsIfAttemptEnded()
            }
        }
    }

    /// Shows the managed backends' progress (a model download, a start) on
    /// the status line while a start waits for them. Ends when the start it
    /// belongs to ends or is superseded.
    private func mirrorManagedStartupStatus(
        _ statusUpdates: AsyncStream<ManagedBackendStatusUpdate>,
        startupTaskID: UUID,
        dictation needsManagedDictation: Bool,
        polishing needsManagedPolishing: Bool
    ) async {
        for await _ in statusUpdates {
            if Task.isCancelled || managedStartupTaskID != startupTaskID {
                return
            }
            guard (!needsManagedDictation || settings.dictationBackendMode == .managedLocal),
                  (!needsManagedPolishing
                      || (settings.llmPolishingEnabled
                          && settings.polishingBackendMode == .managedLocal)),
                  isConnectingRealtimeSession
            else { continue }
            statusText = managedBackendStartupStatusText(
                dictation: needsManagedDictation,
                polishing: needsManagedPolishing
            )
        }
    }

    /// The start went ahead of the bundled polishing helper, polishing is
    /// on for `outputMode`, and the helper is still not ready: the dictation
    /// is committed as spoken.
    func managedPolishingIsUnavailable(outputMode: DictationOutputMode) -> Bool {
        managedPolishingSkippedAtStart
            && isManagedPolishingRequired(outputMode: outputMode)
            && backendManager.polishdStatus != .ready
    }

    func cancelManagedStartupTask() {
        // Cancelling the caller also asks BackendManager to abort its in-flight
        // startup, including any child model downloader process.
        managedStartupTask?.cancel()
        managedStartupTask = nil
        managedStartupTaskID = nil
    }

    private func managedBackendStartupStatusText(dictation: Bool, polishing: Bool) -> String {
        if dictation, case .preparingModel(let progress) = backendManager.speechdStatus {
            return modelDownloadStartupText(kind: "dictation", progress: progress)
        }
        if polishing, case .preparingModel(let progress) = backendManager.polishdStatus {
            return modelDownloadStartupText(kind: "polishing", progress: progress)
        }
        if !dictation, polishing {
            return "Starting polishing backend..."
        }
        return "Starting dictation backend..."
    }

    private func modelDownloadStartupText(kind: String, progress: ModelDownloadProgress) -> String {
        guard let fraction = progress.fraction else {
            // No byte total yet: could be a warm-cache no-op check.
            return "Preparing \(kind) model..."
        }
        return "Downloading \(kind) model (\(Int((fraction * 100).rounded()))%)..."
    }

    private func handleManagedBackendStartupFailure(_ error: Error) {
        let summary = error.localizedDescription.trimmed.isEmpty
            ? String(describing: error)
            : error.localizedDescription
        let technicalDetails: String?
        let popoverError: String
        if let managedError = error as? ManagedBackendManagerError {
            technicalDetails = normalizedFailureDetails(managedError.technicalDetails)
            popoverError = "\(managedError.backendName) failed to start."
        } else {
            technicalDetails = summary
            popoverError = "Managed backend failed to start."
        }
        let message = "Unable to start the managed backend: \(summary)"
        statusText = "Managed backend failed."
        // lastError renders in the menu-bar popover, which never shows long
        // text (AGENTS.md); the full story goes to the alert and the log.
        lastError = popoverError
        logConnectionFailure(message: message, technicalDetails: technicalDetails)
        markRecentConnectionFailureIndicator()
        presentConnectionFailureAlert(
            title: "Managed backend failed",
            message: message,
            technicalDetails: technicalDetails
        )
    }

    /// A session start: prepare, then connect. Nothing suspends between the
    /// two halves, so the socket dials exactly the configuration the start
    /// snapshotted.
    func beginDictationSession(outputMode: DictationOutputMode? = nil) async {
        guard let configuration = await prepareDictationSession(outputMode: outputMode) else {
            return
        }
        connectDictationSession(configuration)
    }

    /// Everything a start does before the socket opens: the resets, the
    /// settings snapshot the connect dials (endpoint, key, model), the checks
    /// that can refuse the start, and the samples taken while the app the
    /// user dictates into is still frontmost. Nil means the start ended here,
    /// after reporting why and cleaning up.
    func prepareDictationSession(
        outputMode: DictationOutputMode? = nil
    ) async -> RealtimeSessionConfiguration? {
        let requestedOutputMode = outputMode ?? settings.dictationOutputMode
        resetForNewSessionAttempt(outputMode: requestedOutputMode)

        let provider = settings.realtimeProvider
        guard let endpoint = settings.resolvedWebSocketURL(for: provider) else {
            handleConnectFailure(reason: .invalidEndpoint)
            clearLatchedSessionMetadata()
            return nil
        }

        if !selectedInputDeviceID.isEmpty,
           !availableInputDevices.contains(where: { $0.id == selectedInputDeviceID })
        {
            statusText = "Selected microphone unavailable."
            lastError = "Selected microphone is unavailable. Reconnect it or choose another input."
            clearLatchedSessionMetadata()
            return nil
        }

        let model = settings.effectiveModelName(for: provider)
        // The bearer token is part of the same snapshot as endpoint and model:
        // `trimmedAPIKey` resolves by the CURRENT dictation mode, and the
        // screen-context capture below suspends (AppleScript, ssh) long enough
        // for Settings to flip the mode. Read at connect time, an External URL
        // session would carry the Mistral key to the user's own server, or a
        // Mistral session the external key to api.mistral.ai (GLM review,
        // 2026-09-16). One mode, one snapshot: client, endpoint, model, key.
        let apiKey = settings.trimmedAPIKey
        let usageBackend = Self.usageBackend(for: settings.dictationBackendMode)
        // Same snapshot: the terms are cut for the model this session dials.
        let modelCapabilities = settings.dictationModelCapabilities
        let sessionLanguage = settings.sessionDictationLanguage
        // Pick THIS session's client before anything else touches one: from
        // here to the stop, every send, poll and disconnect goes to the latched
        // client, whatever Settings does in the meantime.
        latchActiveRealtimeClient()
        // Reset the realtime client from any prior session before reconnecting.
        activeRealtimeClient.disconnect()
        let preferredInputID = selectedInputDeviceID.isEmpty ? nil : selectedInputDeviceID
        sessionProvider = provider
        sessionModelName = model

        let accessibilityBlockedAtStart = surfaceLiveAutoPasteAccessibilityWarningIfNeeded()

        // Capture the AX anchor now, while the user's text field still has focus.
        // By the time the WebSocket connects and startOverlayBufferSession() runs,
        // our app may have taken focus and the original AX element will be gone.
        preResolvedOverlayAnchor = isOverlayBufferModeEnabled
            ? overlayBufferCoordinator.resolveAnchorNow()
            : nil

        // Same timing rationale as the anchor: sample the terminal-like
        // verdict and Secure Keyboard Entry state while the app the user
        // started dictation in is still frontmost, not after connect.
        // Re-checked here as well as at the managed-backend entry: secure
        // input may have turned ON while a cold backend was booting, and
        // direct callers skip that entry point entirely.
        if refuseLiveStartForSecureInputIfNeeded(outputMode: requestedOutputMode) {
            return nil
        }
        captureSessionTargetVerdict()
        // Same timing rationale again, and the last chance to take it: the
        // overlay takes focus once the socket connects, and screen context must
        // record what the user could see as they chose their words.
        let ownerTaskID = managedStartupTaskID
        sessionStartGeneration &+= 1
        let startGeneration = sessionStartGeneration
        phase = .connecting
        await captureTerminalScreenContextForSession(isCurrent: {
            !Task.isCancelled && self.ownsSessionStart(generation: startGeneration, ownerTaskID: ownerTaskID)
        })
        // Before the ownership check, which then covers this wait too.
        let startContextBias = await realtimeStartContextBias(
            endpoint: endpoint, capabilities: modelCapabilities)
        let ownsSharedSessionState = ownsSessionStart(generation: startGeneration, ownerTaskID: ownerTaskID)
        guard !Task.isCancelled, isConnectingRealtimeSession, ownsSharedSessionState else {
            if ownsSharedSessionState {
                context.discardTerminalScreenCapture()
                clearLatchedSessionMetadata()
                leavePhase(.connecting)
            }
            return nil
        }
        if refuseLiveStartForSecureInputIfNeeded(outputMode: requestedOutputMode, afterRouteResolved: true) {
            context.discardTerminalScreenCapture()
            leavePhase(.connecting)
            return nil
        }
        refreshInsertionScalarTracingForSession()

        audio.audioChunkBuffer.clear()
        transcript.resetForNewSession()
        firstChunkPreprocessor.reset()
        overlayBufferCoordinator.reset()
        realtimeFinalizationLastActivityAt = nil
        stopReplaysReconnectGap = false
        // The previous dictation's relay may still answer: its refusals must
        // not reach this dictation's buffers (#1466).
        textInsertion.retirePromptRelay(endingDictation: true)
        textInsertion.clearPendingText()
        textInsertion.resetDiagnostics()

        // Keep the Accessibility warning as the status line when it applies, so
        // the warning isn't clobbered by the generic "Connecting..." text.
        if !accessibilityBlockedAtStart {
            statusText = "Connecting to realtime backend..."
        }
        debugLog(
            "beginDictationSession endpoint=\(endpoint.absoluteString) model=\(model) input=\(preferredInputID ?? "default")"
        )

        return RealtimeSessionConfiguration(
            endpoint: endpoint,
            apiKey: apiKey,
            model: model,
            usageBackend: usageBackend,
            contextBias: startContextBias,
            language: sessionLanguage
        )
    }

    /// The terms a realtime socket takes at session start, cut as the
    /// session's model takes them; empty for a model that takes none.
    /// Voxtral Realtime 3 locks its session at the first audio chunk, so a
    /// term not listed here never reaches it (#1944).
    ///
    /// The user's own terms go to any endpoint. With the trusted-endpoint
    /// opt-in, so does what the second pass would send from the joined
    /// session and its project: learned and group terms, the agent's
    /// proposals where repo vocabulary may go, and the session's terms. Not
    /// the screen's, which hold the most terms nobody is about to say. The
    /// project's git root is waited for at most
    /// `StopSecondPass.repositoryRootBound`, as at stop, through the lookup
    /// the capture already started when it needs one.
    func realtimeStartContextBias(
        endpoint: URL, capabilities: DictationModelCapabilities
    ) async -> [String] {
        guard capabilities != .audioOnly else { return [] }
        let contextTrusted = PolishContextClipboardReader.isPermittedContextEndpoint(
            endpoint, trustedEndpointEnabled: settings.polishContextTrustedEndpointEnabled)
        // The capture started the join's own root lookup, which holds the
        // single-flight gate: wait for its answer (bounded like any lookup)
        // rather than race it, or the project's group stays unknown and the
        // list takes every group's terms (Codex review, 2026-11-04).
        if contextTrusted { await joinedRepositoryRootLookup?.value }
        let join = context.claudeSessionJoin
        var terms = StopSecondPass.ContextTerms()
        if contextTrusted {
            terms.session = StopSecondPass.speakableTerms(
                in: context.claudeSessionTextIfEnabled(join: join, endpointURL: endpoint))
        }
        return await contextBias(
            from: contextTermSources(
                endpoint: endpoint, contextTrusted: contextTrusted, join: join, context: terms),
            cut: capabilities.sessionTerms(from:),
            logLabel: "realtime start terms")
    }

    /// Whether the start that took `generation` and `ownerTaskID` before its
    /// capture still owns the shared capture and session metadata. A later
    /// start that reached `prepareDictationSession` took a new generation; one
    /// still waiting for its backend holds a different startup task ID. A nil
    /// ID with an unchanged generation means a canceller only cleared the
    /// slot: cleanup is the start's own, and resetting the connecting flag
    /// there also heals a cancel path that never called
    /// `abortConnectingSession`.
    private func ownsSessionStart(generation: UInt64, ownerTaskID: UUID?) -> Bool {
        sessionStartGeneration == generation
            && (managedStartupTaskID == ownerTaskID || managedStartupTaskID == nil)
    }

    /// The user's own terms, as the stall backfill sends them, cut as the
    /// model takes them: what a transcription with no session behind it
    /// (a recorded file) can send. Empty for a model that takes none. `capabilities` comes from the same snapshot as
    /// the session's model and key (`SettingsStore.dictationModelCapabilities`).
    static func realtimeContextBias(
        settings: SettingsStore, dictionary: ReplacementDictionary?,
        capabilities: DictationModelCapabilities
    ) -> [String] {
        capabilities.sessionTerms(from: StopSecondPass.candidates(
            userTerms: settings.polishSpeakerTerms,
            dictionarySpellings: dictionary?.entries.map(\.replaceWith) ?? [],
            learnedTerms: [],
            contextTrusted: false
        ))
    }

    /// Who the usage ledger charges a dictation in `mode` to. The Mistral
    /// client files its own sockets under `.mistral`.
    static func usageBackend(for mode: BackendMode) -> UsageEntry.Backend {
        switch mode {
        case .managedLocal: return .bundledHelper
        case .externalURL: return .userServer
        case .mistralAPI: return .mistral
        // Never a dictation mode; Anthropic's spend is not priced yet.
        case .anthropicAPI: return .userServer
        }
    }

    /// Opens the socket for a prepared start, and arms its timeout. It dials
    /// exactly the configuration it is handed and checks nothing, so its
    /// callers are `beginDictationSession` and the one test that needs the
    /// gap between the halves.
    func connectDictationSession(_ configuration: RealtimeSessionConfiguration) {
        // Latched, not rebuilt: a mid-session reconnect (#380) dials exactly
        // what this session opened with, even if Settings moved on since.
        sessionRealtimeConfiguration = configuration
        sessionUsesManagedSpeechHelper = settings.dictationBackendMode == .managedLocal

        do {
            try activeRealtimeClient.connect(configuration: configuration)
            // Read back with no suspension in between, so the socket this call
            // opened cannot report in before the session knows its name.
            sessionConnectionGeneration = activeRealtimeClient.connectionGeneration
            scheduleConnectTimeout()
            lookUpRealtimeContextLimit(for: configuration)
        } catch {
            abortConnectingSession(disconnectSocket: false)
            handleConnectFailure(reason: .connectThrew(rawError: error.localizedDescription))
            debugLog("beginDictationSession failed error=\(error.localizedDescription)")
            return
        }
        startSessionMicrophone()
    }

    /// Gives the client the server's context budget (#1139). Every session
    /// starts with none; an External URL session gets one once its server
    /// answers, well before a take reaches the limit. speechd and Mistral
    /// sessions never roll over.
    private func lookUpRealtimeContextLimit(for configuration: RealtimeSessionConfiguration) {
        realtimeContextLimitLookupID &+= 1
        let lookupID = realtimeContextLimitLookupID
        activeRealtimeClient.setContextBudget(nil)
        guard configuration.usageBackend == .userServer,
              let lookup = dependencies.realtimeContextLimit
        else { return }
        let client = activeRealtimeClient
        Task { @MainActor [weak self] in
            let budget = await lookup(configuration)
            // The lookup id alone: the answer often lands while the socket
            // is still opening, before the session counts as dictating. A
            // budget left on an idle client is reset by the next connect.
            guard let self, self.realtimeContextLimitLookupID == lookupID else { return }
            client.setContextBudget(budget)
        }
    }

    /// Opens the microphone while the socket opens, not after (#527): people
    /// speak as they press, and nothing before the first buffer is ever
    /// captured. Measured on the owner's Mac, waiting for the socket cost
    /// 0.25–0.65 s of speech on the Mistral API. Until the connect lands, the
    /// chunks wait in the chunk buffer, whose send loop starts at connect,
    /// and every failed or cancelled connect stops the microphone again in
    /// `abortConnectingSession`.
    private func startSessionMicrophone() {
        let preferredInputID = selectedInputDeviceID.isEmpty ? nil : selectedInputDeviceID
        let chunkBuffer = audio.audioChunkBuffer
        let recording = audio.sessionRecording
        let timeline = sessionCaptureTimeline
        let micLevel = micLevelFeed()
        do {
            try audio.startSessionAudioCapture(
                preferredDeviceID: preferredInputID,
                fullQualityChunkHandler: fullQualityChunkHandler()
            ) { chunk in
                timeline?.markFirstBuffer()
                chunkBuffer.append(chunk)
                recording.append(chunk)
                micLevel(chunk)
            }
            timeline?.markMicStarted()
        } catch {
            abortConnectingSession()
            setRealtimeIndicatorIdle()
            statusText = "Failed to start dictation."
            lastError = error.localizedDescription
            Log.dictation.error("Failed to start microphone at session start: \(error.localizedDescription, privacy: .public)")
            debugLog("startSessionMicrophone failed error=\(error.localizedDescription)")
        }
    }

    /// The microphone runs while the socket opens (`startSessionMicrophone`),
    /// so a device or channel picked then must restart it: nothing else
    /// re-applies the selection once the session listens (#1628). The
    /// connect goes on; what was captured so far stays in the buffer.
    func restartConnectingSessionMicrophone(reason: String) {
        guard isConnectingRealtimeSession, audio.captureDeviceID != nil, audio.capturesFromMicrophone else { return }
        Log.dictation.info("restarting the microphone while connecting: \(reason, privacy: .public)")
        audio.stopSessionAudioCapture()
        startSessionMicrophone()
    }

    /// Feeds the full-quality recording, or nil when this session keeps no
    /// full-quality audio: the capture then runs no second conversion.
    func fullQualityChunkHandler() -> MicrophoneCaptureService.FullQualityChunkHandler? {
        guard sessionKeepsFullQualityAudio else { return nil }
        let recording = audio.fullQualityRecording
        return { pcm, sampleRate in recording.append(pcm, sampleRate: sampleRate) }
    }

    /// Feeds the overlay's level bars (#1074) from the capture queue: the
    /// meter smooths each chunk there and posts to the main actor at most
    /// `MicLevelMeter.postsPerSecond` times a second of audio.
    func micLevelFeed() -> @Sendable (Data) -> Void {
        let meter = MicLevelMeter()
        return { [weak self] chunk in
            guard let level = meter.ingest(pcm16: chunk) else { return }
            Task { @MainActor [weak self] in
                self?.overlayBufferCoordinator.updateMicLevel(level)
            }
        }
    }

    /// Clears what the previous attempt left behind, and latches this one's
    /// output mode, start time and replacement dictionary.
    private func resetForNewSessionAttempt(outputMode requestedOutputMode: DictationOutputMode) {
        lastSocketErrorMessage = nil
        // A new session starts: retire any prior "Copy raw transcript"
        // affordance so it never references a stale, unrelated transcript.
        lastPolishChangedRawTranscript = nil
        polishAndCommitTask?.cancel()
        polishAndCommitTask = nil
        // A go-to of the last Live dictation must not focus a pane, or end a
        // prompt relay, in this one.
        resetLiveSpokenCommandsForSession()
        stopFinalizationTask?.cancel()
        stopFinalizationTask = nil
        finalizationWatchdogTask?.cancel()
        finalizationWatchdogTask = nil
        cancelConnectTimeout()
        cancelRealtimeReconnect()
        quitHoldsStoppedSession = false
        leavePhase(.finalizing)
        leavePhase(.connecting)
        // Every attempt starts with a fresh secure-input sample: a stale
        // `true` from a previously refused start would keep the warning icon
        // lit through an attempt that exits early for an unrelated reason
        // (invalid endpoint, missing mic) and mask that failure (Codex
        // review finding on #90). The refuse path / verdict apply below
        // re-set it from the fresh sample.
        sessionSecureInputActive = false
        // Same rule for the join badge, and it matters more: a stale `.joined`
        // from the previous dictation would tell the user THIS one is grounded
        // in a session it never resolved. An attempt that exits before the
        // capture runs (invalid endpoint, missing mic) must show nothing.
        sessionClaudeJoinBadge = .hidden
        clearLatchedSessionMetadata()
        sessionOutputMode = requestedOutputMode
        sessionStoppedBySpokenPhrase = false
        sessionStartedAt = Date()
        sessionStoppedAt = nil
        sessionCaptureTimeline = CaptureTimeline(
            pressedAt: dependencies.clock.now(), now: dependencies.clock.now)
        latchSessionAudio(outputMode: requestedOutputMode)
        armEarlyPolish(outputMode: requestedOutputMode)
        sessionReplacementDictionary = StopCommitCoordinator.effectiveReplacementDictionary(
            settings: settings,
            appConfigStore: appConfigStore
        )
        setRealtimeIndicatorIdle()
    }

    /// Overlay Buffer with polishing polishes settled pieces while the user
    /// speaks (#709), unless early polish is off: then the stop polishes the
    /// whole text, as before #709. Not with a second pass: its text replaces
    /// the realtime text the pieces were polished from, and Mistral's
    /// realtime stream settles nothing before the stop anyway. Latched after `latchSessionAudio`,
    /// which decides the second pass.
    func armEarlyPolish(outputMode: DictationOutputMode) {
        earlyPolishRun?.cancel()
        earlyPolishRun = nil
        guard outputMode == .overlayBuffer, settings.earlyPolishEnabled, !sessionHasStopSecondPass,
            !managedPolishingIsUnavailable(outputMode: outputMode),
            let configuration = settings.llmPolishingConfiguration
        else { return }
        earlyPolishRun = EarlyPolishRun(
            service: llmPolishingService,
            configuration: configuration,
            templates: { [weak self] in
                self?.earlyPolishTemplates() ?? LLMPromptTemplates(systemContent: "", userContent: "")
            },
            now: dependencies.clock.now
        )
    }

    /// The templates the stop would pick for this session's target and join
    /// as they are now; the stop discards the pieces if its own differ.
    private func earlyPolishTemplates() -> LLMPromptTemplates {
        StopCommitCoordinator.promptTemplates(
            profile: StopCommitCoordinator.polishProfile(
                forTargetBundleID: resolveTargetAppBundleID(),
                claudeJoin: context.claudeSessionJoin,
                claudeProjectFocused: context.claudeProjectFocused,
                settings: settings
            ),
            settings: settings,
            appConfigStore: appConfigStore,
            projectNames: polishProjectNames(join: context.claudeSessionJoin),
            skillNames: polishSkillNames()
        )
    }

    /// Whether this session's audio goes to the audio store, and whether it
    /// is kept in memory for a second pass on stop (#317). Latched here: a
    /// setting flipped mid-dictation applies to the next. Only the first
    /// latch lets the audio reach the disk.
    func latchSessionAudio(outputMode: DictationOutputMode) {
        sessionStoresAudio = settings.dictationAudioEnabled
            && settings.dictationHistoryRetention.savesDictations
        sessionKeepsFullQualityAudio = sessionStoresAudio && settings.dictationAudioFullQualityEnabled
        audio.fullQualityRecording.begin(enabled: sessionKeepsFullQualityAudio)
        let isOverlay = outputMode == .overlayBuffer
        let isMistralOverlay = isOverlay && settings.dictationBackendMode == .mistralAPI
        let hasBundledPass = isOverlay && settings.dictationBackendMode == .managedLocal
            && settings.bundledSecondPassModelDirectory != nil
        sessionHasStopSecondPass = hasBundledPass
            || (isMistralOverlay && settings.mistralStopSecondPassEnabled)
        sessionStopSecondPassTurnedOff = isMistralOverlay && !settings.mistralStopSecondPassEnabled
        // The stalls are Mistral's.
        sessionHasStallBackfill = isMistralOverlay
        audio.sessionRecording.begin(
            enabled: sessionStoresAudio || sessionHasStopSecondPass || sessionHasStallBackfill)
    }

    /// Kept audio turned off in Settings: a dictation in progress saves none
    /// either, even if the switch goes back on before it stops. The 16 kHz
    /// recording stays while the second pass or the stall backfill reads it
    /// (#2060).
    func stopKeepingSessionAudio() {
        sessionStoresAudio = false
        sessionKeepsFullQualityAudio = false
        audio.fullQualityRecording.begin(enabled: false)
        guard !sessionHasStopSecondPass, !sessionHasStallBackfill else { return }
        audio.sessionRecording.begin(enabled: false)
    }

    /// Fail fast on Live Auto-Paste without Accessibility trust: transcribed
    /// text would have nowhere to go. Refresh trust once (the user may have
    /// just granted it), then warn + prompt before opening the socket. We do
    /// NOT abort — the keyboard-event fallback can still type into some apps,
    /// and the prompt's polling clears the warning once Accessibility lands.
    /// The warning is surfaced both as the status line and the red error in
    /// the popover, so it can't be missed before the user speaks.
    /// Returns whether the warning is up.
    private func surfaceLiveAutoPasteAccessibilityWarningIfNeeded() -> Bool {
        let accessibilityBlockedAtStart: Bool
        if isLiveAutoPasteModeEnabled, !textInsertion.isAccessibilityTrusted {
            textInsertion.refreshAccessibilityTrustState()
            accessibilityBlockedAtStart = !textInsertion.isAccessibilityTrusted
        } else {
            accessibilityBlockedAtStart = false
        }
        if accessibilityBlockedAtStart {
            statusText = StatusStrings.pasteBlockedByAccessibilityPermission
            lastError = Self.liveAutoPasteAccessibilityWarningMessage
            textInsertion.requestAccessibilityPermissionIfNeeded()
            debugLog("live auto-paste started without accessibility trust; surfacing warning")
        }
        return accessibilityBlockedAtStart
    }

    /// The socket is open and the microphone already runs
    /// (`startSessionMicrophone`): start sending what it captured.
    func beginListeningAfterConnection() {
        phase = .dictating
        // Here, not at connect: a connect that times out or is refused
        // must never leave other audio down. Both output modes duck.
        audio.audioDucking.duckForSessionStart()
        escapeCancelHandler.start()
        applyPreCapturedSessionTargetVerdict()
        statusText = "Listening..."
        audio.restartAudioSendTask(
            client: activeRealtimeClient,
            debugLoggingEnabled: debugLoggingEnabled,
            alignedToSpeechHelperSteps: sessionUsesManagedSpeechHelper,
            sleep: dependencies.clock.sleep
        )
        audio.restartCommitTask(client: activeRealtimeClient, sleep: dependencies.clock.sleep)
        if isLiveAutoPasteModeEnabled {
            textInsertion.restartInsertionRetryTask(sleep: dependencies.clock.sleep) { [weak self] in
                self?.acceptsRealtimeEvents ?? false
            }
        } else {
            textInsertion.stopInsertionRetryTask()
        }
        armSilenceAutoStopIfEnabled()
        armPromptRelayForSession()
        if isOverlayBufferModeEnabled {
            startOverlayBufferSession()
        } else {
            overlayBufferCoordinator.reset()
            configureLiveAutoPasteReplacementCorrectorForSession()
        }
        // The monitor's recovery restarts the microphone, which would mix
        // the room into a session that is fed from a file.
        if audio.capturesFromMicrophone {
            audio.healthMonitor.start(
                microphone: audio.microphone,
                callbacks: makeHealthMonitorCallbacks(),
                clock: dependencies.clock,
                captureInputID: audio.captureDeviceID
            )
        }
    }

    func makeHealthMonitorCallbacks() -> AudioCaptureHealthMonitor.Callbacks {
        let chunkBuffer = audio.audioChunkBuffer
        let recording = audio.sessionRecording
        let fullQuality = fullQualityChunkHandler()
        let mic = audio.microphone
        let audio = audio
        let micLevel = micLevelFeed()
        return AudioCaptureHealthMonitor.Callbacks(
            refreshMicrophoneInputs: { [weak self] in
                self?.refreshMicrophoneInputs()
            },
            stopForSilentInput: { [weak self] in
                self?.stopDictationForSilentMicrophone()
            },
            stopForUnavailableInput: { [weak self] in
                self?.stopDictationForUnavailableMicrophone()
            },
            isDictating: { [weak self] in
                self?.isDictating ?? false
            },
            selectedInputDeviceID: { [weak self] in
                self?.selectedInputDeviceID ?? ""
            },
            availableInputDevices: { [weak self] in
                self?.availableInputDevices ?? []
            },
            setStatus: { [weak self] status in
                self?.statusText = status
            },
            setError: { [weak self] error in
                self?.lastError = error
            },
            clearError: { [weak self] error in
                if self?.lastError == error { self?.lastError = nil }
            },
            restartMicrophone: { [weak self] preferredInputID in
                try mic.start(
                    preferredDeviceID: preferredInputID,
                    preferredInputChannel: self?.selectedInputChannel ?? 0,
                    fullQualityChunkHandler: fullQuality
                ) { chunk in
                    // The same destinations as the first start: a
                    // recovered microphone keeps feeding the kept audio.
                    chunkBuffer.append(chunk)
                    recording.append(chunk)
                    micLevel(chunk)
                }
                audio.noteCaptureRestarted(on: preferredInputID)
            }
        )
    }

    // MARK: - Stop Finalization

    func scheduleStopFinalization() {
        stopFinalizationTask?.cancel()
        stopFinalizationTask = Task { [weak self] in
            guard let self else { return }
            guard self.isFinalizingStop else { return }

            if !self.activeRealtimeClient.isConnected {
                self.debugLog("socket already disconnected before final commit; finishing stop")
                self.finishStopOnClosedSocket()
                return
            }
            let clock = self.dependencies.clock
            let startedAt = clock.now()
            self.realtimeFinalizationLastActivityAt = startedAt
            self.activeRealtimeClient.sendCommit(final: true)
            // When the final commit left for the server. Until the session is
            // ready the commit and the audio before it wait in the client
            // (a server that never sends `session.created` is reached only
            // after the 3 s compatibility fallback, a rollover holds them
            // until the retiring socket's `done`), and an idle close there
            // drops the whole tail (#1456). Only the timeout bounds that wait.
            var sentAt: Date?
            // Cancelled when a closed socket hands the stop to a reconnect
            // (`finishStopOnClosedSocket`): the run owns it from there.
            while self.isFinalizingStop, !Task.isCancelled {
                if !self.activeRealtimeClient.isConnected {
                    Log.backends.notice("stop finalization: the socket closed; finishing the stop")
                    self.finishStopOnClosedSocket()
                    return
                }

                let now = clock.now()
                let elapsed = now.timeIntervalSince(startedAt)
                if sentAt == nil, self.activeRealtimeClient.isSessionReady {
                    sentAt = now
                }
                let lastActivity = max(self.realtimeFinalizationLastActivityAt ?? startedAt, sentAt ?? now)
                let inactivity = now.timeIntervalSince(lastActivity)

                if elapsed >= self.stopFinalizationTimeout {
                    Log.backends.error(
                        "stop finalization timed out after \(self.stopFinalizationTimeout, privacy: .public) s; disconnecting with what arrived"
                    )
                    self.activeRealtimeClient.disconnect()
                    self.finishStoppedSession(promotePendingSegment: true)
                    return
                }

                if !self.stopReplaysReconnectGap,
                   let sentAt, now.timeIntervalSince(sentAt) >= TimingConstants.finalizationMinimumOpen,
                   inactivity >= self.activeRealtimeClient.finalizationInactivityThreshold
                       ?? TimingConstants.finalizationInactivityThreshold
                {
                    Log.backends.notice(
                        "stop finalization idle for \(inactivity, format: .fixed(precision: 2), privacy: .public) s; disconnecting"
                    )
                    self.activeRealtimeClient.disconnect()
                    self.finishStoppedSession(promotePendingSegment: true)
                    return
                }

                await clock.sleep(.seconds(TimingConstants.finalizationPollInterval))
            }
        }
    }

    // MARK: - Connect Timeout

    func scheduleConnectTimeout() {
        cancelConnectTimeout()
        let timeout = TimingConstants.connectTimeout(for: sessionRealtimeConfiguration?.usageBackend)
        let clock = dependencies.clock
        connectTimeoutTask = Task { [weak self] in
            await clock.sleep(.seconds(timeout))
            guard let self, self.isConnectingRealtimeSession else { return }

            await self.resolveConnectTimeout(
                timeoutSeconds: timeout,
                sleepFor: { await clock.sleep(.seconds($0)) }
            )
        }
    }

    func cancelConnectTimeout() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        isResolvingConnectTimeout = false
    }

    func abortConnectingSession(disconnectSocket: Bool = true) {
        // An aborted connect never reaches stopped-session cleanup, so a remote
        // herdr tunnel opened at start would otherwise stay up with nothing
        // left to read from it (review finding 4). Every abort route — the
        // connect timeout, a mic-start failure, a thrown connect, the escape
        // cancel — funnels through here.
        context.closeRemoteHerdrForwards()
        cancelConnectTimeout()
        cancelRealtimeReconnect()
        disarmSilenceAutoStop()
        disarmSpokenStop()
        finalizationWatchdogTask?.cancel()
        finalizationWatchdogTask = nil
        shortcuts.clearPushToTalkShortcutSessionAttempt()
        // A stopped session still finalizing is not this attempt's to end.
        if phase != .finalizing { phase = .idle }
        // An aborted connect never reaches stopped-session cleanup, so the
        // cancellation flag must be cleared here or it leaks into the next
        // session and silently skips its overlay commit.
        wasCancelled = false
        escapeCancelHandler.stop()
        isCompletingStoppedSession = false
        polishAndCommitTask = nil
        clearLatchedSessionMetadata()
        audio.stopMicrophoneIfInitialized()
        audio.audioDucking.restoreAfterSession()
        realtimeFinalizationLastActivityAt = nil
        firstChunkPreprocessor.reset()
        textInsertion.endLiveReplacementSession()
        textInsertion.endPromptRelay()
        overlayBufferCoordinator.reset()
        if disconnectSocket {
            activeRealtimeClient.disconnect()
        }
        audio.healthMonitor.stop()
    }

    // MARK: - Indicator State

    func setRealtimeIndicatorIdle() {
        recentFailureResetTask?.cancel()
        recentFailureResetTask = nil
        realtimeSessionIndicatorState = .idle
    }

    func setRealtimeIndicatorConnected() {
        recentFailureResetTask?.cancel()
        recentFailureResetTask = nil
        realtimeSessionIndicatorState = .connected
    }

    /// The mic the dictation was capturing from was unplugged. The text
    /// captured so far still finalizes and commits; the menu bar icon stays
    /// red through that and for the usual failure window after it.
    func stopDictationForUnavailableMicrophone() {
        Log.dictation.error(
            "Selected microphone became unavailable during dictation; dictation stopped. Reconnect it or select another input."
        )
        stopDictation(reason: "selected input unavailable")
        lastError = Self.microphoneDisconnectedMessage
        holdFailureIndicatorUntilStopCompletes = isFinalizingStop
        markRecentConnectionFailureIndicator()
    }

    /// The mic still sends no frames `silentInputStopSeconds` after the
    /// monitor's last restart: stop and commit what exists rather than keep
    /// recording into nothing (#1865).
    func stopDictationForSilentMicrophone() {
        guard isDictating else { return }
        Log.backends.error(
            "microphone sent no audio \(Int(AudioCaptureHealthMonitor.silentInputStopSeconds), privacy: .public)s after its last restart; stopping the dictation and committing its text"
        )
        // The status line now says why; the monitor's "yet" error would
        // otherwise stay under it until the next dictation.
        if lastError == AudioCaptureHealthMonitor.noAudioFramesYetMessage {
            lastError = nil
        }
        stopOnItsOwn(reason: "microphone sent no audio", status: StatusStrings.microphoneSentNoAudio)
    }

    /// A stop the app decided, not the user: the text so far commits as on
    /// any stop, the icon stays red through the finalization, and the stop
    /// ends on `status` instead of Ready.
    func stopOnItsOwn(reason: String, status: String) {
        stoppedOnItsOwnStatus = status
        stopDictation(reason: reason)
        holdFailureIndicatorUntilStopCompletes = isFinalizingStop
        markRecentConnectionFailureIndicator()
    }

    func markRecentConnectionFailureIndicator() {
        recentFailureResetTask?.cancel()
        realtimeSessionIndicatorState = .recentFailure
        let indicatorDuration = TimingConstants.recentFailureIndicatorDuration
        recentFailureResetTask = Task { [weak self, clock = dependencies.clock] in
            await clock.sleep(.seconds(indicatorDuration))
            guard !Task.isCancelled else { return }
            guard let self else { return }
            guard self.realtimeSessionIndicatorState == .recentFailure else { return }
            guard !self.isConnectingRealtimeSession, !self.isDictating, !self.isFinalizingStop else { return }
            self.realtimeSessionIndicatorState = .idle
            self.recentFailureResetTask = nil
        }
    }

    // MARK: - Connection Failure

    /// Call-site context for a realtime backend connection failure. Each case
    /// carries just enough information for `handleConnectFailure(reason:)` to
    /// classify the failure and build a clear, endpoint-naming message via
    /// `RealtimeConnectionFailureClassifier`.
    enum RealtimeConnectFailureReason: Sendable {
        /// The configured endpoint could not be resolved to a ws/wss URL.
        case invalidEndpoint
        /// `RealtimeClient.connect(_:)` threw synchronously.
        case connectThrew(rawError: String)
        /// The connect timeout fired before the socket opened.
        case timedOut(timeoutSeconds: TimeInterval)
        /// The socket emitted an `.error`/`.disconnected` event while connecting.
        case socketError(message: String?)
        /// The system network path was lost while opening the socket.
        case networkLost
    }

    func resolveConnectTimeout(
        timeoutSeconds: TimeInterval,
        sleepFor: (TimeInterval) async -> Void
    ) async {
        guard isConnectingRealtimeSession else { return }

        if let lastSocketErrorMessage, !lastSocketErrorMessage.trimmed.isEmpty {
            abortConnectingSession()
            handleConnectFailure(reason: .socketError(message: lastSocketErrorMessage))
            return
        }

        isResolvingConnectTimeout = true
        await sleepFor(TimingConstants.connectTimeoutSocketErrorGrace)
        isResolvingConnectTimeout = false

        guard !Task.isCancelled, isConnectingRealtimeSession else { return }

        if let lastSocketErrorMessage, !lastSocketErrorMessage.trimmed.isEmpty {
            abortConnectingSession()
            handleConnectFailure(reason: .socketError(message: lastSocketErrorMessage))
            return
        }

        abortConnectingSession()
        handleConnectFailure(reason: .timedOut(timeoutSeconds: timeoutSeconds))
    }

    func handleConnectFailure(reason: RealtimeConnectFailureReason) {
        let endpointDescription = sanitizedRealtimeEndpointForMessage()

        let kind: RealtimeConnectionFailureKind
        var timeoutSeconds: TimeInterval? = nil
        var rawError: String? = nil

        switch reason {
        case .invalidEndpoint:
            kind = .invalidEndpoint

        case .connectThrew(let errorText):
            kind = classifyConnectError(errorText)
            rawError = errorText.trimmed.isEmpty ? nil : errorText

        case .timedOut(let seconds):
            kind = .timedOut
            timeoutSeconds = seconds

        case .socketError(let message):
            kind = RealtimeConnectionFailureClassifier.classify(socketErrorMessage: message)
            if let message, !message.trimmed.isEmpty {
                rawError = message
            }
        case .networkLost:
            kind = .networkLost
        }

        let description = RealtimeConnectionFailureClassifier.describe(
            kind: kind,
            endpointDescription: endpointDescription,
            timeoutSeconds: timeoutSeconds,
            rawError: rawError
        )

        statusText = description.status
        // Surface the actionable, endpoint-naming message as the primary error so
        // it is visible in the popover; keep the raw system error for logs/alert.
        lastError = description.message
        logConnectionFailure(
            message: description.message,
            technicalDetails: description.technicalDetails
        )
        markRecentConnectionFailureIndicator()
        presentConnectionFailureAlert(
            message: description.message,
            technicalDetails: description.technicalDetails
        )
    }

    private func classifyConnectError(_ rawError: String) -> RealtimeConnectionFailureKind {
        let lowercased = rawError.lowercased()
        if lowercased.contains("must use")
            || lowercased.contains("ws://")
            || lowercased.contains("wss://")
            || lowercased.contains("endpoint must")
        {
            return .invalidEndpoint
        }
        return RealtimeConnectionFailureClassifier.classify(socketErrorMessage: rawError)
    }

    func handleLLMPolishingConnectionFailure(
        title: String = "LLM Polishing Connection Failed",
        message: String,
        technicalDetails: String? = nil,
        publicSummary: String? = nil
    ) {
        let trimmedMessage = message.trimmed
        let resolvedMessage =
            trimmedMessage.isEmpty
            ? "Unable to establish LLM polishing connection."
            : trimmedMessage
        let resolvedDetails = normalizedFailureDetails(technicalDetails)

        statusText = "LLM polishing failed."
        lastError = resolvedDetails ?? resolvedMessage
        logLLMPolishingConnectionFailure(
            message: resolvedMessage,
            technicalDetails: resolvedDetails,
            publicSummary: publicSummary
        )
        markRecentConnectionFailureIndicator()
        presentConnectionFailureAlert(
            title: title,
            message: resolvedMessage,
            log: .polishing
        )
    }

    /// Whether this process is running as (or under) an XCTest host, decided
    /// from BOTH available signals: the XCTest runtime being loaded, and the
    /// `XCTestConfigurationFilePath` environment variable xctest sets for the
    /// processes it launches. The class check alone misses a child process the
    /// harness spawned without linking XCTest into it; either signal alone
    /// means "no modal UI here, ever". Pure and injectable so the truth table
    /// is assertable from inside a test process (where both signals are live).
    nonisolated static func isTestProcess(
        hasXCTestClass: Bool = NSClassFromString("XCTestCase") != nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        hasXCTestClass || environment["XCTestConfigurationFilePath"] != nil
    }

    func presentConnectionFailureAlert(
        title: String = "Realtime Connection Failed",
        message: String,
        technicalDetails: String? = nil,
        log: ConnectionFailureLog = .realtime
    ) {
        guard !message.isEmpty else { return }
        guard !isShowingConnectionFailureAlert else { return }

        isShowingConnectionFailureAlert = true
        defer { isShowingConnectionFailureAlert = false }
        dependencies.connectionFailurePresenter.present(
            title: title,
            message: message,
            technicalDetails: technicalDetails,
            log: log
        )
    }

    func logConnectionFailure(message: String, technicalDetails: String?) {
        let provider = settings.realtimeProvider.displayName
        let endpoint = sanitizedRealtimeEndpointForLogging()
        if let technicalDetails {
            Log.dictation.error(
                "Realtime connection failure [provider: \(provider, privacy: .public), endpoint: \(endpoint, privacy: .public)] \(message, privacy: .public) details: \(RealtimeConnectionFailureClassifier.publicLogDescription(of: technicalDetails), privacy: .public) \(technicalDetails, privacy: .private)"
            )
        } else {
            Log.dictation.error(
                "Realtime connection failure [provider: \(provider, privacy: .public), endpoint: \(endpoint, privacy: .public)] \(message, privacy: .public)"
            )
        }
    }

    /// `publicSummary` is the failure's provider-text-free line; when given,
    /// the message and details (which can quote the dictated text) log `.private`.
    func logLLMPolishingConnectionFailure(message: String, technicalDetails: String?, publicSummary: String? = nil) {
        let endpoint = sanitizedLLMPolishingEndpointForLogging()
        if let publicSummary {
            Log.polishing.error(
                "LLM polishing connection failure [endpoint: \(endpoint, privacy: .public)] \(publicSummary, privacy: .public) message: \(message, privacy: .private) details: \(technicalDetails ?? "", privacy: .private)"
            )
        } else if let technicalDetails {
            Log.polishing.error(
                "LLM polishing connection failure [endpoint: \(endpoint, privacy: .public)] \(message, privacy: .public) details: \(technicalDetails, privacy: .public)"
            )
        } else {
            Log.polishing.error(
                "LLM polishing connection failure [endpoint: \(endpoint, privacy: .public)] \(message, privacy: .public)"
            )
        }
    }

    // MARK: - Helpers

    /// Strips credentials, query, and fragment from a URL for safe logging.
    private func sanitizedURLForLogging(_ url: URL) -> String {
        URLLogSanitizer.sanitized(url)
    }

    private func sanitizedRealtimeEndpointForLogging() -> String {
        guard let endpoint = settings.resolvedWebSocketURL(for: settings.realtimeProvider) else {
            return "<invalid endpoint>"
        }
        return sanitizedURLForLogging(endpoint)
    }

    /// Sanitized resolved endpoint (scheme + host + port + path) for inclusion in
    /// user-facing failure messages. Reuses the logging sanitizer so the message
    /// and the log line always agree on what was attempted.
    private func sanitizedRealtimeEndpointForMessage() -> String {
        sanitizedRealtimeEndpointForLogging()
    }

    /// The endpoint the ACTIVE polishing configuration resolves to — in
    /// managed mode that is the managed polishd URL, never the external-URL
    /// setting (whose untouched placeholder default used to be reported here
    /// and misdirected field debugging, 2026-07-11). Falls back to the raw
    /// setting text only when no configuration resolves at all.
    private func sanitizedLLMPolishingEndpointForLogging() -> String {
        if let configured = settings.llmPolishingConfiguration?.endpointURL {
            return sanitizedURLForLogging(configured)
        }
        let endpointText = settings.llmPolishingEndpointURL.trimmed
        guard !endpointText.isEmpty,
              let endpoint = URL(string: endpointText)
        else {
            return "<invalid endpoint>"
        }
        return sanitizedURLForLogging(endpoint)
    }

    private func normalizedFailureDetails(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmed
        return trimmed.isEmpty ? nil : trimmed
    }

    func startStopFinalizationWatchdog() {
        finalizationWatchdogTask?.cancel()
        let finalizationTimeout = stopFinalizationTimeout
        let timeout: TimeInterval = finalizationTimeout + 2.0

        finalizationWatchdogTask = Task { [weak self, clock = dependencies.clock] in
            let startedAt = clock.now()
            while !Task.isCancelled {
                await clock.sleep(.seconds(TimingConstants.finalizationPollInterval))
                guard let self else { return }
                guard self.isFinalizingStop else { return }

                // A stop during a reconnect waits for the run, which has no
                // socket until it succeeds, for as long as a finalization may
                // take; the run restarts this watchdog when it gets through.
                if self.isReconnectingRealtimeSession {
                    if clock.now().timeIntervalSince(startedAt) >= finalizationTimeout {
                        self.finishStopWithoutTheReconnectGap(
                            reason: "the reconnect did not reach the server within \(finalizationTimeout) s"
                        )
                        return
                    }
                    continue
                }

                if !self.activeRealtimeClient.isConnected {
                    self.debugLog("watchdog observed disconnected socket during finalization; finishing stop")
                    self.finishStopOnClosedSocket()
                    // A reconnect for audio the socket never sent stays
                    // under this watchdog's bound.
                    if self.isReconnectingRealtimeSession { continue }
                    return
                }

                if clock.now().timeIntervalSince(startedAt) >= timeout {
                    self.debugLog("finalization watchdog fired after \(timeout)s; forcing stop cleanup")
                    self.activeRealtimeClient.disconnect()
                    self.finishStoppedSession(promotePendingSegment: true)
                    return
                }
            }
        }
    }

    // MARK: - Overlay Buffer

    private func startOverlayBufferSession() {
        let anchor = preResolvedOverlayAnchor
        preResolvedOverlayAnchor = nil
        // The badge travels WITH the start: the join is resolved before the
        // socket connects and this runs after it, so it is always already
        // known — and passing it in is what stops a later setter from being
        // ordered wrong against the reset that starting a session performs.
        overlayBufferCoordinator.startSession(
            preResolvedAnchor: anchor,
            claudeJoin: sessionClaudeJoinBadge
        )
        if sessionSecureInputActive {
            // The overlay is the surface the user is actually watching while
            // buffering — warn there, not just in the (closed) popover. The
            // commit re-checks secure input and falls back to the clipboard.
            overlayBufferCoordinator.showSecureInputWarning()
        }
    }

    func beginOverlayFinalization() {
        guard isOverlayBufferModeEnabled else { return }
        overlayBufferCoordinator.beginFinalizing(
            displayBufferText: currentOverlayDisplayText(),
            commitBufferText: currentOverlayCommitText()
        )
        postModChannelBand(.finishing)
    }

    func refreshOverlayBufferSession() {
        guard isOverlayBufferModeEnabled else { return }
        overlayBufferCoordinator.refresh(
            displayBufferText: currentOverlayDisplayText(),
            commitBufferText: currentOverlayCommitText()
        )
        postModChannelBand(isFinalizingStop ? .finishing : .listening)
    }
}

