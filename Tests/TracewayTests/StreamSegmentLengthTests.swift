import Foundation
import XCTest
@testable import Traceway

/// `maxBufferFrames` is the size of the error clip's buffer. A small one
/// must not turn a streamed session into uploads every fraction of a
/// second, each with a full snapshot.
final class StreamSegmentLengthTests: XCTestCase {
    func testASmallFrameBufferDoesNotShortenStreamedSegmentsBelowFiveSeconds() throws {
        for frames in [1, 2, 10, 25, 40] {
            let client = try TracewayClient(token: "token", baseUrl: "https://traceway.example.com",
                                            options: TracewayOptions(maxBufferFrames: frames))
            XCTAssertGreaterThanOrEqual(client.replay.segmentMs, 5000, "maxBufferFrames: \(frames)")
        }
        let usual = try TracewayClient(token: "token", baseUrl: "https://traceway.example.com",
                                       options: TracewayOptions())
        XCTAssertEqual(usual.replay.segmentMs, 10_000)
    }

    /// The same for `TracewayReplay`, which React Native hands its
    /// `maxBufferFrames` to. The rule is asked directly: an engine only
    /// starts while no client records the screen, which a test host that
    /// runs other suites cannot promise.
    func testASmallFrameBufferDoesNotShortenTheReplayEnginesSegmentsEither() {
        let fps = TracewayReplayOptions(token: "token").fps
        for frames in [1, 2, 10, 25, 40] {
            XCTAssertGreaterThanOrEqual(ReplayEngine.segmentMs(maxBufferFrames: frames, fps: fps), 5000,
                                        "maxBufferFrames: \(frames)")
        }
        let usual = TracewayReplayOptions(token: "token")
        XCTAssertEqual(ReplayEngine.segmentMs(maxBufferFrames: usual.maxBufferFrames, fps: usual.fps), 10_000)
    }
}
