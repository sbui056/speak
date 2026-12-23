/// The session state machine as one pure function: no clock, no I/O, no awaits.
/// The controller feeds it events one at a time and runs the effects it returns,
/// so no two transitions can interleave.
public func reduce(_ state: SessionState, _ event: SessionEvent) -> (SessionState, [Effect]) {
    var reducer = Reducer(state: state)
    reducer.handle(event)
    return (reducer.state, reducer.effects)
}

/// How often the hotkey is polled while listening, to catch a lost key-up
/// within the stuck-key window.
let keyPollInterval: Duration = Constants.stuck / 3

struct Reducer {
    var state: SessionState
    var effects: [Effect] = []

    mutating func handle(_ event: SessionEvent) {
        // Invariant: an event from an earlier session never changes anything.
        if let id = event.sessionID, id != state.current { return }

        switch event {
        case .pressed(let at): press(at: at)
        case .released(let at): release(at: at)
        case .chord:
            // Typing during an external session isn't a chord on a held key.
            if !state.external, state.phase == .arming || state.phase == .listening { discard() }
        case .cancel: cancel()
        case .keyState(let isDown, let at): keyState(isDown: isDown, at: at)
        case .externalStart(let at): externalStart(at: at)
        case .externalStop(let at): externalStop(at: at)
        case .externalToggle(let at):
            if state.phase == .idle { externalStart(at: at) } else { externalStop(at: at) }

        case .audioStarted: break
        case .audioFailed(_, let failure): audioFailed(failure)
        case .audioPeak(_, let dBFS): state.peakDBFS = max(state.peakDBFS, dBFS)
        case .deviceChanged:
            if state.phase == .arming || state.phase == .listening { fail(.device) }

        case .transcriberActive: state.transcriberActive = true
        case .partial(_, let text): partial(text)
        case .finalized(_, let text): finalized(text)
        case .transcriberFailed:
            if [.arming, .listening, .finalizing].contains(state.phase) { fail(.stt) }

        case .literalReady(_, let literal): literalReady(literal)
        case .rewritten(_, let text): rewritten(text)
        case .preview(_, let action): preview(action)

        case .timer(_, let kind): timer(kind)
        case .delivered(_, let outcome): delivered(outcome)

        case .rewriteSettings(let mode, let preview):
            state.mode = mode
            state.previewPolicy = preview
        case .modelStatus(let status): state.model = status
        case .micPermission(let granted): state.micGranted = granted
        case .systemSleep: shutdown()
        case .quit:
            state.terminating = true
            shutdown()
        }
    }

    // MARK: Hotkey

    mutating func press(at: KeyTime) {
        // One session at a time. An open preview says so; elsewhere it's silent.
        if state.phase == .awaitingAcceptance { return emit(.showHUD(.error(.busy))) }
        guard state.phase == .idle, !state.terminating else { return }
        guard state.micGranted else { return emit(.showHUD(.error(.mic))) }
        switch state.model {
        case .installed: break
        case .downloading(let percent): return emit(.showHUD(.error(.modelDownloading(percent: percent))))
        case .unavailable(let language): return emit(.showHUD(.error(.modelUnavailable(language: language))))
        }
        state.lastIssued += 1
        let id = SessionID(state.lastIssued)
        state.current = id
        state.phase = .arming
        state.pressedAt = at
        state.sessionMode = state.mode
        // The mic opens at press so the first word isn't lost.
        emit(.capturePressContext(id), .startCapture(id),
             .startTimer(id, .hold, after: Constants.hold))
    }

    mutating func release(at: KeyTime) {
        // An externally started session has no held key; a stray release isn't its end.
        guard !state.external else { return }
        switch state.phase {
        case .arming:
            // The hold timer may simply not have been processed yet.
            if at - state.pressedAt >= Constants.hold {
                startListening()
                endCapture(at: at)
            } else {
                discard()
            }
        case .listening:
            endCapture(at: at)
        default:
            break
        }
    }

    mutating func cancel() {
        switch state.phase {
        case .arming, .listening: discard()
        default: break // Esc is ignored once capture has ended.
        }
    }

