import Foundation
import XCTest
@testable import Traceway

final class CollectionBudgetTests: XCTestCase {
    func testTheDefaultsAreTheBrowserSDKs() {
        let budget = CollectionBudget()
        XCTAssertEqual(budget.maxBytes, 50 * 1024 * 1024)
        XCTAssertEqual(budget.maxEvents, 10_000)
        XCTAssertEqual(budget.maxImageBytes, 4 * 1024 * 1024)
        XCTAssertEqual(budget.snapshot("s1"), [
            "traceway.collection.bytes": 0,
            "traceway.collection.events": 0,
            "traceway.collection.dropped": 0,
            "traceway.collection.max_bytes": 50 * 1024 * 1024,
            "traceway.collection.max_events": 10_000,
            "traceway.replay.image_bytes": 0,
        ])
    }

    func testEventsAreCountedNotSegments() {
        let budget = CollectionBudget(maxEvents: 10)
        XCTAssertTrue(budget.admit("s1", bytes: 1, events: 6))
        XCTAssertFalse(budget.admit("s1", bytes: 1, events: 5))
        XCTAssertTrue(budget.admit("s1", bytes: 1, events: 4))
        XCTAssertFalse(budget.admit("s1", bytes: 1, events: 1))
        let snapshot = budget.snapshot("s1")
        XCTAssertEqual(snapshot["traceway.collection.events"], 10)
        XCTAssertEqual(snapshot["traceway.collection.bytes"], 2)
        XCTAssertEqual(snapshot["traceway.collection.dropped"], 6)
    }

    func testTheBudgetKeepsCountingAcrossARestartOfTheSession() {
        let store = StateStore(directory: nil)
        let a = CollectionBudget(maxBytes: 1000, store: store)
        XCTAssertTrue(a.admit("s1", bytes: 600))
        let b = CollectionBudget(maxBytes: 1000, store: store)
        XCTAssertFalse(b.admit("s1", bytes: 600))
        XCTAssertTrue(b.hasUploaded("s1"))
        XCTAssertTrue(b.admit("s2", bytes: 600))
        XCTAssertFalse(b.hasUploaded("s3"))
    }

    func testTheCountsAreKeptOnDiskWithTheState() {
        let dir = scratchDirectory(self)
        let first = StateStore(directory: dir, destination: "d1")
        let a = CollectionBudget(maxBytes: 1000, store: first)
        XCTAssertTrue(a.admit("s1", bytes: 700))
        first.flush()
        let next = StateStore(directory: dir, destination: "d1")
        next.load()
        let b = CollectionBudget(maxBytes: 1000, store: next)
        XCTAssertFalse(b.admit("s1", bytes: 400))
        XCTAssertEqual(b.snapshot("s1")["traceway.collection.bytes"], 700)
        XCTAssertEqual(b.snapshot("s1")["traceway.collection.dropped"], 1)
    }

    private func picture(_ key: String, _ bytes: Int) -> ClipPicture { ClipPicture(key: key, bytes: bytes) }

    private func imageBytes(_ budget: CollectionBudget, _ session: String) -> Int? {
        budget.snapshot(session)["traceway.replay.image_bytes"]
    }

    /// Pictures are counted when a segment that carries them is admitted,
    /// not when they are encoded, and the count outlives a restart.
    func testPicturesHaveABudgetOfTheirOwnThatOutlivesARestart() {
        let store = StateStore(directory: nil)
        let a = CollectionBudget(maxBytes: 1000, maxImageBytes: 100, store: store)
        a.use("s1")
        XCTAssertEqual(a.currentSession, "s1")
        // Encoded, and sent nowhere: nothing is counted, however many.
        for _ in 0..<5 { XCTAssertTrue(a.admitImage(bytes: 60)) }
        XCTAssertFalse(a.admitImage(bytes: 101), "more than the whole allowance")
        XCTAssertEqual(imageBytes(a, "s1"), 0)
        XCTAssertTrue(a.hasImageAllowance)

        XCTAssertTrue(a.holdImage("s1", picture("a", 60)))
        XCTAssertFalse(a.holdImage("s1", picture("b", 60)), "does not fit beside the one held")
        XCTAssertTrue(a.holdImage("s1", picture("c", 40)))
        XCTAssertEqual(imageBytes(a, "s1"), 0, "held, not counted")
        XCTAssertTrue(a.admit("s1", bytes: 100, pictures: [picture("a", 60), picture("c", 40)]))
        XCTAssertEqual(imageBytes(a, "s1"), 100)
        XCTAssertFalse(a.admitImage(bytes: 1), "past the image budget")
        XCTAssertFalse(a.hasImageAllowance)
        XCTAssertFalse(a.holdImage("s1", picture("d", 1)))
        XCTAssertTrue(a.holdImage("s1", picture("a", 60)), "counted already: another clip carries it for nothing")
        // Segment bytes are counted apart.
        XCTAssertTrue(a.admit("s1", bytes: 800))
        XCTAssertFalse(a.admit("s1", bytes: 200))

        let b = CollectionBudget(maxBytes: 1000, maxImageBytes: 100, store: store)
        b.use("s1")
        XCTAssertFalse(b.admitImage(bytes: 1), "a restart inside the session goes on counting")
        XCTAssertFalse(b.hasImageAllowance)
        XCTAssertEqual(imageBytes(b, "s1"), 100)
        b.use("s2")
        XCTAssertTrue(b.admitImage(bytes: 1))
        XCTAssertTrue(b.holdImage("s2", picture("e", 1)))
        XCTAssertTrue(b.admit("s2", bytes: 1, pictures: [picture("e", 1)]))
        XCTAssertEqual(imageBytes(b, "s2"), 1)
    }

