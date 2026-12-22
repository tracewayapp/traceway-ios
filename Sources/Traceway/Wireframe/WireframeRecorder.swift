import Foundation
import TracewaySignalSupport
#if canImport(UIKit)
import UIKit
#endif

/// One captured screen: the wireframe DOM of what the app showed.
struct WireframeFrame {
    /// The element holding the screen (`screenNodeId`); nil while nothing is
    /// on screen (the app is in the background, the recorder stopped).
    var screen: VNode?
    /// Size of the screen in points.
    var width: Double
    var height: Double
    var timestampMs: Int64
    /// The screen on top when the frame was taken, the replay's address.
    var href: String?
}

/// Records the screen as a wireframe in rrweb's format, the same as the
/// Flutter SDK's wireframe recorder: the app's view hierarchy becomes an
/// HTML document, and what changes from frame to frame becomes rrweb
/// mutations. The dashboard replays it with the same player as a browser
/// session.
///
/// On iOS the capture keeps the rules of `CapturePacer`: a queue of its
/// own (`app.traceway.capture`) ticks every 200 ms and decides; a capture
/// happens only when something on screen may have changed (a layer
/// property, layout or drawing, a touch, a scroll or animation under way, or
/// a last capture that differed from the one before), at most `fps` (1–5)
/// times a second, never queued, slower when it falls behind, and within a
/// main-thread time bank. Its one main-thread part is the read of the view
/// tree into immutable nodes, at the end of a run-loop pass (after Core
/// Animation's commit), not from a timer in the middle of the app's UI
/// work; keeping the frame runs on the capture queue. Frames share the nodes that did not change, and a frame that
/// shows the same as the last is not kept, so the ring of the last
/// `maxFrames` frames stays small. A clip is assembled when it is asked
/// for: a full snapshot of the screen as it was when the clip starts, then
/// the mutations and touches up to its end, so every clip and segment plays
/// on its own.
///
/// Frames and touches arrive on the main thread; the `ReplaySource` calls
/// come from the client's queue. A lock keeps them apart.
final class WireframeRecorder: ReplaySource {
    let fps: Int
    let debug: Bool
    private let now: () -> Int64
    private let maxFrames: Int

    private let lock = NSLock()
    private var frames: [WireframeFrame] = []
    private var pointers: [WireframePointer] = []
    private var lastMoveMs: [Int: Int64] = [:]
    private var running = false
    private var paused = false
    private var maskInputs = true
    private var images: TracewayImagePolicy = .off
    private var resetRequested = false
    /// Counts the times the frames held were dropped (a stricter setting):
    /// a frame read before a drop is not kept after it.
    private var generation = 0

    static let maxPointers = 4000
    static let moveIntervalMs: Int64 = 50
    /// A frame or touch this much older than the last one kept was not read
    /// before it (that is a matter of milliseconds, of a capture queue that
    /// was behind): the wall clock was set back in between.
    static let clockStepMs: Int64 = 10_000

    /// The screen on top, shown as the replay's address. Called on the main
    /// thread at every capture.
    var screenName: (() -> String?)?

    #if canImport(UIKit)
    /// The capture behind the frames, made at the first tick. Main thread
    /// only.
    private(set) var capture: WireframeCapture?
    private var captureTimer: DispatchSourceTimer?
    private var runLoopObserver: CFRunLoopObserver?
    private var observers: [NSObjectProtocol] = []
    private let captureQueue = DispatchQueue(label: "app.traceway.capture", qos: .utility)
    /// The start of the capture whose main-thread read is awaited.
    private let readRequest = Locked<Int64?>(nil)
    /// Capture queue only: `tw_screen_changes()` when the last capture
    /// started, and whether that capture found the screen changed or moving.
    private var changesAtLastCapture: UInt64 = .max
    private var keepCapturing = false
    /// Main thread: the last read saw a scroll or an animation under way.
    private let sawMotion = Locked(false)
    /// Main thread: the scroll views the last read saw moving, until they
    /// have come to rest (then one settle capture).
    private var movingScrollViews: [WeakScrollView] = []

    private final class WeakScrollView {
        weak var view: UIScrollView?
        init(_ view: UIScrollView) { self.view = view }
    }
    /// Main thread: the windows the last read walked, which the frames show.
    private var readWindows: [WeakWindow] = []

