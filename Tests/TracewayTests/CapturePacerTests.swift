import XCTest
@testable import Traceway

/// The capture rules (CAPTURE-RULES.md) on a fake clock.
final class CapturePacerTests: XCTestCase {
    /// Ticks every `stepMs` from `from` for `durationMs`; each capture
    /// finishes at once with `mainMs` and `totalMs`. The capture starts.
    @discardableResult
    private func drive(_ pacer: CapturePacer, from: Int64 = 0, durationMs: Int64, stepMs: Int64 = 50,
                       dirty: Bool = true, mainMs: Double = 2, totalMs: Double = 3) -> [Int64] {
        var starts: [Int64] = []
        var now = from
        while now < from + durationMs {
            if pacer.tick(nowMs: now, dirty: dirty) == .capture {
                starts.append(now)
                pacer.finished(readAtMs: now, mainMs: mainMs, totalMs: totalMs)
            }
            now += stepMs
        }
        return starts
    }

    func testNeverMoreThanFiveCaptureStartsInAnySecond() {
        let pacer = CapturePacer(fps: 5)
        let starts = drive(pacer, durationMs: 10_000, stepMs: 10)
        XCTAssertEqual(starts.count, 50)
        for (i, start) in starts.enumerated() {
            XCTAssertLessThanOrEqual(starts[i...].prefix { $0 < start + 1000 }.count, 5, "the second from \(start) ms")
        }
        XCTAssertEqual(pacer.stats.medianRate, 5)
    }

    func testABusyCaptureDropsTicksInsteadOfQueueingThem() {
        let pacer = CapturePacer(fps: 5)
        XCTAssertEqual(pacer.tick(nowMs: 0, dirty: true), .capture)
        // The read waits for a busy main thread: the ticks meanwhile go.
        for now in stride(from: Int64(200), through: 1000, by: 200) {
            XCTAssertEqual(pacer.tick(nowMs: now, dirty: true), .busy)
        }
        pacer.finished(readAtMs: 1050, mainMs: 3, totalMs: 1060)
        XCTAssertEqual(pacer.stats.dropped, 5)
        // One capture follows, not the five that were dropped.
        XCTAssertEqual(pacer.tick(nowMs: 1100, dirty: true), .capture)
        pacer.finished(readAtMs: 1100, mainMs: 1, totalMs: 2)
        XCTAssertEqual(pacer.tick(nowMs: 1150, dirty: true), .wait)
        XCTAssertEqual(pacer.stats.captures, 2)
    }

    func testSlowCapturesLowerTheRateDownToOneASecondAndFastOnesRestoreIt() {
        let pacer = CapturePacer(fps: 5)
        var intervals: [Int64] = []
        var now: Int64 = 0
        for _ in 0..<6 {
            while pacer.tick(nowMs: now, dirty: true) != .capture { now += 10 }
            pacer.finished(readAtMs: now, mainMs: 3, totalMs: 1200)
            intervals.append(pacer.intervalMs)
        }
        XCTAssertEqual(intervals, [400, 800, 1000, 1000, 1000, 1000])
        // A main-thread read over 8 ms is falling behind as well.
        let reads = CapturePacer(fps: 5)
        XCTAssertEqual(reads.tick(nowMs: 0, dirty: true), .capture)
        reads.finished(readAtMs: 0, mainMs: 9, totalMs: 10)
        XCTAssertEqual(reads.intervalMs, 400)

        var restored: [Int64] = []
        while pacer.intervalMs > pacer.baseIntervalMs, restored.count < 20 {
            while pacer.tick(nowMs: now, dirty: true) != .capture { now += 10 }
            pacer.finished(readAtMs: now, mainMs: 1, totalMs: 2)
            restored.append(pacer.intervalMs)
        }
        XCTAssertEqual(restored.last, 200)
        XCTAssertGreaterThan(restored.count, 2, "step by step, not at once")
        XCTAssertEqual(restored, restored.sorted(by: >))
    }

    func testNothingIsCapturedWhileTheScreenIsClean() {
        let pacer = CapturePacer(fps: 5)
        XCTAssertTrue(drive(pacer, durationMs: 5000, dirty: false).isEmpty)
        XCTAssertEqual(pacer.stats.captures, 0)
        XCTAssertEqual(pacer.stats.dropped, 0)
        XCTAssertEqual(pacer.stats.clean, 100)
        // The first change is captured at the next tick.
        XCTAssertEqual(pacer.tick(nowMs: 5000, dirty: true), .capture)
    }

