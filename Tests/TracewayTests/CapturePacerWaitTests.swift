import XCTest
@testable import Traceway

/// A navigation keeps the main thread busy: the capture asked for waits for
/// the main run loop, and that wait is not the capture being slow. Written
/// against the pacer's API as it was at 239faa5, so it also runs against
/// that pacer (CI/red-on-239faa5.txt).
final class CapturePacerWaitTests: XCTestCase {
    /// The recorder on a fake clock: the capture clock ticks every 200 ms;
    /// a capture asked for reads when the main run loop is about to wait
    /// (6 ms on the main thread), and the capture queue keeps the frame
    /// 2 ms later. The screen changes all along.
    private struct Recorder {
        let pacer = CapturePacer(fps: 5)
        /// When the main run loop is about to wait while it is busy.
        let busyPassEnds: [Int64]
        let busyUntil: Int64
        var reads: [Int64] = []
        var intervals: [Int64] = []

        /// When a read asked for at `asked` happens.
        func readTime(asked: Int64) -> Int64 {
            guard asked < busyUntil else { return asked }
            return busyPassEnds.first { $0 >= asked } ?? busyUntil
        }

        mutating func run(untilMs: Int64) {
            var pending: (start: Int64, read: Int64)?
            var now: Int64 = 0
            while now <= untilMs {
                if let capture = pending, capture.read + 8 <= now {
                    reads.append(capture.read)
                    pacer.finished(readAtMs: capture.read, mainMs: 6, totalMs: Double(capture.read + 8 - capture.start))
                    intervals.append(pacer.intervalMs)
                    pending = nil
                }
                if now % 200 == 0, pacer.tick(nowMs: now, dirty: true) == .capture {
                    pending = (now, readTime(asked: now))
                }
                now += 1
            }
        }
    }

    func testANavigationThatKeepsTheMainThreadBusyGetsACaptureSoonAfterItAndKeepsTheRate() {
        // The navigation: from 1 s to 2.5 s the main thread works through
        // three run-loop passes of 500 ms; it waits only at their ends.
        var recorder = Recorder(busyPassEnds: [1500, 2000, 2500], busyUntil: 2500)
        recorder.run(untilMs: 4000)

        let afterIdle = recorder.reads.filter { $0 > 2500 }
        XCTAssertLessThanOrEqual(afterIdle.first ?? .max, 2800,
                                 "a capture within 300 ms after the main thread goes idle (reads: \(recorder.reads))")
        // Each read took 6 ms and each capture 8 ms of its own: the wait for
        // the run loop is not falling behind.
        XCTAssertEqual(recorder.intervals.max(), recorder.pacer.baseIntervalMs,
                       "the rate stays at 5 a second (intervals: \(recorder.intervals))")
        XCTAssertLessThan(recorder.intervals.max() ?? .max, CapturePacer.maxIntervalMs, "never the 1 s floor")
    }
}
