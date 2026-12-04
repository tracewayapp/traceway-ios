import Foundation
#if canImport(UIKit)
import UIKit
#endif
import TracewaySignalSupport

/// What `TracewayReplay.start` needs.
public struct TracewayReplayOptions: Sendable {
    /// The project token replay uploads are authorized with.
    public var token: String
    /// The Traceway server; nil or blank is Traceway Cloud. Normalized like
    /// `Traceway.initialize`'s `baseUrl`; recordings are posted to
    /// `<baseUrl>/api/recordings`.
    public var baseUrl: String?
    /// Most wireframe captures per second, 1–5 (0 or less is 5, more is 5).
    public var fps: Int
    /// Frames in the recording ring; the upper bound of every clip.
    public var maxBufferFrames: Int
    /// Print the engine's activity with `NSLog`.
    public var debug: Bool
    /// Keep the segment counter and the session's replay budget on disk, so
    /// a session that goes on after a restart continues from them.
    public var persistToDisk: Bool

    public init(
        token: String,
        baseUrl: String? = nil,
        fps: Int = 5,
        maxBufferFrames: Int = 150,
        debug: Bool = false,
        persistToDisk: Bool = true
    ) {
        self.token = token
        self.baseUrl = baseUrl
        self.fps = fps
        self.maxBufferFrames = maxBufferFrames
        self.debug = debug
        self.persistToDisk = persistToDisk
    }
}

/// A tap as `TracewayReplay.onTap` reports it: where it landed in its
/// window, in points, and the view it landed on as the SDK names it for a
/// `browser.user_action.click` record. Text and label are left out for
/// masked views and secure fields.
public struct TracewayTap: Sendable {
    public let x: Double
    public let y: Double
    /// A selector that matches the view, preferring its
    /// `accessibilityIdentifier`.
    public let selector: String?
    /// The class of the view.
    public let tag: String?
    /// The `accessibilityIdentifier` of the view, or of one right above or
    /// inside it.
    public let id: String?
    public let text: String?
    public let label: String?

    public init(
        x: Double, y: Double, selector: String? = nil, tag: String? = nil,
        id: String? = nil, text: String? = nil, label: String? = nil
    ) {
        self.x = x
        self.y = y
        self.selector = selector
        self.tag = tag
        self.id = id
        self.text = text
        self.label = label
    }
}

/// Session replay on its own, for an SDK that brings its own telemetry
/// (React Native): the wireframe recorder, its clips and segments and their
/// upload to `/api/recordings`, and nothing else of the SDK. No
/// OpenTelemetry, no remote settings, no sessions, no crash, log or network
/// capture: the caller decides the session, the replay mode and when a clip
/// is flushed, and tells the engine.
///
/// One engine per process. Every call is safe before `start`, after `stop`,
/// twice, from any thread and with any arguments: outside a running engine
/// it does nothing. Completions run on a background queue, once, whatever
/// the state of the engine (hence `@Sendable`).
///
/// Not to be combined with a `Traceway.initialize` client that has
/// `screenCapture` on (the default): one of the two records the screen, the
/// one that started first. `start` returns false while such a client runs,
/// and a client started while the engine runs records no screen (its log
/// says so once). An app that runs both passes `screenCapture: false` to
/// `Traceway.initialize`.
public enum TracewayReplay {
    /// Starts the engine. False when it could not start: the token is blank,
    /// `baseUrl` is not an HTTP(S) URL, or a Traceway client records the
    /// screen. True when it runs, also when it ran already (the options of
    /// the engine that runs stay). Nothing is recorded until `apply` names a
    /// mode other than `off`.
    @discardableResult
    public static func start(options: TracewayReplayOptions) -> Bool {
        ReplayEngine.start(options: options) != nil
    }

    public static var isRunning: Bool { ReplayEngine.current != nil }

    /// The session recorded from now on; nil or blank when there is none
    /// (the previous one ended). A streaming session that ends uploads its
    /// last segment. Segment indexes count from 0 per session and continue
    /// where they stopped when the same id comes back, also after a restart
    /// of the app.
    public static func setSession(_ sessionId: String?) {
        ReplayEngine.current?.setSession(sessionId)
    }

