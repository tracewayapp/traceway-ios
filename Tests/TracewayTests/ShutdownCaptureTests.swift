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
        let recorder = WireframeRecorder(maxFrames: 50, fps: 5)
        #if canImport(UIKit)
        recorder.windows = { [] }
        #endif
        // Whether the recorder ran each time the last flush sent the logs
        // that end the session. Its order, not a time: the capture is
        // stopped before the flush has anything on its way.
        let ranDuringTheLastFlush = Locked<[Bool]>([])
        let sessionEnd = Data("session.end".utf8)
        let server = FakeHTTP { request in
            if request.url.path == "/api/otel/v1/logs", request.plain.range(of: sessionEnd) != nil {
                ranDuringTheLastFlush.withValue { $0.append(recorder.isRunning) }
            }
            return HTTPResult(statusCode: 200)
        }
        var options = TracewayOptions(screenCapture: true, remoteConfig: false)
        options.exportDelayMs = 50
        let client = try TracewayClient.start(
            token: "token", baseUrl: "https://traceway.example.com", options: options,
            overrides: TracewayTestOverrides(transport: server, replaySource: recorder)
        )
        XCTAssertTrue(eventually { recorder.isRunning })
        Traceway.captureMessage("on its way when the app shuts down")
        client.shutdown()
        XCTAssertTrue(eventually { !ranDuringTheLastFlush.value.isEmpty }, "the last flush sent the session's end")
        XCTAssertEqual(ranDuringTheLastFlush.value.filter { $0 }, [], "not when the flush is done")
        XCTAssertFalse(recorder.isRunning)
    }
}