    func testTheMainThreadReadsUseAtMostAHundredMillisecondsOfAnySecond() {
        let pacer = CapturePacer(fps: 5)
        XCTAssertEqual(pacer.tick(nowMs: 0, dirty: true), .capture)
        // A 120 ms read: the bank is spent for the rest of that second.
        pacer.finished(readAtMs: 0, mainMs: 120, totalMs: 125)
        var now: Int64 = 400
        while now < 1000 {
            XCTAssertEqual(pacer.tick(nowMs: now, dirty: true), .bank, "at \(now) ms")
            now += 100
        }
        XCTAssertEqual(pacer.tick(nowMs: 1000, dirty: true), .capture)
        XCTAssertEqual(pacer.stats.dropped, 6)
    }

    func testFpsIsHeldToFiveAndZeroOrLessIsTheDefault() {
        XCTAssertEqual(CapturePacer.clampedFps(15), 5)
        XCTAssertEqual(CapturePacer.clampedFps(0), 5)
        XCTAssertEqual(CapturePacer.clampedFps(-2), 5)
        XCTAssertEqual(CapturePacer.clampedFps(3), 3)
        XCTAssertEqual(CapturePacer(fps: 15).baseIntervalMs, 200)
        XCTAssertEqual(CapturePacer(fps: 2).baseIntervalMs, 500)
        XCTAssertEqual(drive(CapturePacer(fps: 2), durationMs: 2000).count, 4)
    }

    func testStatsAreTheSessionsAndAResetKeepsThePace() {
        let pacer = CapturePacer(fps: 5)
        drive(pacer, durationMs: 2000, totalMs: 450)
        let before = pacer.stats
        XCTAssertGreaterThan(before.captures, 0)
        XCTAssertEqual(before.totalMs, 450)
        pacer.reset()
        XCTAssertEqual(pacer.stats.captures, 0)
        XCTAssertNil(pacer.stats.medianRate)
        XCTAssertEqual(pacer.stats.intervalMs, before.intervalMs)
    }

    // MARK: - Amendments (CAPTURE-RULES.md, from the A/B runs)

    func testLongReadsAreOneStepDownAndNeverTheFloor() {
        // A CI Simulator reads in 9-11 ms: over 8 ms every time.
        let pacer = CapturePacer(fps: 5)
        let starts = drive(pacer, durationMs: 10_000, stepMs: 10, mainMs: 10, totalMs: 12)
        XCTAssertEqual(pacer.intervalMs, 400)
        XCTAssertEqual(starts.count, 25)
        XCTAssertEqual(pacer.stats.medianRate, 2.5)
        // From the floor (a capture that ran into the next tick), long reads
        // that keep up bring the rate back to that step, not further down.
        let behind = CapturePacer(fps: 5)
        var now: Int64 = 0
        for _ in 0..<4 {
            while behind.tick(nowMs: now, dirty: true) != .capture { now += 10 }
            behind.finished(readAtMs: now, mainMs: 3, totalMs: 1200)
        }
        XCTAssertEqual(behind.intervalMs, 1000)
        for _ in 0..<12 {
            while behind.tick(nowMs: now, dirty: true) != .capture { now += 10 }
            behind.finished(readAtMs: now, mainMs: 10, totalMs: 12)
        }
        XCTAssertEqual(behind.intervalMs, 400)
    }

    func testATypingPauseGetsACaptureAtTheNextTickWhateverTheInterval() {
        let pacer = CapturePacer(fps: 5)
        XCTAssertEqual(pacer.tick(nowMs: 0, dirty: true), .capture)
        pacer.finished(readAtMs: 0, mainMs: 3, totalMs: 1200)
        XCTAssertEqual(pacer.intervalMs, 400)
        // Keys typed at 100 and 150 ms; the screen marks nothing else.
        pacer.typed(atMs: 100)
        pacer.typed(atMs: 150)
        XCTAssertEqual(pacer.tick(nowMs: 200, dirty: false), .wait)
        XCTAssertEqual(pacer.tick(nowMs: 400, dirty: false), .clean, "not yet 300 ms after the last key")
        XCTAssertEqual(pacer.tick(nowMs: 450, dirty: false), .capture, "the pause: what was typed")
        pacer.finished(readAtMs: 450, mainMs: 3, totalMs: 4)
        // Once per pause.
        XCTAssertEqual(pacer.tick(nowMs: 650, dirty: false), .wait)
        XCTAssertEqual(pacer.tick(nowMs: 1000, dirty: false), .clean)
    }

