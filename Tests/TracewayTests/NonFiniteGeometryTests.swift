import Foundation
import XCTest
@testable import Traceway

/// §13.4: a coordinate or a size UIKit hands over is not always finite (a
/// point converted into a window under a non-invertible transform is NaN or
/// infinite). Turning one into an integer must not trap in the app.
final class NonFiniteGeometryTests: XCTestCase {
    private static let values: [Double] = [.nan, .infinity, -.infinity, 1e300, -1e300]

    override func setUp() {
        super.setUp()
        TracewayClient.resetForTesting()
    }

    override func tearDown() {
        TracewayClient.resetForTesting()
        super.tearDown()
    }

    func testAPointerAtANonFinitePointBecomesReplayEvents() {
        let kinds: [WireframePointer.Kind] = [.down, .move, .up, .tap, .cancel]
        for value in NonFiniteGeometryTests.values {
            for kind in kinds {
                let pointer = WireframePointer(kind: kind, x: value, y: value, timestampMs: 1, touch: true)
                XCTAssertFalse(WireframeRecorder.events(of: pointer).isEmpty, "\(kind) at \(value)")
            }
        }
    }

    func testAFrameOfANonFiniteSizeBecomesAClip() {
        for value in NonFiniteGeometryTests.values {
            let recorder = WireframeRecorder(now: { 2000 })
            let screen = VNode(element: screenNodeId, tag: "div", attributes: ["id": "tw"], children: [])
            XCTAssertTrue(recorder.push(WireframeFrame(screen: screen, width: value, height: value,
                                                       timestampMs: 1000, href: "/")))
            let clip = recorder.captureRecording(clipId: "clip", sinceMs: 500, untilMs: 2000)
            XCTAssertEqual(clip?.events.first?["type"]?.int, 4, "a clip of a \(value) wide screen")
        }
    }

    func testATapAtANonFinitePointIsRecordedAndTheClientGoesOn() throws {
        let server = FakeServer()
        let client = try TracewayClient.start(
            token: "token", baseUrl: "https://traceway.example.com",
            options: TracewayOptions(recordAllSessions: true, exportDelayMs: 50),
            overrides: TracewayTestOverrides(transport: server, deviceAttributes: ["os.name": "ios"])
        )
        let target = TapTarget(selector: "UIButton", tag: "UIButton", id: nil, text: "Pay", label: nil)
        for value in NonFiniteGeometryTests.values {
            client.recordTap(target: target, x: value, y: value, matched: [])
        }
        // The taps were handled on the client's queue, which still answers.
        XCTAssertNotNil(client.onQueueSync { client.sessions?.currentId })
    }
}
