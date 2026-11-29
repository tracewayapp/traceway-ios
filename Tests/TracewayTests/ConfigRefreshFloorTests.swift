import Foundation
import XCTest
@testable import Traceway

/// The polls the app can cause, with attributes that change often, have a
/// floor.
final class ConfigRefreshFloorTests: XCTestCase {
    /// An attribute that changes all the time (a cart count, the item on
    /// screen) asked the server again 2 s after each change, for as long as
    /// it changed. A change still waits 2 s; after two polls in a minute
    /// the next waits until the first of them is a minute old.
    func testAnAttributeThatKeepsChangingIsNotAPollEveryTwoSeconds() {
        let now: Int64 = 1_000_000
        XCTAssertEqual(TracewayClient.refreshDelayMs(nowMs: now, recent: []), 2000)
        XCTAssertEqual(TracewayClient.refreshDelayMs(nowMs: now, recent: [now - 2000]), 2000)
        // Two polls 4 s and 2 s ago: the third waits out the first's minute.
        XCTAssertEqual(TracewayClient.refreshDelayMs(nowMs: now, recent: [now - 4000, now - 2000]), 56_000)
        XCTAssertEqual(TracewayClient.refreshDelayMs(nowMs: now, recent: [now - 59_500, now - 2000]), 2000)
        // Polls older than a minute do not count.
        XCTAssertEqual(TracewayClient.refreshDelayMs(nowMs: now, recent: [now - 70_000, now - 2000]), 2000)

        // Changes every 250 ms for ten minutes, each poll made when it is
        // due: two a minute, not one every 2 s.
        var polls: [Int64] = []
        var due: Int64?
        var clock: Int64 = 0
        while clock < 600_000 {
            if let at = due, clock >= at {
                polls.append(clock)
                due = nil
            }
            if due == nil { due = clock + TracewayClient.refreshDelayMs(nowMs: clock, recent: polls) }
            clock += 250
        }
        XCTAssertLessThanOrEqual(polls.count, 2 * 10 + 2)
        XCTAssertGreaterThanOrEqual(polls.count, 2 * 10 - 2)
    }
}