    func testAPictureIsCountedOncePerSession() {
        let budget = CollectionBudget(maxImageBytes: 100)
        budget.use("s1")
        for _ in 0..<3 {
            XCTAssertTrue(budget.holdImage("s1", picture("a", 60)))
            XCTAssertTrue(budget.admit("s1", bytes: 1, pictures: [picture("a", 60)]))
        }
        XCTAssertEqual(imageBytes(budget, "s1"), 60)
        // The next session counts it for itself.
        budget.use("s2")
        XCTAssertTrue(budget.holdImage("s2", picture("a", 60)))
        XCTAssertTrue(budget.admit("s2", bytes: 1, pictures: [picture("a", 60)]))
        XCTAssertEqual(imageBytes(budget, "s2"), 60)
    }

    /// A clip that is dropped, or that the session's budget turns away,
    /// gives back the room its pictures held and counts none of them.
    func testAClipThatIsNotUploadedCountsNoPictures() {
        let budget = CollectionBudget(maxBytes: 10, maxImageBytes: 100)
        budget.use("s1")
        XCTAssertTrue(budget.holdImage("s1", picture("a", 100)))
        XCTAssertFalse(budget.holdImage("s1", picture("b", 1)), "the room is held")
        budget.release([picture("a", 100)], for: "s1")
        XCTAssertTrue(budget.holdImage("s1", picture("b", 100)), "the room is free again")
        XCTAssertFalse(budget.admit("s1", bytes: 11, pictures: [picture("b", 100)]), "past the session's bytes")
        XCTAssertEqual(imageBytes(budget, "s1"), 0)
        XCTAssertTrue(budget.holdImage("s1", picture("c", 100)), "and free again")
        XCTAssertEqual(budget.snapshot("s1")["traceway.collection.dropped"], 1)
    }

    /// Two clips being assembled at once carry the same new picture: its
    /// room is held once, and it is counted once, by whichever is admitted.
    func testTwoClipsThatCarryTheSamePictureHoldItsRoomOnce() {
        let budget = CollectionBudget(maxImageBytes: 100)
        budget.use("s1")
        XCTAssertTrue(budget.holdImage("s1", picture("a", 60)))
        XCTAssertTrue(budget.holdImage("s1", picture("a", 60)))
        XCTAssertTrue(budget.holdImage("s1", picture("b", 40)), "60 are held, not 120")
        // The first clip is dropped: the second still holds the picture.
        budget.release([picture("a", 60)], for: "s1")
        XCTAssertFalse(budget.holdImage("s1", picture("c", 1)))
        XCTAssertTrue(budget.admit("s1", bytes: 1, pictures: [picture("a", 60), picture("b", 40)]))
        XCTAssertEqual(imageBytes(budget, "s1"), 100)
        XCTAssertFalse(budget.holdImage("s1", picture("c", 1)))
    }