    /// The replay settings in effect, as the full SDK applies them from its
    /// settings: `mode` is `off`, `buffer` or `stream`, `images` is `off`,
    /// `wifi` or `always`; an unknown value is the strictest (`off`).
    /// `maxAgeMs` bounds every clip's lookback. A session that is not
    /// sampled, and the time without a session, never stream. A stricter
    /// `maskAllInputs` or `images` drops what was recorded under the laxer
    /// one.
    public static func apply(mode: String, maxAgeMs: Int64, sessionSampled: Bool, maskAllInputs: Bool, images: String) {
        ReplayEngine.current?.apply(
            mode: mode, maxAgeMs: maxAgeMs, sessionSampled: sessionSampled,
            maskAllInputs: maskAllInputs, images: images
        )
    }

    /// Uploads the frames of the last `lookbackMs`: with `exceptionId` as
    /// that exception's clip, without as part of the session. `completion`
    /// gets false when no clip can be made (replay off, nothing recorded in
    /// the window, the engine not running). Uploads are kept in memory only.
    public static func flush(lookbackMs: Int64, exceptionId: String?, completion: (@Sendable (Bool) -> Void)? = nil) {
        guard let engine = ReplayEngine.current else {
            if let completion = completion { ReplayEngine.queue.async { completion(false) } }
            return
        }
        engine.flush(lookbackMs: lookbackMs, exceptionId: exceptionId, completion)
    }

    /// The screen on top, shown as the replay's address.
    public static func setScreenName(_ name: String?) {
        ReplayEngine.current?.setScreenName(name)
    }

    /// The current session's replay counters once the clips under way are
    /// counted: the `traceway.collection.*` and `traceway.replay.image_bytes`
    /// values of the replay budget, `traceway.replay.failed_segments`, and
    /// while it records `traceway.replay.capture_rate` and
    /// `traceway.replay.dropped_captures`. Empty when the engine is not
    /// running.
    public static func stats(_ completion: @escaping @Sendable ([String: Double]) -> Void) {
        guard let engine = ReplayEngine.current else {
            ReplayEngine.queue.async { completion([:]) }
            return
        }
        engine.stats(completion)
    }

    /// Waits up to `timeout` seconds (at most 60) for the clips asked for so
    /// far to be assembled and uploaded. True when nothing is left to send.
    public static func drain(timeout: TimeInterval, completion: @escaping @Sendable (Bool) -> Void) {
        guard let engine = ReplayEngine.current else {
            ReplayEngine.queue.async { completion(true) }
            return
        }
        engine.drain(timeout: timeout, completion)
    }

    /// Stops recording. A streaming session first uploads what it recorded
    /// since its last segment (one attempt). `start` can be called again.
    public static func stop() {
        ReplayEngine.stop()
    }

    /// The device and OS resource attributes the SDK sends (`os.name`,
    /// `os.version`, `device.model`, `screen.resolution`, …), and nothing
    /// else.
    public static func deviceAttributes() -> [String: String] {
        DeviceInfoCollector.collectSync()
    }

    /// The version of this SDK (`traceway.sdk.version` on what it sends).
    public static let sdkVersion: String = TracewaySDK.version

    /// Called on the main thread for every tap while the engine runs, before
    /// the app handles the touch. Set it to nil to stop.
    public static var onTap: ((TracewayTap) -> Void)? {
        get { ReplayEngine.tapHandler.value }
        set { ReplayEngine.tapHandler.value = newValue }
    }
}

/// The engine behind `TracewayReplay`: a recordings transport, a replay
/// controller and the wireframe recorder, wired as `TracewayClient` wires
/// them, with the session and the settings coming from the caller. Its
/// state (the segment counter, the replay budget) lives in a directory of
/// its own, `Application Support/traceway_replay/<key of token and server>`.
final class ReplayEngine {
    /// What tests replace: the network, the recorder, the clock and where
    /// the state is kept.
    struct Overrides {
        var transport: HTTPTransport?
        var source: ReplaySource?
        var now: (() -> Int64)?
        var stateDirectory: URL?
        var segmentMs: Int?
    }

