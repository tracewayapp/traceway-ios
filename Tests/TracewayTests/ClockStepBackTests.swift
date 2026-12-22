import Foundation
import XCTest
@testable import Traceway

/// The wall clock set back while the app lives (by the user, or by a time
/// sync): the capture goes on. Its pace, the frames it keeps and the clips
/// cut of them must not wait until the clock has caught up with where it
/// was. On the clocks the pacer, the recorder and the controller are given.
final class ClockStepBackTests: XCTestCase {
    private func screen(_ text: String) -> VNode {
        VNode(element: screenNodeId, tag: "div", attributes: ["id": "tw", "style": "width:390px;height:844px"],
              children: [VNode(element: 100, tag: "div", attributes: ["class": "t"],
                               children: [VNode(text: 101, text: text)])])
    }

    private func recorder(_ clock: ManualClock) -> WireframeRecorder {
        let recorder = WireframeRecorder(maxFrames: 50, fps: 5, now: clock.now)
        #if canImport(UIKit)
        recorder.windows = { [] }
        #endif
        return recorder
    }

    private func frame(_ text: String, _ clock: ManualClock) -> WireframeFrame {
        WireframeFrame(screen: screen(text), width: 390, height: 844, timestampMs: clock.now(), href: "/home")
    }

    /// Ten minutes back: the next tick of a changed screen captures.
    func testThePacerCapturesAtTheNextTickAfterTheClockWasSetBack() {
        let pacer = CapturePacer(fps: 5)
        XCTAssertEqual(pacer.tick(nowMs: 700_000, dirty: true), .capture)
        pacer.finished(readAtMs: 700_000, mainMs: 2, totalMs: 3)
        XCTAssertEqual(pacer.tick(nowMs: 100_000, dirty: true), .capture, "not a wait of ten minutes")
        pacer.finished(readAtMs: 100_000, mainMs: 2, totalMs: 3)
        // And the pace is kept from there on.
        XCTAssertEqual(pacer.tick(nowMs: 100_100, dirty: true), .wait)
        XCTAssertEqual(pacer.tick(nowMs: 100_200, dirty: true), .capture)
        pacer.finished(readAtMs: 100_200, mainMs: 2, totalMs: 3)
        XCTAssertEqual(pacer.stats.medianRate, 5, "the step is not a gap between captures")
    }

    /// A settle capture and the pause after typing do not wait for the
    /// clock either.
    func testSettleAndTypingDoNotWaitForTheClockToCatchUp() {
        let pacer = CapturePacer(fps: 1)
        XCTAssertEqual(pacer.tick(nowMs: 700_000, dirty: true), .capture)
        pacer.finished(readAtMs: 700_000, mainMs: 2, totalMs: 3)
        pacer.settle()
        XCTAssertEqual(pacer.tick(nowMs: 100_000, dirty: false), .capture, "the settle capture")
        pacer.finished(readAtMs: 100_000, mainMs: 2, totalMs: 3)
        // A key typed just before the clock went back.
        pacer.typed(atMs: 100_100)
        XCTAssertEqual(pacer.tick(nowMs: 50_000, dirty: false), .capture, "the capture after typing paused")
    }

    /// The frames read after the step are kept, and a clip of the time
    /// after it shows them.
    func testTheRecorderKeepsFramesReadAfterTheClockWasSetBack() throws {
        let clock = ManualClock()
        let r = recorder(clock)
        r.start()
        defer { r.stop() }
        XCTAssertTrue(r.push(frame("Orders", clock)))
        clock.advance(-600_000)
        let since = clock.now()
        XCTAssertTrue(r.push(frame("Checkout", clock)), "not dropped until the clock has caught up")
        clock.advance(200)
        XCTAssertTrue(r.push(frame("Receipt", clock)))
        clock.advance(200)
        XCTAssertTrue(r.hasActivity(sinceMs: since, untilMs: clock.now()))
        let clip = try XCTUnwrap(r.captureRecording(clipId: "c", sinceMs: since, untilMs: clock.now()))
        let text = JSON.array(clip.events).encoded()
        XCTAssertTrue(text.contains("Checkout"))
        XCTAssertTrue(text.contains("Receipt"))
        XCTAssertFalse(text.contains("Orders"), "what was read before the step is not replayed after it")
        let times = clip.events.compactMap { $0["timestamp"]?.number }
        XCTAssertEqual(times, times.sorted(), "the clip's events are in the order of their times")
    }

    /// A frame read a moment before the last one kept is still stale: the
    /// capture queue was behind, the clock did not go back.
    func testAFrameAMomentOlderThanTheLastIsStillStale() {
        let clock = ManualClock()
        let r = recorder(clock)
        r.start()
        defer { r.stop() }
        let earlier = clock.now()
        clock.advance(2000)
        XCTAssertTrue(r.push(frame("later", clock)))
        XCTAssertFalse(r.push(WireframeFrame(screen: screen("earlier"), width: 390, height: 844,
                                             timestampMs: earlier, href: "/home")))
        XCTAssertEqual(r.bufferedFrameCount, 1)
    }

