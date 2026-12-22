import Foundation
import XCTest
@testable import Traceway

final class SessionManagerTests: XCTestCase {
    private let clock = ManualClock(1_000_000)
    private let queue = DispatchQueue(label: "test.sessions")
    private var events: [String] = []

    private func manager(
        _ store: StateStore,
        inactivityMs: Int64 = SessionManager.defaultInactivityMs,
        maxDurationMs: Int64 = SessionManager.defaultMaxDurationMs
    ) -> SessionManager {
        SessionManager(
            store: store,
            queue: queue,
            inactivityMs: inactivityMs,
            maxDurationMs: maxDurationMs,
            now: clock.now,
            onStart: { session, resumed in self.events.append("\(resumed ? "resume" : "start"):\(session.id)") },
            onEnd: { session, endedAt in self.events.append("end:\(session.id)@\(endedAt)") },
            onStoredEnd: { session, endedAt in self.events.append("stored-end:\(session.id)@\(endedAt)") }
        )
    }

    func testWaitsForActivityAfterTimeoutEvenAcrossAnIdleHour() throws {
        let m = manager(StateStore(directory: nil))
        m.start()
        defer { m.stop() }
        let first = try XCTUnwrap(m.currentId)
        clock.advance(60_000)
        m.markActivity()
        let lastActivity = clock.now()
        clock.advance(SessionManager.defaultInactivityMs)
        m.check()
        for _ in 0..<120 {
            clock.advance(30_000)
            m.check()
        }
        XCTAssertNil(m.currentId)
        XCTAssertEqual(events, ["start:\(first)", "end:\(first)@\(lastActivity)"])
        m.markActivity()
        let next = try XCTUnwrap(m.currentId)
        XCTAssertNotEqual(next, first)
        XCTAssertEqual(events, ["start:\(first)", "end:\(first)@\(lastActivity)", "start:\(next)"])
    }

    func testEndsAtTheMaximumDurationEvenWithActivity() throws {
        let m = manager(StateStore(directory: nil))
        m.start()
        defer { m.stop() }
        let first = try XCTUnwrap(m.currentId)
        for _ in 0..<13 {
            clock.advance(5 * 60_000)
            m.markActivity()
        }
        XCTAssertNotEqual(m.currentId, first)
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(events[1], "end:\(first)@\(1_000_000 + SessionManager.defaultMaxDurationMs)")
        XCTAssertEqual(m.current?.startedAtMs, 1_000_000 + SessionManager.defaultMaxDurationMs)
    }

    func testLeavingAfterTheIdleTimeoutDoesNotReviveTheSession() throws {
        let store = StateStore(directory: nil)
        let m = manager(store)
        m.start()
        defer { m.stop() }
        let first = try XCTUnwrap(m.currentId)
        let last = clock.now()
        clock.advance(SessionManager.defaultInactivityMs + 1) // Before the next periodic check.
        m.paused()
        XCTAssertNil(m.currentId)
        XCTAssertNil(store.get("session"))
        XCTAssertEqual(events, ["start:\(first)", "end:\(first)@\(last)"])
        m.markActivity()
        XCTAssertNotEqual(m.currentId, first)
    }

    func testALateCheckStillEndsAnActiveSessionAtItsDurationLimit() throws {
        let m = manager(StateStore(directory: nil))
        m.start()
        defer { m.stop() }
        let first = try XCTUnwrap(m.currentId)
        let limit = clock.now() + SessionManager.defaultMaxDurationMs
        for _ in 0..<11 {
            clock.advance(5 * 60_000)
            m.markActivity()
        }
        clock.advance(5 * 60_000 + 20_000)
        m.markActivity()
        let next = try XCTUnwrap(m.currentId)
        XCTAssertEqual(events, ["start:\(first)", "end:\(first)@\(limit)", "start:\(next)"])
        XCTAssertEqual(m.current?.startedAtMs, clock.now())
    }

    func testASessionSavedAheadOfTheClockIsNotResumed() throws {
        let store = StateStore(directory: nil)
        let first = manager(store)
        first.start()
        let id = try XCTUnwrap(first.currentId)
        _ = first.nextSegmentIndex()
        first.stop()
        clock.advance(-600_000)
        let second = manager(store)
        second.start()
        defer { second.stop() }
        let next = try XCTUnwrap(second.currentId)
        XCTAssertNotEqual(next, id)
        XCTAssertEqual(second.nextSegmentIndex(), 0)
        XCTAssertEqual(events, ["start:\(id)", "start:\(next)"])
    }

