import Foundation

/// Runs the screen recording according to the replay mode, like the browser
/// SDK runs rrweb:
///
/// - `off` stops recording and forgets the frames.
/// - `buffer` keeps the last frames in the recorder's ring and uploads a
///   clip only when a trigger or capture flushes it.
/// - `stream` (a capture or trigger that asks for replay, or a rule) uploads
///   the session as consecutive segments, one every `segmentMs`, but only
///   the windows in which something was recorded: a screen at rest uploads
///   the segment that shows it and then nothing until it changes or is
///   touched, as the browser SDK sends nothing for an idle page.
///
/// The session's segments never overlap: each starts where the previous
/// window ended, with a full snapshot of the screen as it was then, so the
/// dashboard plays them in a row and each plays alone.
/// Used on the client's queue; clips are assembled on a queue of their own.
final class ReplayController {
    let transport: RecordingsTransport
    let budget: CollectionBudget
    /// How long a streamed segment is. Must stay below the frame ring's
    /// length, or frames are evicted before they are uploaded.
    var segmentMs: Int

    private let queue: DispatchQueue
    private let sessionId: () -> String?
    private let nextSegmentIndex: () -> Int
    private let now: () -> Int64
    private let encoder = DispatchQueue(label: "app.traceway.replay", qos: .utility)

    private var source: ReplaySource?
    private var maskAllInputs = true
    private var images: TracewayImagePolicy = .off
    private(set) var mode: Mode = .off
    private var maxAgeMs: Int64 = 600_000
    private var encodings = 0
    private var segmentTimer: DispatchSourceTimer?
    /// The end of the last window of the current session that was uploaded
    /// or found at rest.
    private var sessionCursor: Int64?
    /// The stream has not shown its screen yet (it just began, or a new
    /// session did): its next segment is uploaded whether or not anything
    /// was recorded in its window.
    private var opensStream = false
    /// The session began while the one before it streamed, and nothing of
    /// it has been uploaded: it has that session's mode until `apply` says
    /// what its own is.
    private var inheritedStream = false
    /// Counts `discardRecorded` calls: a clip asked for before the last one
    /// is dropped when it has been assembled.
    private var discards = 0
    /// Called on the client's queue when the budget turns a segment away.
    var onBudgetDrop: (() -> Void)?

    init(
        transport: RecordingsTransport,
        queue: DispatchQueue,
        sessionId: @escaping () -> String?,
        nextSegmentIndex: @escaping () -> Int,
        segmentMs: Int = 8000,
        budget: CollectionBudget = CollectionBudget(),
        now: @escaping () -> Int64 = Clock.nowMs
    ) {
        self.transport = transport
        self.queue = queue
        self.sessionId = sessionId
        self.nextSegmentIndex = nextSegmentIndex
        self.segmentMs = segmentMs
        self.budget = budget
        self.now = now
    }

    func attach(_ newSource: ReplaySource?) {
        if let previous = source, previous !== newSource {
            // A detached recorder can miss a policy change before it returns.
            previous.stop()
            previous.clearBuffer()
        }
        if newSource == nil { stopTimer() }
        source = newSource
        sync()
    }

    /// Keep the last policy here: an encode can outlive its recorder's
    /// attachment, and still has to be dropped when the policy tightens.
    func applyPrivacy(maskAllInputs: Bool, images: TracewayImagePolicy) {
        let stricter = (maskAllInputs && !self.maskAllInputs) || images < self.images
        self.maskAllInputs = maskAllInputs
        self.images = images
        if let recorder = source as? WireframeRecorder {
            recorder.maskAllInputs = maskAllInputs
            recorder.imagePolicy = images
        }
        if stricter { discardRecorded() }
    }

    /// `sessionSampled` is whether the session falls inside
    /// `replay.sessionSampleRate`; sessions outside it never stream.
    func apply(_ requested: Mode, maxAgeMs: Int64, sessionSampled: Bool = true) {
        self.maxAgeMs = maxAgeMs
        let effective: Mode = requested == .stream && !sessionSampled ? .buffer : requested
        let previous = mode
        if previous == .stream, effective == .buffer {
            if inheritedStream, !sessionSampled {
                // The session is outside the replay sample and streamed only
                // for the moment between its start and this call, with the
                // mode of the session before it: nothing of it is uploaded,
                // and it buffers as if it had begun that way.
                sessionCursor = nil
                opensStream = false
            } else {
                // What was recorded since the last segment still belongs to
                // the session that was streaming.
                cutSegment()
            }
        }
        if effective != .stream { inheritedStream = false }
        mode = effective
        if effective == .stream, previous != .stream {
            let nowMs = now()
            // Right after a lookback flush (a capture), streaming continues
            // where the flushed clip ended; otherwise it starts now.
            if let cursor = sessionCursor, nowMs - cursor <= 1000 {
                // The flushed clip showed the screen.
                opensStream = false
            } else {
                sessionCursor = nowMs
                opensStream = true
            }
            inheritedStream = false
        }
        sync()
    }

