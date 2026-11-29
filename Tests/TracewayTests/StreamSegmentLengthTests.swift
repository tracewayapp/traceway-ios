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
}
