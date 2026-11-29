import XCTest
@testable import Traceway

/// The main thread's time bank when one read takes more than the budget of
/// a second (a very large screen, a slow device): the overdraw is carried,
/// so the reads still use at most 100 ms of main thread per second.
final class TimeBankOverdrawTests: XCTestCase {
    func testAReadLongerThanTheBudgetIsPaidBackBeforeTheNextCapture() {
        let pacer = CapturePacer(fps: 5)
        XCTAssertEqual(pacer.tick(nowMs: 0, dirty: true), .capture)
        // 300 ms: the budget of three seconds.
        pacer.finished(readAtMs: 0, mainMs: 300, totalMs: 305)
        var now: Int64 = 400
        while now < 3000 {
            XCTAssertEqual(pacer.tick(nowMs: now, dirty: true), .bank, "at \(now) ms")
            now += 200
        }
        XCTAssertEqual(pacer.tick(nowMs: 3000, dirty: true), .capture)
    }

    func testASettleWaitsForAnOverdrawToo() {
        let pacer = CapturePacer(fps: 5)
        XCTAssertEqual(pacer.tick(nowMs: 0, dirty: true), .capture)
        pacer.finished(readAtMs: 0, mainMs: 300, totalMs: 305)
        pacer.settle()
        XCTAssertEqual(pacer.tick(nowMs: 1000, dirty: false), .bank)
        XCTAssertEqual(pacer.tick(nowMs: 2000, dirty: false), .bank)
        XCTAssertEqual(pacer.tick(nowMs: 3000, dirty: false), .capture)
    }

    /// Reads of 300 ms, whenever the pacer allows one, for a minute: what
    /// they take of the main thread stays at 100 ms a second, plus the read
    /// under way.
    func testSlowReadsKeepToAHundredMillisecondsASecond() {
        let pacer = CapturePacer(fps: 5)
        var spent = 0.0
        var now: Int64 = 0
        while now < 60_000 {
            if pacer.tick(nowMs: now, dirty: true) == .capture {
                pacer.finished(readAtMs: now, mainMs: 300, totalMs: 305)
                spent += 300
            }
            now += 50
        }
        XCTAssertLessThanOrEqual(spent, 60 * CapturePacer.mainBudgetMs + 300)
    }

    func testTheBankCarriesWhatAReadOverdrew() {
        let bank = MainThreadBank()
        bank.add(atMs: 0, ms: 300)
        XCTAssertGreaterThanOrEqual(bank.spent(nowMs: 999), CapturePacer.mainBudgetMs)
        XCTAssertGreaterThanOrEqual(bank.spent(nowMs: 1000), CapturePacer.mainBudgetMs)
        XCTAssertGreaterThanOrEqual(bank.spent(nowMs: 2999), CapturePacer.mainBudgetMs)
        XCTAssertEqual(bank.spent(nowMs: 3000), 0)
        // A read within the budget is forgotten a second later, as before.
        bank.add(atMs: 5000, ms: 40)
        XCTAssertEqual(bank.spent(nowMs: 5999), 40)
        XCTAssertEqual(bank.spent(nowMs: 6000), 0)
    }
}
