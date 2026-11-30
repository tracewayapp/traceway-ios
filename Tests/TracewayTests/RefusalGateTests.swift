import Foundation
import XCTest
@testable import Traceway

/// The pause after a server refused the token or the address, on a clock
/// the tests move. What each sender does with it is in
/// `RefusalBackoffTests.swift`.
final class RefusalGateTests: XCTestCase {
    private var lines: Locked<[String]>!

    override func setUp() {
        super.setUp()
        Log.resetForTesting()
        let lines = Locked<[String]>([])
        self.lines = lines
        Log.sink = { line in lines.withValue { $0.append(line) } }
    }

    override func tearDown() {
        Log.sink = nil
        Log.debugEnabled = false
        Log.resetForTesting()
        super.tearDown()
    }

    private func gate(_ clock: ManualClock) -> RefusalGate {
        RefusalGate(endpoint: "https://traceway.test/api/otel/v1/logs", now: clock.now)
    }

    /// How long the gate stays paused from now, in minutes, checked a
    /// millisecond before and at the end; the clock is left at the end.
    private func pauseMinutes(_ gate: RefusalGate, _ clock: ManualClock) -> Int64 {
        var minutes: Int64 = 0
        while gate.paused, minutes < 100 {
            clock.advance(59_999)
            XCTAssertTrue(gate.paused)
            clock.advance(1)
            minutes += 1
        }
        return minutes
    }

    func testNothingIsPausedBeforeARefusal() {
        let clock = ManualClock()
        let gate = gate(clock)
        XCTAssertFalse(gate.paused)
        for status in [0, 200, 400, 408, 413, 422, 429, 500, 503] {
            XCTAssertFalse(gate.answered(status), "HTTP \(status)")
            XCTAssertFalse(gate.paused, "HTTP \(status)")
        }
        // Also on a clock that starts at nothing, as the time since boot does.
        XCTAssertFalse(RefusalGate(endpoint: "x", now: { 0 }).paused)
    }

    func testThePauseIsAMinuteThenDoublesTo30Minutes() {
        for status in [401, 403, 404] {
            let clock = ManualClock()
            let gate = gate(clock)
            var pauses: [Int64] = []
            for _ in 0..<9 {
                XCTAssertTrue(gate.answered(status))
                pauses.append(pauseMinutes(gate, clock))
            }
            XCTAssertEqual(pauses, [1, 2, 4, 8, 16, 30, 30, 30, 30], "HTTP \(status)")
        }
    }

    func testA2xxEndsTheBackoffAndThePause() {
        let clock = ManualClock()
        let gate = gate(clock)
        for _ in 0..<3 {
            gate.answered(401)
            _ = pauseMinutes(gate, clock)
        }
        gate.answered(204)
        gate.answered(403)
        XCTAssertEqual(pauseMinutes(gate, clock), 1)
        // A 2xx to a request that left before the refusal: the server takes
        // them, nothing waits.
        gate.answered(401)
        XCTAssertTrue(gate.paused)
        gate.answered(200)
        XCTAssertFalse(gate.paused)
    }

    func testNoAnswerA429AndA5xxLeaveTheBackoffWhereItWas() {
        let clock = ManualClock()
        let gate = gate(clock)
        gate.answered(401)
        XCTAssertEqual(pauseMinutes(gate, clock), 1)
        for status in [0, 429, 500, 503, 400] {
            gate.answered(status)
            XCTAssertFalse(gate.paused, "HTTP \(status)")
        }
        gate.answered(401)
        XCTAssertEqual(pauseMinutes(gate, clock), 2)
        // During a pause they do not end it either.
        gate.answered(401)
        gate.answered(503)
        gate.answered(0)
        XCTAssertEqual(pauseMinutes(gate, clock), 4)
    }

    /// Two requests left before either was answered, and both are refused:
    /// that is one refusal of the endpoint, not two in a row.
    func testARefusalDuringThePauseDoesNotLengthenIt() {
        let clock = ManualClock()
        let gate = gate(clock)
        gate.answered(401)
        clock.advance(10_000)
        XCTAssertTrue(gate.answered(401))
        clock.advance(50_000)
        XCTAssertFalse(gate.paused)
        gate.answered(401)
        XCTAssertEqual(pauseMinutes(gate, clock), 2)
    }

    func testAClockSetBackDoesNotMakeThePauseLongerThan30Minutes() {
        let clock = ManualClock()
        let gate = gate(clock)
        gate.answered(401)
        // The user sets the date back a day: by the clock, the pause would
        // end a day and a minute from now.
        clock.advance(-86_400_000)
        XCTAssertFalse(gate.paused)
        // The next refusal pauses from the clock as it is now.
        gate.answered(401)
        XCTAssertEqual(pauseMinutes(gate, clock), 2)
        // Set back by less than the longest pause, it is a pause still.
        gate.answered(401)
        clock.advance(-20 * 60_000)
        XCTAssertEqual(pauseMinutes(gate, clock), 24)
    }

    func testClocksAtTheEndsOfTheirRangeDoNotTrap() {
        let time = Locked<Int64>(.max - 10)
        let gate = RefusalGate(endpoint: "x", now: { time.value })
        gate.answered(401)
        _ = gate.paused
        time.value = .min
        XCTAssertFalse(gate.paused, "a pause of nearly the clock's whole range is over")
        gate.answered(401)
        XCTAssertTrue(gate.paused)
        time.value = .max
        XCTAssertFalse(gate.paused)
    }

    func testTheLogNamesTheEndpointWithoutWhatMayCarryAKey() throws {
        let url = try XCTUnwrap(URL(string: "https://user:secret@collector.test:4318/v1/logs?api_key=secret#x"))
        XCTAssertEqual(RefusalGate.name(url), "https://collector.test:4318/v1/logs")
        let plain = try XCTUnwrap(URL(string: "https://traceway.test/api/otel/v1/logs"))
        XCTAssertEqual(RefusalGate.name(plain), "https://traceway.test/api/otel/v1/logs")
    }

    func testTheRefusalIsSaidOnceWithDebug() {
        func said() -> [String] { lines.value.filter { $0.contains("answered 401") } }
        let clock = ManualClock()
        let quiet = gate(clock)
        quiet.answered(401)
        XCTAssertEqual(said(), [], "without debug nothing is said")
        Log.debugEnabled = true
        let gate = gate(clock)
        for _ in 0..<4 {
            gate.answered(401)
            _ = pauseMinutes(gate, clock)
        }
        XCTAssertEqual(said(), [
            "[Traceway] https://traceway.test/api/otel/v1/logs answered 401: the token or the address is refused. "
                + "Uploads to it pause, for a minute at first and up to 30 minutes while it keeps refusing.",
        ])
    }
}
