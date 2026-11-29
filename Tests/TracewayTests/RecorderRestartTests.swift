import XCTest
@testable import Traceway

/// A recorder stopped while a capture it asked for had not been read yet
/// (the replay turned off) captures at its pace again when it starts again.
/// Written against the API `main` has, so it also runs against it
/// (CI/red-on-main.txt). Linux and the macOS host: on the Simulator `start`
/// runs the real capture clock, whose ticks would race this test's own
/// (CaptureThreadsTests covers the real path there).
#if !canImport(UIKit)
final class RecorderRestartTests: XCTestCase {
    func testARecorderStoppedWithACaptureAskedForCapturesAgainWhenItStartsAgain() {
        let recorder = WireframeRecorder(maxFrames: 10, fps: 5)
        let now = Clock.nowMs()
        recorder.start()
        // A tick of the capture clock asked the main thread for a read…
        XCTAssertEqual(recorder.pacer.tick(nowMs: now, dirty: true), .capture)
        // …and the recorder stopped before the main thread read.
        recorder.stop()
        recorder.start()
        defer { recorder.stop() }
        XCTAssertEqual(recorder.pacer.tick(nowMs: now + 1000, dirty: true), .capture,
                       "the capture nobody will read is not under way for the rest of the process")
    }
}
#endif
