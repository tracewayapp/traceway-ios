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
    /// `maxBufferFrames` to.
    func testASmallFrameBufferDoesNotShortenTheReplayEnginesSegmentsEither() throws {
        addTeardownBlock { ReplayEngine.resetForTesting() }
        for frames in [1, 2, 10, 25, 40] {
            ReplayEngine.resetForTesting()
            let engine = try XCTUnwrap(ReplayEngine.start(
                options: TracewayReplayOptions(token: "token", baseUrl: "https://traceway.example.com",
                                               maxBufferFrames: frames, persistToDisk: false),
                overrides: ReplayEngine.Overrides(transport: FakeHTTP(), source: ClipSource())
            ))
            XCTAssertGreaterThanOrEqual(engine.replay.segmentMs, 5000, "maxBufferFrames: \(frames)")
        }
        ReplayEngine.resetForTesting()
        let usual = try XCTUnwrap(ReplayEngine.start(
            options: TracewayReplayOptions(token: "token", baseUrl: "https://traceway.example.com", persistToDisk: false),
            overrides: ReplayEngine.Overrides(transport: FakeHTTP(), source: ClipSource())
        ))
        XCTAssertEqual(usual.replay.segmentMs, 10_000)
    }
}