    private struct Settings {
        var mode: Mode
        var maxAgeMs: Int64
        var sessionSampled: Bool
        var maskAllInputs: Bool
        var images: TracewayImagePolicy
    }

    /// One queue for every engine of the process, so an engine started
    /// right after another stopped reads the state that one saved.
    /// Completions run on it too, also when no engine runs: in the order
    /// they were asked for.
    static let queue = DispatchQueue(label: "app.traceway.replay.engine", qos: .utility)
    /// Where a drain's timeout fires: not behind what the engine's queue
    /// still has to do.
    static let timeouts = DispatchQueue.global(qos: .utility)
    static let tapHandler = Locked<((TracewayTap) -> Void)?>(nil)
    static let maxLookbackMs: Int64 = 86_400_000
    static let maxDrainSeconds: TimeInterval = 60
    private static let sessionKey = "session"

    private static let lock = NSLock()
    private static var running: ReplayEngine?

    static var current: ReplayEngine? {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    let options: TracewayReplayOptions
    let recordings: RecordingsTransport
    let replay: ReplayController
    let store: StateStore
    private let stateDirectory: URL?
    private let testSource: ReplaySource?
    private let screen = Locked<String?>(nil)
    private let stopped = Locked(false)
    private var queue: DispatchQueue { ReplayEngine.queue }

    // On the engine's queue.
    private var sessionId: String?
    private var segmentIndex = 0
    private var settings: Settings?
    private var source: ReplaySource?
    private var ended = false

    #if canImport(UIKit)
    /// Where background tasks begin and end; tests stand in for UIKit.
    static var backgroundTasks: BackgroundTasks = ApplicationBackgroundTasks()
    // Main thread.
    private var recorder: WireframeRecorder?
    private var observers: [NSObjectProtocol] = []
    private var touches: [ObjectIdentifier: (start: CGPoint, time: TimeInterval)] = [:]
    #endif

    static func start(options: TracewayReplayOptions, overrides: Overrides? = nil) -> ReplayEngine? {
        if options.debug { Log.debugEnabled = true }
        let token = options.token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            Log.debug("replay not started: the token is empty")
            return nil
        }
        let given = options.baseUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let endpoints: TracewayEndpoints
        do {
            endpoints = try resolveEndpoints(given.isEmpty ? Traceway.defaultBaseUrl : given)
        } catch {
            Log.debug("replay not started: \(error)")
            return nil
        }
        lock.lock()
        if let engine = running {
            lock.unlock()
            return engine
        }
        let engine = ReplayEngine(token: token, endpoints: endpoints, options: options, overrides: overrides)
        guard ScreenClaim.take(ObjectIdentifier(engine)) else {
            lock.unlock()
            Log.debug("replay not started: a Traceway client with screenCapture records the screen")
            return nil
        }
        running = engine
        lock.unlock()
        engine.begin()
        Log.debug("replay engine started (\(TracewaySDK.version)) for \(endpoints.base)")
        return engine
    }

    static func stop() {
        lock.lock()
        let engine = running
        running = nil
        lock.unlock()
        engine?.shutDown()
    }

    private init(token: String, endpoints: TracewayEndpoints, options: TracewayReplayOptions, overrides: Overrides?) {
        self.options = options
        testSource = overrides?.source
        if let overrides = overrides {
            stateDirectory = overrides.stateDirectory
        } else if options.persistToDisk {
            let key = Ids.fingerprint64("\(token)@\(endpoints.base)")
            stateDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("traceway_replay").appendingPathComponent(key)
        } else {
            stateDirectory = nil
        }
        store = StateStore(directory: stateDirectory, destination: endpoints.base)
        recordings = RecordingsTransport(
            url: endpoints.recordings, token: token, transport: overrides?.transport ?? URLSessionTransport.shared
        )
        // A streamed segment should leave before the frame ring wraps, but
        // a small ring must not make a streamed session an upload every
        // fraction of a second: 5 to 10 seconds, as in `TracewayClient`.
        var engine: (() -> ReplayEngine?)?
        replay = ReplayController(
            transport: recordings,
            queue: ReplayEngine.queue,
            sessionId: { engine?()?.sessionId },
            nextSegmentIndex: { engine?()?.nextSegmentIndex() ?? 0 },
            segmentMs: overrides?.segmentMs ?? ReplayEngine.segmentMs(maxBufferFrames: options.maxBufferFrames, fps: options.fps),
            now: overrides?.now ?? Clock.nowMs
        )
        engine = { [weak self] in self }
    }

