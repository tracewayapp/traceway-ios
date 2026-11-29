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
        let clip = try XCTUnwrap(recorder.captureRecording(clipId: "order", sinceMs: started, untilMs: nil))
        // Time order and every mutation applying to the page as it is.
        let mirror = replay(clip.events)
        XCTAssertTrue(mirror.screen.texts().contains("step 19"))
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
        XCTAssertTrue(spin(upTo: 3) { !processed.isEmpty }, "a paced capture followed the change")
        XCTAssertFalse(readOffMain, "the screen is read on the main thread")
        XCTAssertEqual(processed.first, false, "the frame is kept on the capture queue")
        // One read at the start, then one per paced capture (one may be under way).
        XCTAssertGreaterThanOrEqual(reads, 1 + processed.count)
        XCTAssertLessThanOrEqual(reads, 2 + processed.count)
        let clip = try XCTUnwrap(recorder.captureRecording(clipId: "after", sinceMs: started, untilMs: nil))
        XCTAssertTrue(JSON.array(clip.events).encoded().contains("\"after\""))
        XCTAssertGreaterThan(recorder.captureStats?.captures ?? 0, 0)
    }
}
#endif
