import Foundation
import XCTest
@testable import Traceway

/// MetricKit's crash payload nests one object and one array per stack
/// frame. The crashes with the deepest stacks (runaway recursion) are the
/// ones it matters most to read, and the payload is read on the SDK's
/// queue, whose threads have a 512 KiB stack.
final class MetricKitDeepStackTests: XCTestCase {
    private var utc: TimeZone { TimeZone(identifier: "UTC") ?? .current }

    private func payload(frames: Int) -> Data {
        // Built without recursion: the innermost frame last.
        var text = #"{"timeStampBegin":"2026-11-20 10:49:00","crashDiagnostics":[{"callStackTree":{"callStacks":[{"callStackRootFrames":["#
        for _ in 0..<(frames - 1) { text += #"{"binaryName":"x","address":4096,"subFrames":["# }
        text += #"{"binaryName":"x","address":4096}"#
        for _ in 0..<(frames - 1) { text += "]}" }
        text += "]}]}}]}"
        return Data(text.utf8)
    }

    /// The frames read from a payload on a thread with `stackBytes` of stack.
    private func frames(_ count: Int, stackBytes: Int) -> Int? {
        let data = payload(frames: count)
        let zone = utc
        let result = Locked<Int?>(nil)
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            result.value = MetricKitDiagnostics.parseCrashes(data, timeZone: zone).first?.frames.count
            done.signal()
        }
        thread.stackSize = stackBytes
        thread.start()
        done.wait()
        return result.value
    }

    func testAStackDeeperThanTheDecodersNestingLimitIsStillReported() {
        XCTAssertEqual(MetricKitDiagnostics.parseCrashes(payload(frames: 300), timeZone: utc).first?.frames.count, 300)
        XCTAssertEqual(MetricKitDiagnostics.parseCrashes(payload(frames: 5000), timeZone: utc).first?.frames.count,
                       MetricKitDiagnostics.maxFrames)
    }

    func testADeepStackIsReadOnAThreadWithASmallStack() {
        XCTAssertEqual(frames(250, stackBytes: 512 * 1024), 250)
        XCTAssertEqual(frames(5000, stackBytes: 512 * 1024), MetricKitDiagnostics.maxFrames)
    }
}