    func testADamagedSegmentCounterCannotOverwriteASavedRecording() throws {
        let damaged: [JSON?] = [JSON(-1), JSON(0x100000000), .string("broken"), .number(1.5), nil]
        for index in damaged {
            let store = StateStore(directory: nil)
            var session: [String: JSON] = [
                "id": "earlier", "startedAtMs": JSON(clock.now() - 1000),
                "lastActivityMs": JSON(clock.now() - 100),
            ]
            session["segmentIndex"] = index
            store.set("session", .object(session))
            let m = manager(store)
            m.start()
            defer { m.stop() }
            let id = try XCTUnwrap(m.currentId)
            XCTAssertNotEqual(id, "earlier", "saved index \(String(describing: index))")
            XCTAssertEqual(m.nextSegmentIndex(), 0)
            XCTAssertEqual(events.last, "start:\(id)")
        }
    }

    func testARestartInsideTheInactivityWindowResumesTheSession() throws {
        let store = StateStore(directory: nil)
        let a = manager(store)
        a.start()
        let id = try XCTUnwrap(a.currentId)
        XCTAssertEqual(a.nextSegmentIndex(), 0)
        a.stop()
        XCTAssertNil(a.currentId)
        clock.advance(60_000)
        let b = manager(store)
        b.start()
        XCTAssertEqual(b.currentId, id)
        XCTAssertEqual(b.nextSegmentIndex(), 1)
        XCTAssertEqual(events.last, "resume:\(id)")
        b.stop()
        clock.advance(SessionManager.defaultInactivityMs)
        let c = manager(store)
        c.start()
        XCTAssertNotEqual(c.currentId, id)
        XCTAssertEqual(c.nextSegmentIndex(), 0)
        c.stop()
    }

    func testTheSessionIsResumedFromDiskAfterAProcessRestart() throws {
        let dir = scratchDirectory(self)
        let first = StateStore(directory: dir)
        first.load()
        let a = manager(first)
        a.start()
        let id = try XCTUnwrap(a.currentId)
        _ = a.nextSegmentIndex()
        _ = a.nextSegmentIndex()
        first.flush()
        // The process dies without stop().
        clock.advance(120_000)
        let second = StateStore(directory: dir)
        second.load()
        let b = manager(second)
        b.start()
        defer { b.stop() }
        XCTAssertEqual(b.currentId, id)
        XCTAssertEqual(b.nextSegmentIndex(), 2)
        XCTAssertEqual(b.current?.startedAtMs, 1_000_000)
    }

    func testARestartPastTheMaximumDurationStartsANewSession() throws {
        let store = StateStore(directory: nil)
        let a = manager(store)
        a.start()
        let id = try XCTUnwrap(a.currentId)
        for _ in 0..<11 {
            clock.advance(5 * 60_000)
            a.markActivity()
        }
        XCTAssertEqual(a.currentId, id)
        a.stop()
        // Recently active, but an hour old.
        clock.advance(6 * 60_000)
        let b = manager(store)
        b.start()
        defer { b.stop() }
        XCTAssertNotEqual(b.currentId, id)
        XCTAssertEqual(events.last, "start:\(b.currentId!)")
    }

    func testActivityBeforeStartIsIgnored() {
        let m = manager(StateStore(directory: nil))
        m.markActivity()
        XCTAssertNil(m.currentId)
        m.start()
        XCTAssertNotNil(m.currentId)
        m.start()
        XCTAssertEqual(events.count, 1)
        m.stop()
    }

    func testTheLimitsAreConfigurable() throws {
        let m = manager(StateStore(directory: nil), inactivityMs: 1000, maxDurationMs: 5000)
        m.start()
        defer { m.stop() }
        let first = try XCTUnwrap(m.currentId)
        clock.advance(999)
        m.check()
        XCTAssertEqual(m.currentId, first)
        m.markActivity()
        clock.advance(1000)
        m.check()
        XCTAssertNil(m.currentId)
        XCTAssertEqual(events.last, "end:\(first)@\(1_000_999)")
    }