    private final class WeakWindow {
        weak var window: UIWindow?
        init(_ window: UIWindow) { self.window = window }
    }
    /// Tests: called on the capture queue for each frame kept from a
    /// paced capture, with whether that ran on the main thread.
    var onCaptureProcessed: ((Bool) -> Void)?
    /// Tests: called on the main thread for each read of the screen.
    var onRead: (() -> Void)?
    private var keyboardFrame: CGRect?
    private var touchStarts: [Int: (x: Double, y: Double, ms: Int64)] = [:]
    private var captureSeconds: Double = 0
    private var captureCount = 0

    /// The windows recorded, back to front; the app's visible windows when
    /// nil. Main thread only.
    var windows: (() -> [UIWindow])?
    #endif

    /// Counts the bytes of the pictures inlined per session. Set once, on
    /// the main thread, before the recorder starts.
    var imageBudget: CollectionBudget?

    /// When captures happen, and how they keep up.
    let pacer: CapturePacer

    init(maxFrames: Int = 150, fps: Int = 5, debug: Bool = false, now: @escaping () -> Int64 = Clock.nowMs) {
        self.maxFrames = min(max(2, maxFrames), TracewayOptions.maxBufferFramesLimit)
        self.fps = CapturePacer.clampedFps(fps)
        pacer = CapturePacer(fps: fps, bank: .shared)
        self.debug = debug
        self.now = now
    }

