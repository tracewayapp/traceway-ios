#if canImport(UIKit)
import UIKit
import XCTest
@testable import Traceway

/// The capture's threads and its change marks (CAPTURE-RULES.md) on the
/// iOS Simulator: one main-thread read per capture, everything after it on
/// the capture queue, and Core Animation's changes marking the screen.
final class CaptureThreadsTests: XCTestCase {
    private func spin(upTo seconds: TimeInterval, until condition: () -> Bool) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    func testLayerChangesLayoutAndDrawingMarkTheScreenChanged() {
        ScreenChangeHooks.install()
        ScreenChangeHooks.install()
        let layer = CALayer()
        var before = ScreenChangeHooks.changes
        layer.setNeedsLayout()
        XCTAssertGreaterThan(ScreenChangeHooks.changes, before)
        before = ScreenChangeHooks.changes
        layer.setNeedsDisplay()
        XCTAssertGreaterThan(ScreenChangeHooks.changes, before)
        before = ScreenChangeHooks.changes
        layer.backgroundColor = UIColor.red.cgColor
        XCTAssertGreaterThan(ScreenChangeHooks.changes, before, "an animatable property looks up its action")
        // The action the layer has is still the one Core Animation gets.
        let fade = CABasicAnimation(keyPath: "opacity")
        layer.actions = ["opacity": fade]
        XCTAssertTrue((layer.action(forKey: "opacity") as AnyObject?) === fade)
        // A view's own layout still runs once.
        final class Counting: UIView {
            var layouts = 0
            override func layoutSubviews() {
                super.layoutSubviews()
                layouts += 1
            }
        }
        let view = Counting(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertEqual(view.layouts, 1)
    }

    /// The gallery's failure on the first pacing run: a frame kept on the
    /// capture queue after a later one `captureNow` kept at once.
    func testFramesStayInTheOrderTheyWereReadWhenCapturesInterleave() throws {
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow()
        }
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 5)
        let label = UILabel(frame: CGRect(x: 10, y: 40, width: 200, height: 30))
        window.addSubview(label)
        window.isHidden = false
        defer { window.isHidden = true }
        let recorder = WireframeRecorder(maxFrames: 500, fps: 5)
        recorder.windows = { [window] }
        let started = Clock.nowMs()
        recorder.start()
        defer { recorder.stop() }
        for step in 0..<20 {
            label.text = "step \(step)"
            _ = spin(upTo: 0.07) { false }
            recorder.captureNow()
        }
        // No run-loop pass from here on, so no paced capture can add the last
        // step again: the clip ends on what the recorder kept. It runs to a
        // minute from now, so the last frame is in it even when it was read in
        // the clip's own millisecond or the wall clock stepped back (`nil` ends
        // the clip at the wall clock's now and leaves later frames out).
        let clip = try XCTUnwrap(recorder.captureRecording(clipId: "order", sinceMs: started, untilMs: Clock.nowMs() + 60_000))
        // Time order and every mutation applying to the page as it is.
        let mirror = replay(clip.events)
        XCTAssertTrue(mirror.screen.texts().contains("step 19"), "the replay ends on the last frame read")
    }

    /// The field test's search-to-product step: a screen that appears is in
    /// the replay as soon as the main thread is free, even when the pace is
    /// down to one capture a second.
    func testAScreenThatAppearsIsCapturedSoonEvenAtTheSlowestPace() throws {
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow()
        }
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 5)
        let label = UILabel(frame: CGRect(x: 10, y: 40, width: 200, height: 30))
        label.text = "search"
        window.addSubview(label)
        window.isHidden = false
        defer { window.isHidden = true }
        let recorder = WireframeRecorder(maxFrames: 50, fps: 5)
        recorder.windows = { [window] }
        // The pace at its slowest, its last capture now: the next paced one
        // is a second away.
        let now = Clock.nowMs()
        for at in [now - 1200, now - 800, now] {
            XCTAssertEqual(recorder.pacer.tick(nowMs: at, dirty: true), .capture)
            recorder.pacer.finished(readAtMs: at, mainMs: 1, totalMs: 5000)
        }
        XCTAssertEqual(recorder.pacer.intervalMs, CapturePacer.maxIntervalMs)
        let started = Clock.nowMs()
        recorder.start()
        defer { recorder.stop() }
        XCTAssertTrue(spin(upTo: 2) { recorder.bufferedFrameCount >= 1 })
        _ = spin(upTo: 0.3) { false }
        // A new screen.
        label.text = "product"
        recorder.screenChanged()
        let shown = spin(upTo: 0.4) {
            let clip = recorder.captureRecording(clipId: "product", sinceMs: started, untilMs: nil)
            return clip.map { JSON.array($0.events).encoded().contains("\"product\"") } ?? false
        }
        XCTAssertTrue(shown, "captured within 0.4 s, not at the next paced capture a second after the last")
    }

    /// The replay turned off and on again (`ReplayController` stops and
    /// starts the same recorder) while a capture waited for the main thread:
    /// the recorder captures at its pace again, not only at its start.
    func testARecorderStoppedWhileACaptureWaitsForTheMainThreadCapturesAgainAfterItStarts() throws {
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow()
        }
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 5)
        let label = UILabel(frame: CGRect(x: 10, y: 40, width: 200, height: 30))
        label.text = "first"
        window.addSubview(label)
        window.isHidden = false
        defer { window.isHidden = true }
        let recorder = WireframeRecorder(maxFrames: 50, fps: 5)
        recorder.windows = { [window] }
        recorder.start()
        defer { recorder.stop() }
        XCTAssertTrue(spin(upTo: 2) { recorder.bufferedFrameCount >= 1 })
        // The screen changes while the main thread is busy past two ticks of
        // the capture clock: the capture they ask for waits for the main thread.
        label.text = "asked"
        Thread.sleep(forTimeInterval: 0.5)
        // The replay turns off before the main thread reads, and on again.
        recorder.stop()
        let started = Clock.nowMs()
        recorder.start()
        label.text = "after the restart"
        let shown = spin(upTo: 5) {
            let clip = recorder.captureRecording(clipId: "restart", sinceMs: started, untilMs: Clock.nowMs() + 60_000)
            return clip.map { JSON.array($0.events).encoded().contains("after the restart") } ?? false
        }
        XCTAssertTrue(shown, "a paced capture after the restart")
    }

    /// What `ReplayController` does when the replay is turned off and on:
    /// it stops and starts the recorder from its own queue, so the halves
    /// of both that belong to the main thread wait in its queue. A tick of
    /// the capture clock in between asks for a read, and the stop, when the
    /// main thread gets to it, drops that request: the pacer must not go on
    /// waiting for the read, finding every later tick busy.
    func testARecorderStoppedAndStartedOffTheMainThreadCapturesAtItsPaceAgain() throws {
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow()
        }
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 5)
        let label = UILabel(frame: CGRect(x: 10, y: 40, width: 200, height: 30))
        label.text = "first"
        window.addSubview(label)
        window.isHidden = false
        defer { window.isHidden = true }
        let recorder = WireframeRecorder(maxFrames: 50, fps: 5)
        recorder.windows = { [window] }
        var reads = 0
        recorder.onRead = { reads += 1 }
        recorder.start()
        defer { recorder.stop() }
        XCTAssertTrue(spin(upTo: 2) { recorder.bufferedFrameCount >= 1 })
        // Off and on from another thread while the main thread is busy
        // here: the stop and the start it owes the main thread are queued.
        let restarted = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            recorder.stop()
            recorder.start()
            restarted.signal()
        }
        XCTAssertEqual(restarted.wait(timeout: .now() + 10), .success)
        // The screen changes and the capture clock, still the one from
        // before the stop, asks for a read of it. The main thread has not
        // run its queue yet (the wait below sleeps, it runs no run loop).
        let asked = recorder.pacer.stats.captures
        label.text = "asked"
        XCTAssertTrue(eventually(timeout: 10) { recorder.pacer.stats.captures > asked }, "a tick asked for a read")
        // Now the main thread gets to its queue: the stop, which drops the
        // request, then the start, which reads the screen once.
        let readsBefore = reads
        XCTAssertTrue(spin(upTo: 10) { reads > readsBefore }, "the recorder started again")
        let started = Clock.nowMs()
        label.text = "after the restart"
        let shown = spin(upTo: 15) {
            let clip = recorder.captureRecording(clipId: "restart", sinceMs: started, untilMs: Clock.nowMs() + 60_000)
            return clip.map { JSON.array($0.events).encoded().contains("after the restart") } ?? false
        }
        XCTAssertTrue(shown, "a paced capture after the restart")
    }

    /// A picture is encoded off the main thread, and the frame that first
    /// shows it draws a placeholder. When the encode is done the screen is
    /// marked changed, so the next capture draws the picture: on a screen
    /// at rest nothing else asked for one, and the replay kept the
    /// placeholder until the next touch.
    @MainActor
    func testAPictureThatFinishedEncodingMarksTheScreenChanged() async throws {
        let images = WireframeImages()
        let size = CGSize(width: 40, height: 30)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        let picture = try XCTUnwrap(images.picture(image, displayed: size, nowMs: 0))
        XCTAssertNil(picture.css, "a placeholder for now")
        let before = ScreenChangeHooks.changes
        await withCheckedContinuation { (published: CheckedContinuation<Void, Never>) in
            images.afterEncodes { published.resume() }
        }
        XCTAssertNotNil(picture.css, "encoded")
        XCTAssertGreaterThan(ScreenChangeHooks.changes, before, "the capture after it draws the picture")
    }

    /// An animation added to a layer by hand (a shake, a pulse) changes
    /// what the layer shows though none of its properties changes.
    func testAnAnimationAddedToALayerMarksTheScreenChanged() {
        ScreenChangeHooks.install()
        let layer = CALayer()
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.4
        pulse.duration = 0.2
        let before = ScreenChangeHooks.changes
        layer.add(pulse, forKey: "pulse")
        XCTAssertGreaterThan(ScreenChangeHooks.changes, before)
        // The animation is the layer's as before.
        XCTAssertNotNil(layer.animation(forKey: "pulse"))
    }

    /// A known limit (README, "What a replay does not show"): Core
    /// Animation looks up no action for a property changed with actions
    /// disabled, so nothing tells the recorder; the change is in the replay
    /// with the next change it does hear of. Should this start to fail
    /// (the assertion inside holds), the limit is gone and the README's
    /// sentence with it.
    func testALayerChangedWithActionsDisabledIsNotHeardOf() {
        ScreenChangeHooks.install()
        let layer = CALayer()
        let before = ScreenChangeHooks.changes
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = UIColor.red.cgColor
        CATransaction.commit()
        XCTExpectFailure("no action is looked up for a change made with actions disabled") {
            XCTAssertGreaterThan(ScreenChangeHooks.changes, before)
        }
    }

    func testACaptureReadsOnTheMainThreadOnceAndKeepsTheFrameOffIt() throws {
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow()
        }
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 5)
        let label = UILabel(frame: CGRect(x: 10, y: 40, width: 200, height: 30))
        label.text = "before"
        window.addSubview(label)
        window.isHidden = false
        defer { window.isHidden = true }
        let recorder = WireframeRecorder(maxFrames: 50, fps: 5)
        recorder.windows = { [window] }
        var reads = 0
        var readOffMain = false
        var processed: [Bool] = []
        recorder.onRead = {
            if !Thread.isMainThread { readOffMain = true }
            reads += 1
        }
        recorder.onCaptureProcessed = { onMain in DispatchQueue.main.async { processed.append(onMain) } }
        let started = Clock.nowMs()
        recorder.start()
        defer { recorder.stop() }
        XCTAssertTrue(spin(upTo: 2) { recorder.bufferedFrameCount >= 1 })
        label.text = "after"
        // A paced capture keeps the change; on a slow runner it may take
        // seconds, so the wait is for that and not for a fixed time.
        func shows(_ text: String) -> Bool {
            let clip = recorder.captureRecording(clipId: "after", sinceMs: started, untilMs: Clock.nowMs() + 60_000)
            return clip.map { JSON.array($0.events).encoded().contains("\"\(text)\"") } ?? false
        }
        XCTAssertTrue(spin(upTo: 15) { shows("after") && !processed.isEmpty }, "a paced capture kept the change")
        XCTAssertFalse(readOffMain, "the screen is read on the main thread")
        XCTAssertEqual(processed.first, false, "the frame is kept on the capture queue")
        // One read at the start, then one per paced capture (one may be under way).
        XCTAssertGreaterThanOrEqual(reads, 1 + processed.count)
        XCTAssertLessThanOrEqual(reads, 2 + processed.count)
        XCTAssertTrue(shows("after"))
        XCTAssertGreaterThan(recorder.captureStats?.captures ?? 0, 0)
    }
}
#endif