    func testASettleWaitsForTheTimeBankAndIsNeverQueued() {
        let pacer = CapturePacer(fps: 5)
        XCTAssertEqual(pacer.tick(nowMs: 0, dirty: true), .capture)
        pacer.settle()
        // Under way: the tick is dropped, the settle waits.
        XCTAssertEqual(pacer.tick(nowMs: 200, dirty: false), .busy)
        pacer.finished(readAtMs: 0, mainMs: 120, totalMs: 150)
        // The read spent the bank: the settle waits for it.
        XCTAssertEqual(pacer.tick(nowMs: 400, dirty: false), .bank)
        XCTAssertEqual(pacer.tick(nowMs: 1000, dirty: false), .capture)
        pacer.finished(readAtMs: 1000, mainMs: 2, totalMs: 3)
        XCTAssertEqual(pacer.tick(nowMs: 1400, dirty: false), .clean, "one capture per settle")
    }

    func testASettleKeepsTheCapOfFiveASecond() {
        let pacer = CapturePacer(fps: 5)
        XCTAssertEqual(pacer.tick(nowMs: 0, dirty: true), .capture)
        pacer.finished(readAtMs: 0, mainMs: 3, totalMs: 1200)
        XCTAssertEqual(pacer.intervalMs, 400)
        // A screen appeared at once: its capture comes whatever the
        // interval, but not within 200 ms of the last one.
        pacer.settle()
        XCTAssertEqual(pacer.tick(nowMs: 120, dirty: true), .wait)
        XCTAssertEqual(pacer.tick(nowMs: 200, dirty: true), .capture)
    }

    func testTheWaitForTheMainRunLoopIsReportedApartFromTheCapturesOwnWork() {
        let pacer = CapturePacer(fps: 5)
        XCTAssertEqual(pacer.tick(nowMs: 0, dirty: true), .capture)
        // Read 300 ms after the tick, 6 ms on the main thread, kept 4 ms later.
        pacer.finished(readAtMs: 300, mainMs: 6, totalMs: 310)
        XCTAssertEqual(pacer.stats.waitMs, 300)
        XCTAssertEqual(pacer.stats.totalMs, 10)
        XCTAssertEqual(pacer.intervalMs, 200, "kept up")
        // Its own work behind is still behind.
        XCTAssertEqual(pacer.tick(nowMs: 400, dirty: true), .capture)
        pacer.finished(readAtMs: 400, mainMs: 6, totalMs: 260)
        XCTAssertEqual(pacer.intervalMs, 400)
    }

    func testACaptureAbandonedWhenTheRecorderStopsIsNoLongerUnderWay() {
        let pacer = CapturePacer(fps: 5)
        XCTAssertEqual(pacer.tick(nowMs: 0, dirty: true), .capture)
        XCTAssertEqual(pacer.tick(nowMs: 200, dirty: true), .busy, "its read has not come")
        pacer.abandon()
        XCTAssertEqual(pacer.tick(nowMs: 400, dirty: true), .capture)
        // A read that was under way when the recorder stopped still finishes.
        pacer.finished(readAtMs: 400, mainMs: 3, totalMs: 4)
        XCTAssertEqual(pacer.stats.captures, 2)
        XCTAssertEqual(pacer.tick(nowMs: 600, dirty: true), .capture)
    }

    func testTheRecordersOfAProcessShareTheMainThreadsTimeBank() {
        let bank = MainThreadBank()
        let first = CapturePacer(fps: 5, bank: bank)
        let second = CapturePacer(fps: 5, bank: bank)
        XCTAssertEqual(first.tick(nowMs: 0, dirty: true), .capture)
        first.finished(readAtMs: 0, mainMs: 110, totalMs: 120)
        // The other recorder reads the same main thread: its tick waits too.
        XCTAssertEqual(second.tick(nowMs: 200, dirty: true), .bank)
        XCTAssertEqual(second.tick(nowMs: 1000, dirty: true), .capture)
        // A pacer of its own keeps its own bank.
        XCTAssertEqual(CapturePacer(fps: 5).tick(nowMs: 200, dirty: true), .capture)
    }
}
