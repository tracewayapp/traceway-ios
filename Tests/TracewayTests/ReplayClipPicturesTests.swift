import Foundation
import XCTest
@testable import Traceway

/// The pictures of one clip against the session's image allowance, with the
/// recorder asked directly: which it carries, which it leaves out, and
/// what it holds in the allowance meanwhile.
final class ReplayClipPicturesTests: XCTestCase {
    private static let imageBytesKey = "traceway.replay.image_bytes"
    private static let pictureBytes = 30 * 1024

    private let clock = ManualClock()

    private func recorder(_ budget: CollectionBudget) -> WireframeRecorder {
        let recorder = WireframeRecorder(maxFrames: 150, fps: 4, now: clock.now)
        #if canImport(UIKit)
        recorder.windows = { [] }
        #endif
        recorder.imageBudget = budget
        return recorder
    }

    private func counted(_ budget: CollectionBudget) -> Int? { budget.snapshot("s1")[Self.imageBytesKey] }

    /// The recorder holds the pictures a clip carries in the session's
    /// allowance and names them; one that does not fit is left out, and
    /// the node that shows it draws the placeholder.
    func testAClipLeavesOutThePictureThatDoesNotFitAndNamesTheOthers() throws {
        let budget = CollectionBudget(maxImageBytes: 70 * 1024)
        budget.use("s1")
        let recorder = self.recorder(budget)
        recorder.start()
        defer { recorder.stop() }
        let pictures = EncodedPictures(budget: budget, bytes: Self.pictureBytes)
        let start = clock.now()
        recorder.push(WireframeFrame(screen: pictures.screen(shown: [0, 1, 2]), width: 390, height: 844,
                                     timestampMs: start, href: "/home"))
        clock.advance(1000)
        let clip = try XCTUnwrap(recorder.captureRecording(clipId: "c", sinceMs: start, untilMs: clock.now(),
                                                           countedFor: "s1"))
        XCTAssertEqual(clip.pictures, [ClipPicture(key: "1000.p0", bytes: Self.pictureBytes),
                                       ClipPicture(key: "1001.p1", bytes: Self.pictureBytes)])
        let page = replay(clip.events).pictures()
        XCTAssertEqual(page.drawn, ["p0", "p1"])
        XCTAssertEqual(page.used, ["p0", "p1", "p2"])
        // Held until the clip is counted or dropped, and counted by neither yet.
        XCTAssertEqual(counted(budget), 0)
        XCTAssertFalse(budget.holdImage("s1", ClipPicture(key: "x", bytes: 10 * 1024 + 1)))
        budget.release(clip.pictures, for: "s1")
        XCTAssertTrue(budget.holdImage("s1", ClipPicture(key: "x", bytes: 70 * 1024)))
    }

    /// A clip whose pictures take more than a segment allows is reduced to
    /// its layout: it carries none, and holds no room for them.
    func testAClipReducedToItsLayoutHoldsNoPictures() throws {
        let budget = CollectionBudget(maxImageBytes: 4 * Self.pictureBytes)
        budget.use("s1")
        let recorder = self.recorder(budget)
        recorder.start()
        defer { recorder.stop() }
        let pictures = EncodedPictures(budget: budget, bytes: Self.pictureBytes)
        let start = clock.now()
        // Four pictures: 160 KiB of data URLs, past a segment's 128 KiB.
        recorder.push(WireframeFrame(screen: pictures.screen(shown: [0, 1, 2, 3]), width: 390, height: 844,
                                     timestampMs: start, href: "/home"))
        clock.advance(1000)
        let clip = try XCTUnwrap(recorder.captureRecording(clipId: "c", sinceMs: start, untilMs: clock.now(),
                                                           countedFor: "s1"))
        XCTAssertEqual(clip.pictures, [])
        XCTAssertFalse(JSON.array(clip.events).encoded().contains("data:image/"))
        XCTAssertTrue(budget.holdImage("s1", ClipPicture(key: "x", bytes: 4 * Self.pictureBytes)), "all of it is free")
    }

    /// A clip nobody counts (no session is named) carries no pictures of a
    /// recorder that has an allowance to keep.
    func testAClipThatIsNotCountedForASessionCarriesNoPictures() throws {
        let budget = CollectionBudget()
        budget.use("s1")
        let recorder = self.recorder(budget)
        recorder.start()
        defer { recorder.stop() }
        let pictures = EncodedPictures(budget: budget, bytes: Self.pictureBytes)
        let start = clock.now()
        recorder.push(WireframeFrame(screen: pictures.screen(shown: [0, 1]), width: 390, height: 844,
                                     timestampMs: start, href: "/home"))
        clock.advance(1000)
        let clip = try XCTUnwrap(recorder.captureRecording(clipId: "c", sinceMs: start, untilMs: clock.now()))
        XCTAssertEqual(clip.pictures, [])
        XCTAssertEqual(replay(clip.events).pictures().drawn, [])
        XCTAssertEqual(budget.currentSession, "s1", "the budget stays with its session")
    }
}