    /// How long a streamed segment is for a frame ring of `maxBufferFrames`
    /// at `fps`: four fifths of the ring, held to 5 to 10 seconds.
    static func segmentMs(maxBufferFrames: Int, fps: Int) -> Int {
        let ringMs = min(max(1, maxBufferFrames), TracewayOptions.maxBufferFramesLimit) * 1000
            / CapturePacer.clampedFps(fps)
        return min(max(ringMs * 4 / 5, TracewayClient.minSegmentMs), 10_000)
    }

    private func begin() {
        let source = testSource
        let directory = stateDirectory
        queue.async {
            if let directory = directory {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                excludeFromBackup(directory)
            }
            self.store.load()
            self.replay.budget.store = self.store
            if let source = source { self.attach(source) }
        }
        #if canImport(UIKit)
        if source == nil { onMain { self.installOnMain() } }
        #endif
    }

    private func attach(_ source: ReplaySource) {
        guard !ended else { return }
        self.source = source
        replay.attach(source)
        applySettings()
    }

    // MARK: - Calls

    func setSession(_ id: String?) {
        let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let next: String? = trimmed.isEmpty ? nil : String(trimmed.prefix(128))
        queue.async {
            guard !self.ended, next != self.sessionId else { return }
            if let previous = self.sessionId { self.replay.onSessionEnd(previous) }
            self.sessionId = next
            if let next = next {
                let saved = self.store.get(ReplayEngine.sessionKey)?.object
                let resumes = saved?["sessionId"]?.string == next
                self.segmentIndex = resumes ? max(0, saved?["segmentIndex"]?.int ?? 0) : 0
                self.saveSession()
                self.replay.budget.use(next)
                self.replay.onSessionStart()
            } else {
                self.replay.budget.use(nil)
            }
            self.applySettings()
        }
    }

    func apply(mode: String, maxAgeMs: Int64, sessionSampled: Bool, maskAllInputs: Bool, images: String) {
        let parsed: Mode
        switch mode {
        case "buffer": parsed = .buffer
        case "stream": parsed = .stream
        default: parsed = .off
        }
        let next = Settings(
            mode: parsed,
            maxAgeMs: min(max(maxAgeMs, 0), ReplayEngine.maxLookbackMs),
            sessionSampled: sessionSampled,
            maskAllInputs: maskAllInputs,
            images: TracewayImagePolicy(rawValue: images) ?? .off
        )
        queue.async {
            guard !self.ended else { return }
            self.settings = next
            self.applySettings()
        }
    }

    /// What `TracewayClient.applyReplay` does, with the caller's settings.
    private func applySettings() {
        guard let settings = settings else { return }
        if let recorder = source as? WireframeRecorder {
            let stricter = (settings.maskAllInputs && !recorder.maskAllInputs)
                || settings.images < recorder.imagePolicy
            recorder.maskAllInputs = settings.maskAllInputs
            recorder.imagePolicy = settings.images
            // The recorder dropped the frames it held; clips already made of
            // them are not uploaded either.
            if stricter { replay.discardRecorded() }
        }
        replay.apply(
            settings.mode,
            maxAgeMs: settings.maxAgeMs,
            sessionSampled: settings.sessionSampled && sessionId != nil
        )
    }

    func flush(lookbackMs: Int64, exceptionId: String?, _ completion: ((Bool) -> Void)?) {
        let done = Unchecked(completion)
        let lookback = min(max(lookbackMs, 0), ReplayEngine.maxLookbackMs)
        let exception = exceptionId.flatMap { $0.isEmpty ? nil : String($0.prefix(128)) }
        queue.async {
            let made = !self.ended && self.replay.flush(lookbackMs: lookback, exceptionId: exception)
            done.value?(made)
        }
    }