    // MARK: - A session the app was killed in (field test ios-001)

    func testTheNextStartEndsASessionTheAppWasKilledInAtTheTimeItLeftTheForeground() throws {
        let dir = scratchDirectory(self)
        let first = StateStore(directory: dir)
        first.load()
        let a = manager(first)
        a.start()
        let id = try XCTUnwrap(a.currentId)
        clock.advance(30_000)
        a.markActivity()
        clock.advance(10_000)
        let left = clock.now()
        a.paused()
        first.flush()
        // Killed in the background, and opened again 20 minutes later.
        clock.advance(20 * 60_000)
        let second = StateStore(directory: dir)
        second.load()
        let b = manager(second)
        b.start()
        defer { b.stop() }
        let next = try XCTUnwrap(b.currentId)
        XCTAssertNotEqual(next, id)
        XCTAssertEqual(events, ["start:\(id)", "stored-end:\(id)@\(left)", "start:\(next)"])
    }

    func testASessionKilledInTheForegroundEndsAtItsLastActivity() throws {
        let store = StateStore(directory: nil)
        let a = manager(store)
        a.start()
        let id = try XCTUnwrap(a.currentId)
        clock.advance(6000)
        a.markActivity()
        let last = clock.now()
        clock.advance(SessionManager.defaultInactivityMs + 1)
        let b = manager(store)
        b.start()
        defer { b.stop() }
        XCTAssertEqual(events[1], "stored-end:\(id)@\(last)")
    }

    func testAComebackAfterTheBackgroundGoesOnWithoutAnEnd() throws {
        let store = StateStore(directory: nil)
        let a = manager(store)
        a.start()
        let id = try XCTUnwrap(a.currentId)
        a.paused()
        clock.advance(60_000)
        let b = manager(store)
        b.start()
        defer { b.stop() }
        XCTAssertEqual(events, ["start:\(id)", "resume:\(id)"])
    }

    func testASessionWhoseEndWasReportedIsNotEndedAgain() throws {
        let store = StateStore(directory: nil)
        let a = manager(store)
        a.start()
        let id = try XCTUnwrap(a.currentId)
        a.stop(ended: true)
        clock.advance(SessionManager.defaultInactivityMs)
        let b = manager(store)
        b.start()
        defer { b.stop() }
        XCTAssertFalse(events.contains { $0.hasPrefix("stored-end:") })
        XCTAssertNotEqual(b.currentId, id)
    }

    func testAnExpiryWhileRunningEndsWhenTheAppLeftTheForeground() throws {
        let m = manager(StateStore(directory: nil))
        m.start()
        defer { m.stop() }
        let id = try XCTUnwrap(m.currentId)
        clock.advance(5000)
        m.paused()
        let left = clock.now()
        clock.advance(SessionManager.defaultInactivityMs)
        m.check()
        XCTAssertEqual(events.last, "end:\(id)@\(left)")
    }

    func testTheInactivityWindowCountsFromWhenTheAppLeftTheForeground() throws {
        let store = StateStore(directory: nil)
        let a = manager(store)
        a.start()
        let id = try XCTUnwrap(a.currentId)
        // Idle in the foreground for 14 minutes, then the app goes to the
        // background: the user was in it until then.
        clock.advance(14 * 60_000)
        a.paused()
        let left = clock.now()
        clock.advance(10 * 60_000)
        a.check()
        XCTAssertEqual(a.currentId, id, "15 minutes from the last tap, but 10 from leaving")
        // Opened again 14 minutes after leaving: the session goes on.
        a.stop()
        clock.advance(4 * 60_000)
        let b = manager(store)
        b.start()
        XCTAssertEqual(b.currentId, id)
        XCTAssertEqual(events.last, "resume:\(id)")
        // In a live process too, the window runs from leaving.
        b.paused()
        let leftAgain = clock.now()
        clock.advance(SessionManager.defaultInactivityMs)
        b.check()
        XCTAssertNil(b.currentId)
        XCTAssertEqual(events.last, "end:\(id)@\(leftAgain)")
        XCTAssertGreaterThan(leftAgain, left)
        b.stop()
    }
}
