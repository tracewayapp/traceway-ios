import Foundation
import XCTest
@testable import Traceway

/// Stream mode on a screen at rest: when nothing was captured during a
/// segment's window (only the frame carried over from before), no segment
/// is uploaded, as the browser SDK sends nothing for an idle page. The
/// first segment after the gap opens with a full snapshot, so it plays
/// alone.
final class StillScreenStreamTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.still-screen")
    private let http = FakeHTTP()
    private var index = 0
    private var controllers: [ReplayController] = []

    override func tearDown() {
        for c in controllers { queue.sync { c.stop() } }
        controllers = []
        super.tearDown()
    }

    private func controller(_ clock: ManualClock) -> ReplayController {
        let c = ReplayController(
            transport: RecordingsTransport(url: URL(string: "https://h/api/recordings")!, token: "tok", transport: http),
            queue: queue,
            sessionId: { "s1" },
            nextSegmentIndex: {
                defer { self.index += 1 }
                return self.index
            },
            // The cuts below are made by hand, one per window.
            segmentMs: 600_000,
            now: clock.now
        )
        controllers.append(c)
        return c
    }

    private func recorder(_ clock: ManualClock) -> WireframeRecorder {
        let recorder = WireframeRecorder(maxFrames: 150, fps: 5, now: clock.now)
        #if canImport(UIKit)
        recorder.windows = { [] }
        #endif
        return recorder
    }

    private func screen(_ text: String) -> VNode {
        VNode(element: screenNodeId, tag: "div", attributes: ["id": "tw", "style": "width:390px;height:844px"],
              children: [VNode(element: 100, tag: "div", attributes: ["class": "t"],
                               children: [VNode(text: 101, text: text)])])
    }

    private func frame(_ text: String, _ clock: ManualClock) -> WireframeFrame {
        WireframeFrame(screen: screen(text), width: 390, height: 844, timestampMs: clock.now(), href: "/home")
    }

    /// The end of a segment window: the controller cuts what it has.
    private func cut(_ c: ReplayController) {
        queue.sync { c.cutSegmentForTesting() }
        XCTAssertTrue(completes { done in self.queue.async { c.drain(done) } })
    }

    private func uploaded() -> [[String: JSON]] { http.requests.flatMap(segments(of:)) }

    func testAStillScreenUploadsItsFirstSegmentOnly() throws {
        let clock = ManualClock()
        let recorder = recorder(clock)
        let c = controller(clock)
        queue.sync {
            c.attach(recorder)
            c.apply(.stream, maxAgeMs: 600_000)
        }
        // The recorder's first frame, as it starts.
        recorder.push(frame("Orders", clock))
        for window in 1...6 {
            clock.advance(10_000)
            cut(c)
            XCTAssertEqual(uploaded().count, 1, "after window \(window) of a screen at rest")
        }
        // The one segment shows the screen.
        let events = try XCTUnwrap(uploaded().first?["events"]?.array)
        XCTAssertEqual(events.prefix(2).map { $0["type"]?.int }, [4, 2])
        XCTAssertEqual(replay(events).byId[screenNodeId]?.texts(), ["Orders"])
    }

    func testAChangeAfterAStillScreenUploadsOneSegmentThatPlaysAlone() throws {
        let clock = ManualClock()
        let recorder = recorder(clock)
        let c = controller(clock)
        queue.sync {
            c.attach(recorder)
            c.apply(.stream, maxAgeMs: 600_000)
        }
        // The recorder's first frame, as it starts.
        recorder.push(frame("Orders", clock))
        for _ in 1...4 {
            clock.advance(10_000)
            cut(c)
        }
        let quietUntil = clock.now()
        clock.advance(4000)
        recorder.push(frame("Order 42", clock))
        clock.advance(6000)
        cut(c)
        let segments = uploaded()
        XCTAssertEqual(segments.count, 2, "the first segment, and the one with the change")
        XCTAssertEqual(segments.compactMap { $0["segmentIndex"]?.int }, [0, 1])
        let last = try XCTUnwrap(segments.last)
        // It covers its own window only, and opens with the screen as it
        // was when that window began.
        XCTAssertEqual(last["startedAt"]?.string, ISO8601.format(millis: quietUntil))
        let events = try XCTUnwrap(last["events"]?.array)
        XCTAssertEqual(events.prefix(2).map { $0["type"]?.int }, [4, 2])
        XCTAssertEqual(replay(Array(events.prefix(2))).byId[screenNodeId]?.texts(), ["Orders"])
        XCTAssertEqual(replay(events).byId[screenNodeId]?.texts(), ["Order 42"])
        // At rest again: nothing more.
        clock.advance(10_000)
        cut(c)
        XCTAssertEqual(uploaded().count, 2)
    }

    /// The app going to the background is something the replay has to show,
    /// also when nothing had changed since the last segment.
    func testLeavingAStillScreenUploadsTheSegmentThatShowsTheAppAway() throws {
        let clock = ManualClock()
        let recorder = recorder(clock)
        let c = controller(clock)
        queue.sync {
            c.attach(recorder)
            c.apply(.stream, maxAgeMs: 600_000)
        }
        // The recorder's first frame, as it starts.
        recorder.push(frame("Orders", clock))
        for _ in 1...2 {
            clock.advance(10_000)
            cut(c)
        }
        XCTAssertEqual(uploaded().count, 1)
        let quietUntil = clock.now()
        clock.advance(4000)
        queue.sync { c.onPaused() }
        XCTAssertTrue(completes { done in self.queue.async { c.drain(done) } })
        let segments = uploaded()
        XCTAssertEqual(segments.count, 2, "the first segment, and the one that ends with the app away")
        let last = try XCTUnwrap(segments.last)
        XCTAssertEqual(last["startedAt"]?.string, ISO8601.format(millis: quietUntil))
        let events = try XCTUnwrap(last["events"]?.array)
        // It opens with the screen the app was left on and ends away.
        XCTAssertEqual(replay(Array(events.prefix(2))).byId[screenNodeId]?.texts(), ["Orders"])
        XCTAssertEqual(replay(events).byId[screenNodeId]?.texts(), ["App in the background"])
        // Away, and told so once more (the recorder's own observer): nothing more.
        clock.advance(10_000)
        queue.sync { c.onPaused() }
        XCTAssertTrue(completes { done in self.queue.async { c.drain(done) } })
        XCTAssertEqual(uploaded().count, 2)
    }

    /// A touch that changes nothing on screen is still something the user
    /// did: its window is uploaded.
    func testATouchOnAStillScreenIsUploaded() {
        let clock = ManualClock()
        let recorder = recorder(clock)
        let c = controller(clock)
        queue.sync {
            c.attach(recorder)
            c.apply(.stream, maxAgeMs: 600_000)
        }
        // The recorder's first frame, as it starts.
        recorder.push(frame("Orders", clock))
        clock.advance(10_000)
        cut(c)
        clock.advance(10_000)
        cut(c)
        XCTAssertEqual(uploaded().count, 1)
        clock.advance(3000)
        recorder.pointerDown(pointer: 1, x: 10, y: 20, touch: true)
        recorder.pointerUp(pointer: 1, x: 10, y: 20, touch: true, tap: true)
        clock.advance(7000)
        cut(c)
        XCTAssertEqual(uploaded().count, 2)
    }

    /// Buffer mode is as it was: an error on a screen at rest still gets a
    /// clip of the frame carried over.
    func testAnErrorClipOfAStillScreenIsStillMade() {
        let clock = ManualClock()
        let recorder = recorder(clock)
        let c = controller(clock)
        queue.sync {
            c.attach(recorder)
            c.apply(.buffer, maxAgeMs: 600_000)
        }
        recorder.push(frame("Orders", clock))
        clock.advance(120_000)
        XCTAssertTrue(queue.sync { c.flush(lookbackMs: 30_000, exceptionId: "e1") })
        XCTAssertTrue(completes { done in self.queue.async { c.drain(done) } })
        XCTAssertEqual(uploaded().map { $0["exceptionId"]?.string }, ["e1"])
    }
}