    mutating func keyState(isDown: Bool, at: KeyTime) {
        guard state.phase == .listening, !state.external else { return }
        if isDown {
            state.keyUpSince = nil
            return
        }
        let since = state.keyUpSince ?? at
        state.keyUpSince = since
        if at - since >= Constants.stuck { discard() }
    }

    // MARK: External trigger

    /// Same checks and setup as a press, but listening starts at once: there is
    /// no hold to wait out, so the hold timer and the arming phase are skipped.
    mutating func externalStart(at: KeyTime) {
        if state.phase == .awaitingAcceptance { return emit(.showHUD(.error(.busy))) }
        guard state.phase == .idle, !state.terminating else { return }
        guard state.micGranted else { return emit(.showHUD(.error(.mic))) }
        switch state.model {
        case .installed: break
        case .downloading(let percent): return emit(.showHUD(.error(.modelDownloading(percent: percent))))
        case .unavailable(let language): return emit(.showHUD(.error(.modelUnavailable(language: language))))
        }
        state.lastIssued += 1
        state.current = SessionID(state.lastIssued)
        state.pressedAt = at
        state.sessionMode = state.mode
        state.external = true
        emit(.capturePressContext(state.current!), .startCapture(state.current!))
        startListening()
    }

    /// Like a release after the hold: too short or silent clips are dropped quietly.
    /// Works on a hotkey session too, so an external stop always ends capture.
    mutating func externalStop(at: KeyTime) {
        switch state.phase {
        case .arming:
            if at - state.pressedAt >= Constants.hold {
                startListening()
                endCapture(at: at)
            } else {
                discard()
            }
        case .listening:
            endCapture(at: at)
        default:
            break
        }
    }

    // MARK: Capture

    mutating func startListening() {
        guard let id = state.current else { return }
        state.phase = .listening
        emit(.showHUD(.listening),
             .startTimer(id, .sttStart, after: Constants.sttStart),
             .startTimer(id, .cap, after: Constants.cap),
             .startTimer(id, .keyPoll, after: keyPollInterval))
        if state.sessionMode != .literal {
            emit(.prewarmRewriter(state.sessionMode), .startTimer(id, .prewarm, after: Constants.prewarmRefresh))
        }
    }

    /// Release (or the cap) ends capture: too short or silent clips are dropped
    /// quietly, everything else is finalized.
    mutating func endCapture(at: KeyTime?) {
        guard let id = state.current else { return }
        if let at, at - state.pressedAt < Constants.minAudio { return discard() }
        if state.peakDBFS < Constants.silenceDBFS { return discard() }
        state.spoken = at.map { $0 - state.pressedAt } ?? Constants.cap
        state.phase = .finalizing
        emit(.stopAudio(id), .finalizeTranscriber(id),
             .startTimer(id, .finalize, after: Constants.finalize),
             .showHUD(.processing))
    }

    mutating func partial(_ text: String) {
        state.transcriberActive = true
        state.lastPartial = text
        if state.phase == .listening { emit(.showHUD(.partial(text))) }
    }

    mutating func finalized(_ text: String) {
        guard state.phase == .finalizing, !state.preparingLiteral else { return }
        state.consecutiveAbandons = 0
        prepare(text)
    }

    mutating func prepare(_ raw: String) {
        guard let id = state.current else { return }
        state.preparingLiteral = true
        emit(.prepareLiteral(id, raw))
    }

    /// `handoff` returns focus to the original app first (after the preview).
    mutating func deliver(_ text: String, handoff: Bool = false) {
        guard let id = state.current else { return }
        guard !text.isEmpty else { return finish(.result(.empty)) }
        state.delivered = text
        state.phase = .delivering
        emit(handoff ? .handoff(id, text) : .deliver(id, text),
             .startTimer(id, .deliver, after: Constants.deliver))
    }

    mutating func audioFailed(_ failure: AudioFailure) {
        guard state.phase == .arming || state.phase == .listening else { return }
        switch failure {
        case .denied:
            state.micGranted = false
            fail(.mic)
        case .busy:
            fail(.micBusy)
        }
    }

    // MARK: Timers