    func setScreenName(_ name: String?) {
        let next = name.flatMap { $0.isEmpty ? nil : String($0.prefix(512)) }
        let changed = screen.withValue { current -> Bool in
            defer { current = next }
            return current != next
        }
        #if canImport(UIKit)
        // The new screen in the replay as soon as the main thread is free.
        if changed { onMain { self.recorder?.screenChanged() } }
        #else
        _ = changed
        #endif
    }

    func stats(_ completion: @escaping ([String: Double]) -> Void) {
        let done = Unchecked(completion)
        queue.async {
            guard !self.ended else {
                done.value([:])
                return
            }
            self.replay.afterEncodes { done.value(self.snapshot()) }
        }
    }

    private func snapshot() -> [String: Double] {
        var out: [String: Double] = [:]
        for (key, value) in replay.budget.snapshot(sessionId) { out[key] = Double(value) }
        out["traceway.replay.failed_segments"] = Double(recordings.failedSegments)
        if let stats = replay.captureStats, stats.captures > 0 {
            if let rate = stats.medianRate, rate.isFinite {
                out["traceway.replay.capture_rate"] = (rate * 10).rounded() / 10
            }
            out["traceway.replay.dropped_captures"] = Double(stats.dropped)
        }
        return out
    }

    func drain(timeout: TimeInterval, _ completion: @escaping (Bool) -> Void) {
        let seconds = timeout.isNaN ? 0 : min(max(timeout, 0), ReplayEngine.maxDrainSeconds)
        let done = Unchecked(completion)
        let fired = Locked(false)
        let finish: (Bool) -> Void = { sent in
            let first = fired.withValue { fired -> Bool in
                defer { fired = true }
                return !fired
            }
            if first { done.value(sent) }
        }
        queue.async {
            guard !self.ended else {
                finish(true)
                return
            }
            self.replay.drain { finish(self.recordings.pending == 0) }
        }
        ReplayEngine.timeouts.asyncAfter(deadline: .now() + seconds) { finish(false) }
    }

    // MARK: - Session

    private func nextSegmentIndex() -> Int {
        let index = segmentIndex
        segmentIndex = segmentIndex == Int.max ? 0 : segmentIndex + 1
        saveSession()
        return index
    }

    private func saveSession() {
        guard let sessionId = sessionId else { return }
        store.set(ReplayEngine.sessionKey, [
            "sessionId": .string(sessionId),
            "segmentIndex": JSON(segmentIndex),
        ])
    }

    // MARK: - Stop

    private func shutDown() {
        stopped.value = true
        ScreenClaim.release(ObjectIdentifier(self))
        #if canImport(UIKit)
        onMain { self.uninstallOnMain() }
        #endif
        queue.async {
            guard !self.ended else { return }
            self.ended = true
            // A streaming session's tail goes up under the session.
            if let session = self.sessionId { self.replay.onSessionEnd(session) }
            self.replay.stop()
            // An engine started next reads this file: it is complete before
            // that one's turn on the queue, and this engine writes no more.
            self.store.flush()
            self.store.seal()
            // The engine lives until the tail is assembled and handed to
            // the network.
            self.replay.drain { self.finished() }
        }
    }

    private func finished() {
        Log.debug("replay engine stopped")
    }

    // MARK: - UIKit