    /// Touches after the step are recorded, moves included, in order.
    func testTouchesAfterTheClockWasSetBackAreRecorded() throws {
        let clock = ManualClock()
        let r = recorder(clock)
        r.start()
        defer { r.stop() }
        XCTAssertTrue(r.push(frame("before", clock)))
        r.pointerDown(pointer: 1, x: 1, y: 1, touch: true)
        r.pointerMove(pointer: 1, x: 2, y: 2, touch: true)
        clock.advance(-600_000)
        let since = clock.now()
        XCTAssertTrue(r.push(frame("after the step", clock)))
        r.pointerMove(pointer: 1, x: 30, y: 30, touch: true)
        clock.advance(100)
        r.pointerMove(pointer: 1, x: 40, y: 40, touch: true)
        clock.advance(100)
        let clip = try XCTUnwrap(r.captureRecording(clipId: "c", sinceMs: since, untilMs: clock.now()))
        let moves = clip.events.filter { $0["data"]?["source"]?.int == 6 }
            .compactMap { $0["data"]?["positions"]?.array?.first?["x"]?.int }
        XCTAssertEqual(moves, [30, 40], "the moves are not thinned against a time still to come")
    }

    /// The manual clock controls the clip windows. On a busy Simulator the
    /// utility queue can take longer than the HTTP wait just to start work.
    /// Join the encoder off the client queue before waiting for the upload.
    private func drain(_ controller: ReplayController, on queue: DispatchQueue) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.sync { controller.drain { done.signal() } }
        controller.waitForEncodesForTesting()
        queue.sync {} // Hand the assembled clips to the transport.
        return eventually {
            _ = controller.transport.pending // Give the upload queue a turn as well.
            return done.wait(timeout: .now()) == .success
        }
    }

    /// Check the uploaded window as well as what the recorder was asked for.
    private func checkUploads(_ http: FakeHTTP, since: Int64, until: Int64,
                              file: StaticString = #filePath, line: UInt = #line) {
        let uploads = http.requests.flatMap(segments(of:))
        XCTAssertEqual(uploads.count, 2, file: file, line: line)
        XCTAssertEqual(uploads.last?["startedAt"]?.string, ISO8601.format(millis: since), file: file, line: line)
        XCTAssertEqual(uploads.last?["endedAt"]?.string, ISO8601.format(millis: until), file: file, line: line)
    }

    /// Buffer mode: a capture's flush after the step uploads its window,
    /// though the session's last flush was, by the clock, later.
    func testACaptureFlushAfterTheClockWasSetBackUploadsItsWindow() {
        let clock = ManualClock()
        let queue = DispatchQueue(label: "test.clock-step")
        let http = FakeHTTP()
        var index = 0
        let c = ReplayController(
            transport: RecordingsTransport(url: URL(string: "https://h/api/recordings")!, token: "tok", transport: http),
            queue: queue,
            sessionId: { "s1" },
            nextSegmentIndex: {
                defer { index += 1 }
                return index
            },
            now: clock.now
        )
        defer { queue.sync { c.stop() } }
        let source = ClipSource()
        queue.sync {
            c.attach(source)
            c.apply(.buffer, maxAgeMs: 600_000)
        }
        XCTAssertTrue(queue.sync { c.flush(lookbackMs: 30_000, exceptionId: nil) })
        clock.advance(-600_000)
        clock.advance(5000)
        XCTAssertTrue(queue.sync { c.flush(lookbackMs: 30_000, exceptionId: nil) },
                      "not refused until the clock has caught up")
        XCTAssertTrue(drain(c, on: queue))
        XCTAssertEqual(source.captures.count, 2)
        XCTAssertEqual(source.captures.last?.until, clock.now())
        XCTAssertEqual(source.captures.last?.since, clock.now() - 30_000)
        checkUploads(http, since: clock.now() - 30_000, until: clock.now())
    }

    /// Stream mode: the first cut after the step uploads nothing of a
    /// window that is, by the clock, still to come, and the next one
    /// uploads what was recorded since. (It did before, too: here so that
    /// it stays so.)
    func testAStreamGoesOnAfterTheClockWasSetBack() {
        let clock = ManualClock()
        let queue = DispatchQueue(label: "test.clock-step")
        let http = FakeHTTP()
        var index = 0
        let c = ReplayController(
            transport: RecordingsTransport(url: URL(string: "https://h/api/recordings")!, token: "tok", transport: http),
            queue: queue,
            sessionId: { "s1" },
            nextSegmentIndex: {
                defer { index += 1 }
                return index
            },
            segmentMs: 600_000,
            now: clock.now
        )
        defer { queue.sync { c.stop() } }
        let source = ClipSource()
        queue.sync {
            c.attach(source)
            c.apply(.stream, maxAgeMs: 600_000)
        }
        // The end of a segment window, and its clip assembled: a timed cut
        // waits for the clip before it.
        func cut() {
            queue.sync { c.cutSegmentForTesting() }
            XCTAssertTrue(drain(c, on: queue))
        }
        clock.advance(8000)
        cut()
        clock.advance(-600_000)
        let stepped = clock.now()
        cut()
        XCTAssertEqual(source.captures.count, 1, "nothing of a window that is still to come")
        clock.advance(8000)
        cut()
        XCTAssertEqual(source.captures.count, 2)
        XCTAssertEqual(source.captures.last?.since, stepped)
        XCTAssertEqual(source.captures.last?.until, stepped + 8000)
        checkUploads(http, since: stepped, until: stepped + 8000)
    }
}
