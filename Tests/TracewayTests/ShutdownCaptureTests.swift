import Foundation
import XCTest
@testable import Traceway

/// A shutdown stops the screen capture when it starts. Written against the
/// API 2.1.0 has, so it also runs against it (CI/red-on-main.txt).
final class ShutdownCaptureTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TracewayClient.resetForTesting()
    }

    override func tearDown() {
        TracewayClient.resetForTesting()
        super.tearDown()
    }

    /// The second pacing run's Simulator suite slowed down: recorders of
    /// clients that were shutting down went on capturing until their last
    /// flush was done.
    func testAShutdownStopsTheScreenCaptureWhileItsLastFlushRuns() throws {
        // Every request takes 2 s: the last flush waits for the log export.
        let slow = FakeHTTP { _ in
            Thread.sleep(forTimeInterval: 2)
            return HTTPResult(statusCode: 200)
        }
        let recorder = WireframeRecorder(maxFrames: 50, fps: 5)
        #if canImport(UIKit)
        recorder.windows = { [] }
        #endif
        var options = TracewayOptions(screenCapture: true, remoteConfig: false)
        options.exportDelayMs = 50
        let client = try TracewayClient.start(
            token: "token", baseUrl: "https://traceway.example.com", options: options,
            overrides: TracewayTestOverrides(transport: slow, replaySource: recorder)
        )
        XCTAssertTrue(eventually { recorder.isRunning })
        Traceway.captureMessage("on its way when the app shuts down")
        let stopping = Date()
        DispatchQueue.global().async { client.shutdown() }
        XCTAssertTrue(eventually(timeout: 1) { !recorder.isRunning }, "not when the flush is done")
        XCTAssertLessThan(Date().timeIntervalSince(stopping), 1.5)
    }
}
