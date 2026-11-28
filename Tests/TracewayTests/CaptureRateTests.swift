import XCTest
@testable import Traceway

/// The replay's capture rate (CAPTURE-RULES.md): at most 5 captures a
/// second, 5 by default. Written against the API 2.1.0 has, so it also runs
/// against it (CI/red-on-main.txt).
final class CaptureRateTests: XCTestCase {
    func testTheReplayCapturesAtMostFiveTimesASecondAndFiveByDefault() {
        XCTAssertEqual(TracewayOptions().fps, 5)
        XCTAssertEqual(WireframeRecorder(fps: 15).fps, 5)
        XCTAssertEqual(WireframeRecorder(fps: 6).fps, 5)
        XCTAssertEqual(WireframeRecorder(fps: 0).fps, 5, "0 is the default")
        XCTAssertEqual(WireframeRecorder(fps: -4).fps, 5, "so is a negative value")
        XCTAssertEqual(WireframeRecorder(fps: 2).fps, 2)
    }
}