    /// Masks what is typed into text fields, as rrweb's `maskAllInputs`
    /// does. On by default; remote settings can switch it off
    /// (`replay.maskAllInputs`). Switching it on drops the frames held,
    /// which show what was typed, and takes the screen again at once.
    var maskAllInputs: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return maskInputs
        }
        set {
            lock.lock()
            let stricter = newValue && !maskInputs
            if maskInputs != newValue {
                maskInputs = newValue
                resetRequested = true
            }
            if stricter { dropRecorded() }
            lock.unlock()
            if stricter { captureAgain() }
        }
    }

    /// When the pictures of image views are inlined (`replay.images` held at
    /// `TracewayOptions.replayImages`). Off by default: the client sets it
    /// from the settings. Decided at each capture. A stricter policy
    /// (`always` to `wifi` or `off`, `wifi` to `off`) drops the frames
    /// held, which may show pictures, and takes the screen again at once.
    var imagePolicy: TracewayImagePolicy {
        get {
            lock.lock(); defer { lock.unlock() }
            return images
        }
        set {
            lock.lock()
            let stricter = newValue < images
            images = newValue
            if stricter { dropRecorded() }
            lock.unlock()
            if stricter { captureAgain() }
        }
    }

    /// Forgets the frames and touches held. Called with the lock held.
    private func dropRecorded() {
        generation += 1
        frames.removeAll()
        pointers.removeAll()
        lastMoveMs.removeAll()
        resetRequested = true
    }

    /// Takes the screen now instead of at the next tick, after the frames
    /// held were dropped.
    private func captureAgain() {
        #if canImport(UIKit)
        onMain { self.captureNow() }
        #endif
    }

    /// Number of distinct screens held; never more than the ring's capacity.
    var bufferedFrameCount: Int {
        lock.lock(); defer { lock.unlock() }
        return frames.count
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        paused = false
        lock.unlock()
        #if canImport(UIKit)
        onMain { self.startOnMain() }
        #endif
    }

    func stop() {
        lock.lock()
        if !running {
            lock.unlock()
            return
        }
        running = false
        lock.unlock()
        // A capture the clock asked for and the main thread has not read
        // goes with the recorder (`stopOnMain` drops its request): the pacer
        // must not wait for it, or a recorder started again (the replay
        // turned off and on) never captures at its pace again.
        pacer.abandon()
        #if canImport(UIKit)
        onMain { self.stopOnMain() }
        #endif
        pushBlank()
    }

    func clearBuffer() {
        lock.lock(); defer { lock.unlock() }
        dropRecorded()
    }

    // MARK: - Frames

    /// Keeps a captured frame, unless it shows the same as the last one;
    /// whether it was kept.
    @discardableResult
    func push(_ frame: WireframeFrame) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return pushLocked(frame)
    }

    /// The same for a frame read while the frames were at `generation`:
    /// nothing when they were dropped since.
    private func push(_ frame: WireframeFrame, readAt generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard generation == self.generation else { return false }
        return pushLocked(frame)
    }

    private func pushLocked(_ frame: WireframeFrame) -> Bool {
        // A frame read before the last one kept (a blank pushed when the app
        // left the foreground), or while in the background, is stale. One
        // that is older by more than `clockStepMs` was not read before it:
        // the wall clock was set back.
        if paused { return false }
        if let last = frames.last, frame.timestampMs < last.timestampMs {
            guard last.timestampMs - frame.timestampMs > WireframeRecorder.clockStepMs else { return false }
            dropStampedAfter(frame.timestampMs)
        }
        if let last = frames.last, last.screen === frame.screen,
           last.width == frame.width, last.height == frame.height {
            return false
        }
        frames.append(frame)
        if frames.count > maxFrames { frames.removeFirst(frames.count - maxFrames) }
        return true
    }

    /// The wall clock was set back to `ms`: what is held from later is, by
    /// the clock, still to come. It goes, or nothing read from now on would
    /// be kept, and no clip cut, until the clock has caught up. Called with
    /// the lock held.
    private func dropStampedAfter(_ ms: Int64) {
        frames.removeAll { $0.timestampMs > ms }
        pointers.removeAll { $0.timestampMs > ms }
        lastMoveMs.removeAll()
    }

    var captureStats: CapturePacer.Stats? { pacer.stats }

    func resetCaptureStats() { pacer.reset() }

    /// Nothing is on screen from now on: the app went to the background or
    /// the recorder stopped.
    func pushBlank() {
        lock.lock(); defer { lock.unlock() }
        pushBlankLocked()
    }

    /// True when a blank frame was added: none is while one is the last.
    @discardableResult
    private func pushBlankLocked() -> Bool {
        guard let last = frames.last, last.screen != nil else { return false }
        frames.append(WireframeFrame(
            screen: nil, width: last.width, height: last.height, timestampMs: now(), href: last.href
        ))
        if frames.count > maxFrames { frames.removeFirst(frames.count - maxFrames) }
        return true
    }

    // MARK: - Pointers

    /// A finger (`touch`) or a pointer went down at `x`, `y`, in points of
    /// the screen the frames are captured in.
    func pointerDown(pointer: Int, x: Double, y: Double, touch: Bool) {
        add(WireframePointer(kind: .down, x: x, y: y, timestampMs: now(), touch: touch))
    }

    /// Moves are kept at most every 50 ms per pointer.
    func pointerMove(pointer: Int, x: Double, y: Double, touch: Bool) {
        let ms = now()
        lock.lock()
        // (`ms >= last`: not against a move the clock, set back, has yet
        // to reach.)
        if let last = lastMoveMs[pointer], ms >= last, ms - last < WireframeRecorder.moveIntervalMs {
            lock.unlock()
            return
        }
        lastMoveMs[pointer] = ms
        lock.unlock()
        add(WireframePointer(kind: .move, x: x, y: y, timestampMs: ms, touch: touch))
    }

    /// `tap` when the pointer went up where it went down, a click.
    func pointerUp(pointer: Int, x: Double, y: Double, touch: Bool, tap: Bool) {
        lock.lock()
        lastMoveMs.removeValue(forKey: pointer)
        lock.unlock()
        add(WireframePointer(kind: tap ? .tap : .up, x: x, y: y, timestampMs: now(), touch: touch))
    }

    func pointerCancel(pointer: Int, x: Double, y: Double, touch: Bool) {
        lock.lock()
        lastMoveMs.removeValue(forKey: pointer)
        lock.unlock()
        add(WireframePointer(kind: .cancel, x: x, y: y, timestampMs: now(), touch: touch))
    }

    private func add(_ pointer: WireframePointer) {
        lock.lock(); defer { lock.unlock() }
        guard running, !paused else { return }
        if let last = pointers.last, last.timestampMs - pointer.timestampMs > WireframeRecorder.clockStepMs {
            dropStampedAfter(pointer.timestampMs)
        }
        pointers.append(pointer)
        if pointers.count > WireframeRecorder.maxPointers {
            pointers.removeFirst(pointers.count - WireframeRecorder.maxPointers)
        }
    }

    // MARK: - Clips

    func hasFrames(sinceMs: Int64?, untilMs: Int64?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let since = sinceMs, let until = untilMs, since >= until { return false }
        if let since = sinceMs {
            let at = WireframeRecorder.frameIndex(frames, at: since)
            if at >= 0, frames[at].screen != nil { return true }
        }
        return frames.contains { f in
            f.screen != nil
                && (sinceMs.map { f.timestampMs >= $0 } ?? true)
                && (untilMs.map { f.timestampMs < $0 } ?? true)
        }
    }

    /// A frame in the window is a change of the screen or, without a
    /// screen, the app leaving: a replay has to show that it left, also
    /// when the screen it left was at rest.
    func hasActivity(sinceMs: Int64, untilMs: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard sinceMs < untilMs else { return false }
        return frames.contains { $0.timestampMs >= sinceMs && $0.timestampMs < untilMs }
            || pointers.contains { $0.timestampMs >= sinceMs && $0.timestampMs < untilMs }
    }

    /// True when the away frame carries this millisecond: pushed by this
    /// call, or just before it by the recorder's own observer of the
    /// background, which may hear of it first.
    @discardableResult
    func appLeft() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if pushBlankLocked() { return true }
        guard let last = frames.last, last.screen == nil else { return false }
        return last.timestampMs >= now()
    }

    func captureRecording(clipId: String, sinceMs: Int64?, untilMs: Int64?) -> SessionRecordingPayload? {
        captureRecording(clipId: clipId, sinceMs: sinceMs, untilMs: untilMs, countedFor: nil)
    }

    func captureRecording(
        clipId: String, sinceMs: Int64?, untilMs: Int64?, countedFor session: String?
    ) -> SessionRecordingPayload? {
        lock.lock()
        let frames = self.frames
        let pointers = self.pointers
        lock.unlock()

        let end = untilMs ?? now()
        // An empty or inverted window holds nothing to replay.
        if let since = sinceMs, since >= end { return nil }
        var index = sinceMs.map { WireframeRecorder.frameIndex(frames, at: $0) } ?? -1
        let start: Int64
        if let since = sinceMs, index >= 0, frames[index].screen != nil {
            start = since
        } else {
            index = -1
            for (i, f) in frames.enumerated() {
                if f.screen == nil { continue }
                if let since = sinceMs, f.timestampMs < since { continue }
                if f.timestampMs >= end { break }
                index = i
                break
            }
            if index < 0 { return nil }
            start = frames[index].timestampMs
        }

        var screenEvents: [JSON] = []
        // Each frame as the clip shows it: with the rules of the pictures
        // the clip shows, not of every one the frame still holds.
        var rasters = ClipRasters()
        // The pictures it carries are counted for `session` when the clip
        // is taken for upload; one that no longer fits the session's image
        // allowance is left out.
        var pictures = ClipPictures(budget: imageBudget, session: session)
        func view(_ frame: WireframeFrame, fresh: Bool) -> VNode? {
            guard let screen = frame.screen else {
                rasters.clearScreen()
                return nil
            }
            let frameRasters = FrameRasters(screen)
            pictures.meet(frameRasters)
            let step = rasters.step(screen, frameRasters, fresh: fresh, without: pictures.refused)
            rasters.take(step)
            return step.view
        }
        func snapshot(_ frame: WireframeFrame, _ shown: VNode?, at ms: Int64) {
            screenEvents.append([
                "type": 4,
                "data": [
                    "href": .string(frame.href ?? "/"),
                    "width": JSON(Int(saturating: frame.width.rounded())),
                    "height": JSON(Int(saturating: frame.height.rounded())),
                ],
                "timestamp": JSON(ms),
            ])
            screenEvents.append([
                "type": 2,
                "data": [
                    "node": serializeDocument(shown ?? WireframeRecorder.awayScreen(frame.width, frame.height)),
                    "initialOffset": ["left": 0, "top": 0],
                ],
                "timestamp": JSON(ms),
            ])
        }

        var previous = frames[index]
        var previousView = view(previous, fresh: true)
        snapshot(previous, previousView, at: start)
        var i = index + 1
        while i < frames.count {
            let frame = frames[i]
            if frame.timestampMs >= end { break }
            if let before = previousView, frame.screen != nil,
               previous.width == frame.width, previous.height == frame.height,
               let after = view(frame, fresh: false) {
                if let mutation = diffScreens(before, after) {
                    screenEvents.append(["type": 3, "data": mutation, "timestamp": JSON(frame.timestampMs)])
                }
                previousView = after
            } else {
                previousView = view(frame, fresh: true)
                snapshot(frame, previousView, at: frame.timestampMs)
            }
            previous = frame
            i += 1
        }

        var pointerEvents: [JSON] = []
        for p in pointers where p.timestampMs >= start && p.timestampMs < end {
            pointerEvents.append(contentsOf: WireframeRecorder.events(of: p))
        }
        var events = WireframeRecorder.merge(screenEvents, pointerEvents)
        if let last = events.last?["timestamp"]?.number, Int64(last) < end {
            // The screen stayed as it was until the clip ends: the replay's
            // timeline runs to then.
            events.append([
                "type": 5,
                "data": ["tag": "traceway.end", "payload": [:]],
                "timestamp": JSON(end),
            ])
        }
        let clip = SessionRecordingPayload(clipId: clipId, events: events, startedAtMs: start, endedAtMs: end,
                                           pictures: pictures.carried)
        // Reduced to its layout: the pictures held for it do not leave.
        if clip.pictures.isEmpty { imageBudget?.release(pictures.carried, for: session) }
        if debug {
            NSLog("[Traceway] wireframe clip of %ld events, %ldKB, %.1fs", events.count, clip.approxBytes / 1024,
                  Double(end - start) / 1000)
        }
        return clip
    }

    /// The most pieces one window of a session is cut into.
    static let maxRasterCuts = 15

    func rasterCuts(sinceMs: Int64, untilMs: Int64) -> [Int64] {
        lock.lock()
        let frames = self.frames
        lock.unlock()
        guard sinceMs < untilMs else { return [] }
        // The frame the clip opens with, as `captureRecording` picks it.
        var index = WireframeRecorder.frameIndex(frames, at: sinceMs)
        if index < 0 || frames[index].screen == nil {
            guard let first = frames.firstIndex(where: {
                $0.screen != nil && $0.timestampMs >= sinceMs && $0.timestampMs < untilMs
            }) else { return [] }
            index = first
        }
        let limit = WireframeRasterBudget.maxBytes
        var cuts: [Int64] = []
        var rasters = ClipRasters()
        var previous = frames[index]
        if let screen = previous.screen { rasters.take(rasters.step(screen, FrameRasters(screen), fresh: true)) }
        for frame in frames[(index + 1)...] {
            if frame.timestampMs >= untilMs { break }
            defer { previous = frame }
            guard let screen = frame.screen else {
                rasters.clearScreen()
                continue
            }
            let fresh = previous.screen == nil || previous.width != frame.width || previous.height != frame.height
            let frameRasters = FrameRasters(screen)
            let step = rasters.step(screen, frameRasters, fresh: fresh)
            if rasters.bytes + step.added > limit, cuts.count < WireframeRecorder.maxRasterCuts {
                // A segment from this frame on starts with its pictures only:
                // worth it when they fit.
                let opening = ClipRasters().step(screen, frameRasters, fresh: true)
                if opening.added <= limit {
                    cuts.append(frame.timestampMs)
                    rasters = ClipRasters()
                    rasters.take(opening)
                    continue
                }
            }
            rasters.take(step)
        }
        return cuts
    }

    /// The index of the frame showing at `at`: the last one taken at or
    /// before it, or -1.
    static func frameIndex(_ frames: [WireframeFrame], at: Int64) -> Int {
        var i = frames.count - 1
        while i >= 0 {
            if frames[i].timestampMs <= at { return i }
            i -= 1
        }
        return -1
    }

    static func merge(_ a: [JSON], _ b: [JSON]) -> [JSON] {
        func time(_ e: JSON) -> Double { e["timestamp"]?.number ?? 0 }
        var out: [JSON] = []
        out.reserveCapacity(a.count + b.count)
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if j >= b.count || (i < a.count && time(a[i]) <= time(b[j])) {
                out.append(a[i])
                i += 1
            } else {
                out.append(b[j])
                j += 1
            }
        }
        return out
    }

    static func events(of p: WireframePointer) -> [JSON] {
        // A point UIKit converted through a transform that cannot be inverted
        // is NaN or infinite.
        let x = JSON(Int(saturating: p.x.rounded())), y = JSON(Int(saturating: p.y.rounded()))
        let ms = JSON(p.timestampMs)
        func interaction(_ type: Int) -> JSON {
            [
                "type": 3,
                "data": [
                    "source": 2,
                    "type": JSON(type),
                    "id": JSON(screenNodeId),
                    "x": x,
                    "y": y,
                    "pointerType": p.touch ? 2 : 0,
                ],
                "timestamp": ms,
            ]
        }
        switch p.kind {
        case .down:
            return [interaction(p.touch ? 7 : 1)]
        case .move:
            return [[
                "type": 3,
                "data": [
                    "source": p.touch ? 6 : 1,
                    "positions": [["x": x, "y": y, "id": JSON(screenNodeId), "timeOffset": 0]],
                ],
                "timestamp": ms,
            ]]
        case .up:
            return [interaction(p.touch ? 9 : 0)]
        case .tap:
            return [interaction(p.touch ? 9 : 0), interaction(2)]
        case .cancel:
            return [interaction(p.touch ? 10 : 0)]
        }
    }

    /// What the replay shows while the app is in the background.
    static func awayScreen(_ width: Double, _ height: Double) -> VNode {
        VNode(
            element: screenNodeId,
            tag: "div",
            attributes: [
                "id": "tw",
                "style": screenNodeStyle(width: width.rounded(), height: height.rounded()) + "background:#1e1e1e",
            ],
            children: [
                VNode(
                    element: awayScreenTextBoxId,
                    tag: "div",
                    attributes: ["style": "left:0;top:45%;width:100%;text-align:center;color:#9e9e9e;font-size:14px"],
                    children: [VNode(text: awayScreenTextId, text: "App in the background")]
                ),
            ]
        )
    }

    // MARK: - UIKit

    #if canImport(UIKit)
    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func setPaused(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        paused = value
        if value { pushBlankLocked() }
    }

    private func startOnMain() {
        guard isRunning, captureTimer == nil else { return }
        ScreenChangeHooks.install()
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.setPaused(true)
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.setPaused(false)
            self.readNow()
        })
        observers.append(center.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main
        ) { [weak self] note in
            self?.keyboardChanged(note)
        })
        observers.append(center.addObserver(
            forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main
        ) { [weak self] _ in
            tw_mark_screen_changed()
            self?.keyboardFrame = nil
        })
        // The keyboard done moving changed the layout under it.
        for name in [UIResponder.keyboardDidShowNotification, UIResponder.keyboardDidHideNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.screenChanged()
            })
        }
        // Typing: when it pauses, a settle capture shows what was typed.
        for name in [UITextField.textDidChangeNotification, UITextView.textDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self = self else { return }
                tw_mark_screen_changed()
                self.pacer.typed(atMs: self.now())
            })
        }
        setPaused(UIApplication.shared.applicationState == .background)
        // The read runs when the main run loop is about to wait: after the
        // app's UI work of this pass and Core Animation's commit (order
        // 2,000,000), in every mode, so also while a finger tracks a list.
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_100
        ) { [weak self] _, _ in
            self?.readIfRequested()
        }
        if let observer = observer { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
        runLoopObserver = observer
        let timer = DispatchSource.makeTimerSource(queue: captureQueue)
        let interval = DispatchTimeInterval.milliseconds(Int(CapturePacer.minIntervalMs))
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.captureTick() }
        timer.resume()
        captureTimer = timer
        if debug { NSLog("[Traceway] wireframe recorder started (up to %ldfps)", fps) }
        // The first frame is there when `start` returns on the main thread.
        captureNow()
    }

    private func stopOnMain() {
        captureTimer?.cancel()
        captureTimer = nil
        if let observer = runLoopObserver {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            CFRunLoopObserverInvalidate(observer)
        }
        runLoopObserver = nil
        // The read a tick asked for goes with the recorder. When that tick
        // came after the recorder was started again (a stop and a start
        // from another thread both wait for the main thread, and the clock
        // of before ticks meanwhile), `stop` has told the pacer already and
        // the pacer counts this read as under way: it is told again, or it
        // would wait for the read and find every later tick busy.
        let dropped = readRequest.withValue { request -> Bool in
            defer { request = nil }
            return request != nil
        }
        if dropped { pacer.abandon() }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        keyboardFrame = nil
        touchStarts.removeAll()
    }

    private func keyboardChanged(_ note: Notification) {
        tw_mark_screen_changed()
        guard let value = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue else { return }
        let frame = value.cgRectValue
        let screen = capture?.screenWindow?.screen.bounds
        keyboardFrame = frame.isEmpty || (screen.map { frame.minY >= $0.maxY } ?? false) ? nil : frame
    }

    /// A screen appeared (a push, a pop, a presentation) or the keyboard is
    /// done moving: a settle capture as soon as the main run loop is about
    /// to wait, whatever the pace; the time bank and 5 a second still hold.
    /// Main thread.
    func screenChanged() {
        tw_mark_screen_changed()
        pacer.settle()
        captureQueue.async { [weak self] in self?.captureTick() }
    }

    /// Captures a frame now, outside the pace, and returns once it is kept.
    /// Main thread only.
    func captureNow() {
        readNow()
        captureQueue.sync {}
    }

    /// A tick of the capture clock, on the capture queue: the pacer
    /// decides, and a capture asks the main thread for its read.
    private func captureTick() {
        lock.lock()
        let active = running && !paused
        lock.unlock()
        guard active else { return }
        let changes = UInt64(tw_screen_changes())
        let dirty = changes != changesAtLastCapture || keepCapturing || sawMotion.value
        let startMs = now()
        guard pacer.tick(nowMs: startMs, dirty: dirty) == .capture else { return }
        // Changes from now on are the next capture's.
        changesAtLastCapture = changes
        keepCapturing = false
        readRequest.value = startMs
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// Main thread, at the end of a run-loop pass: the read a capture asked
    /// for, then the rest on the capture queue.
    private func readIfRequested() {
        settleIfAtRest()
        guard let startMs = readRequest.withValue({ request -> Int64? in
            defer { request = nil }
            return request
        }) else { return }
        let readAtMs = now()
        let read = readScreen()
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            var kept = false
            if let frame = read.frame { kept = self.push(frame, readAt: read.generation) }
            // A screen that changed may go on changing (an update without a
            // layer change of its own is caught by the capture after it).
            if kept { self.keepCapturing = true }
            let totalMs = Double(self.now() - startMs)
            self.pacer.finished(readAtMs: readAtMs, mainMs: read.mainMs, totalMs: max(totalMs, read.mainMs))
            self.onCaptureProcessed?(Thread.isMainThread)
            self.reportCaptureTime()
        }
    }

    /// The scroll views the last read saw moving have all come to rest:
    /// one settle capture shows where they stopped. Main thread, at every
    /// run-loop pass (a few property reads).
    private func settleIfAtRest() {
        guard !movingScrollViews.isEmpty else { return }
        let moving = movingScrollViews.contains { box in
            guard let view = box.view else { return false }
            return view.isTracking || view.isDragging || view.isDecelerating
        }
        guard !moving else { return }
        movingScrollViews = []
        pacer.settle()
    }

    /// Reads the screen and keeps the frame, now (captureNow, a return to
    /// the foreground, a stricter setting). Frames are kept on the capture
    /// queue in the order they were read. Main thread only.
    private func readNow() {
        let read = readScreen()
        guard let frame = read.frame else { return }
        captureQueue.async { [weak self] in _ = self?.push(frame, readAt: read.generation) }
    }

    /// The one main-thread part of a capture: the view tree as immutable
    /// nodes, and how long reading it took.
    private func readScreen() -> (frame: WireframeFrame?, mainMs: Double, generation: Int) {
        lock.lock()
        let active = running && !paused
        let mask = maskInputs
        let policy = images
        let reset = resetRequested
        resetRequested = false
        let generation = self.generation
        lock.unlock()
        guard active else { return (nil, 0, generation) }
        onRead?()
        let capture = self.capture ?? WireframeCapture()
        self.capture = capture
        if reset { capture.reset() }
        capture.maskAllInputs = mask
        capture.imagePolicy = policy
        if capture.images.budget == nil { capture.images.budget = imageBudget }
        let started = CFAbsoluteTimeGetCurrent()
        let shown = windows?() ?? WireframeRoots.visibleWindows()
        readWindows = shown.map { WeakWindow($0) }
        let frame = capture.capture(windows: shown, timestampMs: now(), href: screenName?(), keyboardFrame: keyboardFrame)
        let seconds = CFAbsoluteTimeGetCurrent() - started
        sawMotion.value = capture.sawMotion
        if !capture.movingScrollViews.isEmpty {
            movingScrollViews = capture.movingScrollViews.map { WeakScrollView($0) }
        }
        captureQueue.async { [weak self] in
            self?.captureSeconds += seconds
            self?.captureCount += 1
        }
        return (frame, seconds * 1000, generation)
    }

    /// The debug log's capture time (`M-SDK-4`): main thread and in all.
    /// Capture queue.
    private func reportCaptureTime() {
        guard debug, captureCount > 0, captureCount % 100 == 0 else { return }
        let stats = pacer.stats
        NSLog("[Traceway] wireframe capture takes %.2f ms on average on the main thread, %.2f ms in all, %.1f captures/s, %ld dropped, %.2f ms waiting for the main run loop",
              captureSeconds / Double(captureCount) * 1000, stats.totalMs, stats.medianRate ?? 0, stats.dropped, stats.waitMs)
    }

    /// Feeds the touches of an event the app received to the recording, as
    /// rrweb touch events. Call it on the main thread for every event
    /// `UIApplication.sendEvent` or `UIWindow.sendEvent` sees.
    func handle(_ event: UIEvent) {
        guard event.type == .touches, let touches = event.allTouches, isRunning else { return }
        tw_mark_screen_changed()
        for touch in touches {
            if let window = touch.window {
                // The keyboard is a neutral box: where its keys are pressed
                // is not recorded either.
                if ClassInfo.of(window).isKeyboardWindow { continue }
                // Nor is a touch in a window the frames do not show (another
                // scene's, beside this one on an iPad): it would be drawn
                // over the recorded one, where nothing was touched.
                if !shows(window) { continue }
            }
            let point = position(of: touch)
            let x = Double(point.x), y = Double(point.y)
            let pointer = ObjectIdentifier(touch).hashValue
            var isTouch = true
            if #available(iOS 13.4, *) { isTouch = touch.type != .indirectPointer }
            switch touch.phase {
            case .began:
                touchStarts[pointer] = (x, y, now())
                pointerDown(pointer: pointer, x: x, y: y, touch: isTouch)
            case .moved:
                pointerMove(pointer: pointer, x: x, y: y, touch: isTouch)
            case .ended:
                var tap = false
                if let start = touchStarts.removeValue(forKey: pointer) {
                    tap = TapGesture.isTap(dx: x - start.x, dy: y - start.y, durationMs: now() - start.ms)
                }
                pointerUp(pointer: pointer, x: x, y: y, touch: isTouch, tap: tap)
            case .cancelled:
                touchStarts.removeValue(forKey: pointer)
                pointerCancel(pointer: pointer, x: x, y: y, touch: isTouch)
            default:
                break
            }
        }
    }

    /// Whether the frames show `window`: one of those the last read walked,
    /// or one that is on screen since (an alert's). While no window is
    /// recorded there is none to tell a touch from.
    private func shows(_ window: UIWindow) -> Bool {
        if readWindows.contains(where: { $0.window === window }) { return true }
        let current = windows?() ?? WireframeRoots.visibleWindows()
        return current.isEmpty || current.contains { $0 === window }
    }

    /// Where a touch is, in points of the screen the frames show.
    func position(of touch: UITouch) -> CGPoint {
        if let window = capture?.screenWindow {
            return touch.location(in: window)
        }
        return touch.location(in: nil)
    }
    #endif
}

struct WireframePointer {
    enum Kind { case down, move, up, tap, cancel }
    var kind: Kind
    var x: Double
    var y: Double
    var timestampMs: Int64
    var touch: Bool
}