    mutating func timer(_ kind: TimerKind) {
        guard let id = state.current else { return }
        switch (kind, state.phase) {
        case (.hold, .arming):
            startListening()
        case (.sttStart, .listening):
            if !state.transcriberActive { abandon(fallingBackTo: nil) }
        case (.cap, .listening):
            endCapture(at: nil)
        case (.keyPoll, .listening):
            emit(.startTimer(id, .keyPoll, after: keyPollInterval))
        case (.prewarm, .listening):
            emit(.prewarmRewriter(state.sessionMode), .startTimer(id, .prewarm, after: Constants.prewarmRefresh))
        case (.finalize, .finalizing):
            // Once the transcript is in, the dictionary step is local and can't hang.
            if !state.preparingLiteral { abandon(fallingBackTo: state.lastPartial) }
        case (.rewrite, .rewriting):
            fallBackToLiteral()
        case (.deliver, .delivering):
            // Paste hung (an unresponsive app). Ending the session cancels it, and
            // the text (an accepted rewrite or edit, else the literal) is copied instead.
            if let text = state.delivered ?? state.literal { emit(.copyToPasteboard(text)) }
            finish(.result(.copied))
        default:
            break // A timer for a phase already left.
        }
    }

    /// A transcriber call hung past its watchdog. Use the partial text if there
    /// is any; two hangs in a row means the engine needs a restart.
    mutating func abandon(fallingBackTo partial: String?) {
        guard let id = state.current else { return }
        state.consecutiveAbandons += 1
        state.restartAdvised = state.consecutiveAbandons >= 2
        emit(.stopAudio(id), .cancelTranscriber(id))
        if let partial, !cleanLiteral(partial).isEmpty {
            state.usedPartialFallback = true
            return prepare(partial)
        }
        finish(.error(state.restartAdvised ? .restart : .stt))
    }

    // MARK: Delivery and exits

    mutating func delivered(_ outcome: DeliveryOutcome) {
        guard state.phase == .delivering else { return }
        // The text still lands, but a hung engine matters more than the result.
        if state.restartAdvised { return finish(.error(.restart)) }
        switch outcome {
        case .inserted:
            finish(.result(state.usedPartialFallback ? .finalize : state.resultNote ?? .inserted))
        case .unconfirmed: finish(.result(.unconfirmed))
        case .copied(let reason): finish(reason == .copied ? .result(.copied) : .error(reason))
        case .empty: finish(.result(.empty))
        }
    }

    /// Sleep or quit: stop the mic, and never lose a literal that wasn't delivered.
    mutating func shutdown() {
        guard let id = state.current else { return }
        // The literal exists from rewriting onward and must survive.
        if [.rewriting, .awaitingAcceptance, .delivering].contains(state.phase), let literal = state.literal {
            emit(.copyToPasteboard(literal))
        }
        if state.phase == .awaitingAcceptance { emit(.closePreview) }
        emit(.stopAudio(id), .cancelTranscriber(id), .hideHUD, .endSession(id))
        state.resetSession()
    }

    /// Silent exit: taps, chords, Esc, short or silent clips, a stuck key.
    mutating func discard() {
        guard let id = state.current else { return }
        emit(.stopAudio(id), .cancelTranscriber(id), .hideHUD, .endSession(id))
        state.resetSession()
    }

    mutating func fail(_ message: Messages) {
        guard let id = state.current else { return }
        emit(.stopAudio(id), .cancelTranscriber(id))
        finish(.error(message))
    }

    mutating func finish(_ hud: HUDContent) {
        guard let id = state.current else { return }
        emit(.showHUD(hud), .endSession(id))
        state.resetSession()
    }

    mutating func emit(_ new: Effect...) { effects += new }
}

extension SessionEvent {
    /// The session an adapter event belongs to; nil for user and system events.
    var sessionID: SessionID? {
        switch self {
        case .audioStarted(let id), .audioFailed(let id, _), .audioPeak(let id, _), .deviceChanged(let id),
             .transcriberActive(let id), .partial(let id, _), .finalized(let id, _),
             .transcriberFailed(let id), .timer(let id, _), .delivered(let id, _),
             .literalReady(let id, _), .rewritten(let id, _), .preview(let id, _):
            id
        default:
            nil
        }
    }
}