    /// The last segment of a session is assembled and admitted when the
    /// next session has begun: what the ended one had counted is still
    /// known, and is not counted for it again.
    func testTheSessionJustLeftKeepsWhatItCounted() {
        let store = StateStore(directory: nil)
        let budget = CollectionBudget(maxImageBytes: 100, store: store)
        budget.use("s1")
        XCTAssertTrue(budget.holdImage("s1", picture("a", 60)))
        XCTAssertTrue(budget.admit("s1", bytes: 1, pictures: [picture("a", 60)]))
        budget.use("s2")
        XCTAssertTrue(budget.holdImage("s1", picture("a", 60)))
        XCTAssertFalse(budget.holdImage("s1", picture("b", 60)), "s1 has 40 left")
        XCTAssertTrue(budget.admit("s1", bytes: 1, pictures: [picture("a", 60)]))
        XCTAssertEqual(imageBytes(budget, "s1"), 60)
        XCTAssertEqual(imageBytes(budget, "s2"), 0)
    }

    func testALateSegmentCannotResetEitherSessionBudget() {
        let store = StateStore(directory: nil)
        let budget = CollectionBudget(maxBytes: 100, store: store)
        budget.use("old")
        XCTAssertTrue(budget.admit("old", bytes: 90))
        budget.use("new")
        XCTAssertTrue(budget.holdImage("new", picture("a", 60)))
        XCTAssertTrue(budget.admit("new", bytes: 80, pictures: [picture("a", 60)]))
        XCTAssertFalse(budget.admit("old", bytes: 20))
        XCTAssertTrue(budget.admit("old", bytes: 10))
        XCTAssertEqual(budget.currentSession, "new")
        XCTAssertEqual(budget.snapshot("new")["traceway.collection.bytes"], 80)
        XCTAssertEqual(imageBytes(budget, "new"), 60)
        let restored = CollectionBudget(maxBytes: 100, store: store)
        XCTAssertFalse(restored.admit("new", bytes: 21))
        XCTAssertEqual(imageBytes(restored, "new"), 60)
    }

    func testAnOutstandingPictureDoesNotReserveRoomInTheNextSession() {
        let budget = CollectionBudget(maxImageBytes: 100)
        budget.use("old")
        XCTAssertTrue(budget.holdImage("old", picture("a", 60)))
        budget.use("new")
        XCTAssertTrue(budget.holdImage("new", picture("a", 60)))
        budget.release([picture("a", 60)], for: "old")
        XCTAssertFalse(budget.holdImage("new", picture("b", 60)))
        XCTAssertTrue(budget.holdImage("old", picture("b", 60)))
        XCTAssertEqual(budget.currentSession, "new")
    }

    func testAStaleEncodeCannotDisplaceTheActiveSessionWithoutAStore() {
        let budget = CollectionBudget(maxBytes: 100)
        budget.use("first")
        budget.use("second")
        budget.use("active")
        XCTAssertTrue(budget.admit("active", bytes: 90))
        XCTAssertFalse(budget.hasUploaded("first"))
        _ = budget.snapshot(nil)
        XCTAssertFalse(budget.admit("first", bytes: 1))
        XCTAssertFalse(budget.admit("active", bytes: 11))
        XCTAssertTrue(budget.admit("second", bytes: 100))
        XCTAssertEqual(budget.currentSession, "active")
    }

    func testWithoutASessionPicturesAreRefusedAndNothingIsSaved() {
        let store = StateStore(directory: nil)
        let budget = CollectionBudget(maxBytes: 1000, store: store)
        XCTAssertNil(budget.currentSession)
        XCTAssertFalse(budget.admitImage(bytes: 1))
        XCTAssertFalse(budget.hasImageAllowance)
        XCTAssertFalse(budget.holdImage(nil, picture("a", 1)), "nothing is counted without a session")
        XCTAssertNil(budget.currentSession)
        XCTAssertTrue(budget.admit(nil, bytes: 10))
        XCTAssertNil(store.get("budget"))
        XCTAssertTrue(budget.admit("s1", bytes: 10))
        XCTAssertEqual(store.get("budget")?["sessionId"], "s1")
        XCTAssertEqual(store.get("budget")?["bytes"], 10)
    }

    func testAStoreSetLaterIsReadBeforeTheNextCount() {
        let store = StateStore(directory: nil)
        store.set("budget", ["sessionId": "s1", "bytes": 900, "events": 3, "dropped": 1, "imageBytes": 5])
        let budget = CollectionBudget(maxBytes: 1000)
        XCTAssertTrue(budget.admit("s1", bytes: 900))
        budget.store = store
        XCTAssertFalse(budget.admit("s1", bytes: 200))
        let snapshot = budget.snapshot("s1")
        XCTAssertEqual(snapshot["traceway.collection.events"], 3)
        XCTAssertEqual(snapshot["traceway.collection.dropped"], 2)
        XCTAssertEqual(snapshot["traceway.replay.image_bytes"], 5)
    }
}