    #if canImport(UIKit)
    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    private func installOnMain() {
        guard !stopped.value else { return }
        let recorder = WireframeRecorder(
            maxFrames: max(2, options.maxBufferFrames),
            fps: CapturePacer.clampedFps(options.fps),
            debug: options.debug
        )
        let screen = self.screen
        recorder.screenName = { screen.value }
        recorder.imageBudget = replay.budget
        self.recorder = recorder
        AppEventHooks.replay = AppEventHooks.Receiver(
            sendEvent: { [weak self] event in self?.handle(event) },
            viewDidAppear: { [weak self] _ in
                tw_mark_screen_changed()
                self?.recorder?.screenChanged()
            }
        )
        AppEventHooks.install()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in guarded("replay didEnterBackground") { self?.didEnterBackground() } })
        observers.append(center.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in guarded("replay willTerminate") { self?.willTerminate() } })
        queue.async { self.attach(recorder) }
    }

    private func uninstallOnMain() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        touches.removeAll()
        guard recorder != nil else { return }
        recorder = nil
        // An engine started since has set its own.
        if ReplayEngine.current == nil { AppEventHooks.replay = nil }
    }

    /// The app may be killed in the background: a streaming session's
    /// segment leaves under a background task, which ends when the upload
    /// is done or the system's time runs out.
    private func didEnterBackground() {
        let task = BackgroundTask(ReplayEngine.backgroundTasks, name: "Traceway replay")
        queue.async {
            guard !self.ended else {
                DispatchQueue.main.async { task.end() }
                return
            }
            self.replay.onPaused()
            self.replay.drain {
                self.store.flush()
                DispatchQueue.main.async { task.end() }
            }
        }
    }

    /// The process ends: what a streaming session recorded since its last
    /// segment gets up to 2 s to leave, as the client's last flush does.
    private func willTerminate() {
        let done = DispatchSemaphore(value: 0)
        queue.async {
            guard !self.ended else {
                done.signal()
                return
            }
            self.replay.onPaused()
            self.replay.drain {
                self.store.flush()
                done.signal()
            }
        }
        _ = done.wait(timeout: .now() + 2)
    }

    /// The touches of an event the app is about to receive: the replay's
    /// pointers, and each tap for `TracewayReplay.onTap`.
    private func handle(_ event: UIEvent) {
        guard event.type == .touches, let all = event.allTouches, !stopped.value else { return }
        recorder?.handle(event)
        for touch in all {
            guard let window = touch.window, !ClassInfo.of(window).isKeyboardWindow else { continue }
            let point = touch.location(in: window)
            let key = ObjectIdentifier(touch)
            switch touch.phase {
            case .began:
                touches[key] = (point, touch.timestamp)
            case .ended:
                guard let began = touches.removeValue(forKey: key) else { continue }
                let tap = TapGesture.isTap(
                    dx: Double(point.x - began.start.x), dy: Double(point.y - began.start.y),
                    durationMs: millisecondsSaturating(touch.timestamp - began.time)
                )
                if tap { report(tapAt: point, in: window, view: touch.view, event: event) }
            case .cancelled:
                touches.removeValue(forKey: key)
            default:
                break
            }
        }
        if touches.count > 32 { touches.removeAll() }
    }

    private func report(tapAt point: CGPoint, in window: UIWindow, view: UIView?, event: UIEvent) {
        guard let handler = ReplayEngine.tapHandler.value else { return }
        // Found with the tap's own event, as the client finds it: an app's
        // `hitTest(_:with:)` that unwraps its event traps on nil.
        let path = TouchTracker.path(at: point, in: window, view: view, event: event)
        let target = path.flatMap { describeTap($0) }
        handler(TracewayTap(
            x: Double(point.x), y: Double(point.y),
            selector: target?.selector, tag: target?.tag, id: target?.id, text: target?.text, label: target?.label
        ))
    }
    #endif

    // MARK: - Testing

    /// Stops the engine and waits until its queue has run what was asked.
    static func resetForTesting() {
        stop()
        queue.sync {}
        tapHandler.value = nil
    }

    /// Runs `body` on the engine's queue and waits for it.
    func onQueueForTesting<T>(_ body: () -> T) -> T { queue.sync(execute: body) }

    /// Runs what this engine has queued so far at the caller's priority:
    /// its calls, the clips they asked for, their hand-over to the uploads
    /// and what the uploads' queue has to do. Its queues are utility
    /// queues, the first to wait when a CI runner is busy; a test that only
    /// waited for them would time out there with nothing wrong.
    func settleForTesting() {
        queue.sync {}
        replay.waitForEncodesForTesting()
        queue.sync {}
        _ = recordings.pending
        queue.sync {}
    }

    var currentSessionForTesting: String? { queue.sync { sessionId } }
}