    private func sync() {
        if mode != .stream { stopTimer() }
        if mode == .off {
            // Even a detached recorder can have an encode still in flight.
            discardRecorded()
            sessionCursor = nil
            if source?.isRunning == true { source?.stop() }
            source?.clearBuffer()
            return
        }
        guard let source = source else { return }
        if !source.isRunning { source.start() }
        if mode == .stream, segmentTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let interval = DispatchTimeInterval.milliseconds(segmentMs)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in self?.cutSegment(timed: true) }
            timer.resume()
            segmentTimer = timer
        }
    }

    private func stopTimer() {
        segmentTimer?.cancel()
        segmentTimer = nil
    }

    /// Masking or the image policy became stricter, and the recorder dropped
    /// its frames: the clips made of them that have not been handed to the
    /// network yet, still being assembled or waiting to be sent, go too.
    func discardRecorded() {
        discards += 1
        transport.discard()
    }

    /// Uploads the frames of the last `lookbackMs`. With `exceptionId` the
    /// clip is that exception's; without, it is part of the session (a
    /// capture's lookback). Returns false when no clip can be made.
    func flush(lookbackMs: Int64, exceptionId: String?) -> Bool {
        guard mode != .off, let source = source else { return false }
        let until = now()
        let since = until - min(lookbackMs, maxAgeMs)
        let hasException = !(exceptionId ?? "").isEmpty

        if mode == .stream {
            if !hasException {
                // The session already streams; a capture's lookback adds nothing.
                cutSegment()
                return true
            }
            // The exception gets a clip of its own, outside the session,
            // whose segments are streamed anyway.
            guard source.hasFrames(sinceMs: since, untilMs: until) else { return false }
            encode(sinceMs: since, untilMs: until, exceptionId: exceptionId)
            return true
        }

        let session = sessionId()
        if session == nil, !hasException { return false }
        var from = since
        // (A cursor later than now: the wall clock was set back since. The
        // window is the lookback then, not empty until the clock has caught
        // up.)
        if session != nil, let cursor = sessionCursor, cursor > from, cursor <= until { from = cursor }
        var clipped = false
        if hasException, from != since {
            // Part of the window already went up with the session: the
            // exception still gets a clip of the whole window, outside it.
            guard source.hasFrames(sinceMs: since, untilMs: until) else { return false }
            encode(sinceMs: since, untilMs: until, exceptionId: exceptionId)
            clipped = true
        }
        guard source.hasFrames(sinceMs: from, untilMs: until) else { return clipped }
        if let session = session, !hasException || clipped {
            encodeSegments(sinceMs: from, untilMs: until, session: session)
        } else {
            encode(
                sinceMs: from,
                untilMs: until,
                exceptionId: hasException && !clipped ? exceptionId : nil,
                session: session,
                index: session == nil ? nil : nextSegmentIndex()
            )
        }
        if session != nil { sessionCursor = until }
        return true
    }

    /// Streams what was recorded since the last segment of the session.
    /// `session` overrides the current session, for the one that just
    /// ended. A `timed` cut waits while an earlier clip is still being
    /// assembled, so a slow device does not pile clips up in memory.
    /// `throughNow`: the window takes in what was stamped this very
    /// millisecond (the away frame of the app leaving), which a window
    /// ending now leaves to the next one, where a clip does not start
    /// with it.
    private func cutSegment(session: String? = nil, timed: Bool = false, throughNow: Bool = false) {
        guard let source = source, let id = session ?? sessionId(), mode == .stream else { return }
        if timed, encodings > 0 { return }
        let until = now() + (throughNow ? 1 : 0)
        let since = sessionCursor ?? until - Int64(segmentMs)
        sessionCursor = until
        guard since < until, source.hasFrames(sinceMs: since, untilMs: until) else { return }
        // Nothing but the frame carried over: the screen was at rest, and
        // what it shows was uploaded already.
        guard opensStream || source.hasActivity(sinceMs: since, untilMs: until) else { return }
        opensStream = false
        if session == nil { inheritedStream = false }
        encodeSegments(sinceMs: since, untilMs: until, session: id)
    }

    /// The session's frames from `sinceMs` to `untilMs` as consecutive
    /// segments: one, or more where one would carry more pictures than a
    /// segment allows (it would lose all of them).
    private func encodeSegments(sinceMs: Int64, untilMs: Int64, session: String) {
        var from = sinceMs
        for cut in (source?.rasterCuts(sinceMs: sinceMs, untilMs: untilMs) ?? []) + [untilMs] where cut > from && cut <= untilMs {
            encode(sinceMs: from, untilMs: cut, session: session, index: nextSegmentIndex())
            from = cut
        }
    }

    private func encode(
        sinceMs: Int64,
        untilMs: Int64,
        exceptionId: String? = nil,
        session: String? = nil,
        index: Int? = nil
    ) {
        guard let source = source else { return }
        let clipId = exceptionId ?? "\(session ?? "")_\(index ?? 0)"
        // An exception's clip outside the session still counts against the
        // budget of the session it happened in.
        let budgetSession = session ?? sessionId()
        let discards = self.discards
        encodings += 1
        encoder.async { [weak self] in
            let clip = source.captureRecording(clipId: clipId, sinceMs: sinceMs, untilMs: untilMs,
                                               countedFor: budgetSession)
            guard let self = self else { return }
            self.queue.async {
                self.encodings -= 1
                guard let clip = clip else { return }
                guard !clip.events.isEmpty, self.mode != .off, discards == self.discards else {
                    // Not uploaded: the pictures held for it are not counted.
                    self.budget.release(clip.pictures, for: budgetSession)
                    return
                }
                let segment = RecordingSegment(
                    exceptionId: exceptionId,
                    sessionId: session,
                    segmentIndex: index,
                    events: clip.events,
                    startedAtMs: clip.startedAtMs,
                    endedAtMs: clip.endedAtMs,
                    approxBytes: clip.approxBytes
                )
                // Taken for upload: its bytes and events count against the
                // session's budget, its pictures against the image allowance.
                guard self.budget.admit(budgetSession, bytes: 256 + segment.bytes, events: clip.events.count,
                                        pictures: clip.pictures) else {
                    self.onBudgetDrop?()
                    return
                }
                self.transport.send([segment], persisting: index == nil ? nil : self.budget.store)
            }
        }
    }

    /// The session ended: a streaming one uploads its last segment under
    /// the session it belongs to.
    func onSessionEnd(_ endedSessionId: String) {
        cutSegment(session: endedSessionId)
        sessionCursor = nil
    }

    func onSessionStart() {
        sessionCursor = mode == .stream ? now() : nil
        opensStream = mode == .stream
        inheritedStream = mode == .stream
        source?.resetCaptureStats()
    }

    /// How the recorder's capture kept up in this session, when it records.
    var captureStats: CapturePacer.Stats? {
        guard mode != .off else { return nil }
        return source?.captureStats
    }

    /// The app went to the background and may be killed there: a streaming
    /// session uploads what it has, ending with the app away.
    func onPaused() {
        let left = source?.appLeft() ?? false
        cutSegment(throughNow: left)
    }

    /// Runs `completion` on the client's queue once the clips asked for so
    /// far are assembled and counted against the budget, without waiting
    /// for their upload.
    func afterEncodes(_ completion: @escaping () -> Void) {
        let done = Unchecked(completion)
        encoder.async { [queue] in queue.async { done.value() } }
    }

    /// Tests: the end of a segment window, as the timer cuts it.
    func cutSegmentForTesting() { cutSegment(timed: true) }

    /// Tests: returns once the clips asked for so far are assembled. Not to
    /// be called on the client's queue.
    func waitForEncodesForTesting() {
        encoder.sync {}
    }

    /// Waits (off the client's queue) for clips being assembled and for
    /// their upload, then runs `completion` on the client's queue.
    func drain(_ completion: @escaping () -> Void) {
        encoder.async { [weak self] in
            guard let self = self else { return }
            // Clips assembled so far have been handed back to the client's
            // queue; once that has run, they are with the transport.
            let done = Unchecked(completion)
            self.queue.async {
                self.transport.flush { self.queue.async { done.value() } }
            }
        }
    }

    func stop() {
        stopTimer()
        source?.stop()
    }
}
