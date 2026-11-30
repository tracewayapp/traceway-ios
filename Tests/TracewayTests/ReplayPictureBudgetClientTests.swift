// The picture allowance through a running client, read back from in-memory
// exporters. Uses OpenTelemetry's types, so like `TracewayClientTests` it is
// not built into the iOS Simulator bundle (see project.yml).
import Foundation
import XCTest
import OpenTelemetrySdk
@testable import Traceway

/// The same through the client: an app whose session buffers shows more
/// pictures than the allowance, then captures an exception. The recorder is
/// the SDK's, attached as `PlatformHooks` attaches it; the frames are
/// pushed by hand.
final class ReplayPictureBudgetClientTests: XCTestCase {
    private var logs: MemoryLogExporter!
    private var server: FakeServer!

    override func setUp() {
        super.setUp()
        TracewayClient.resetForTesting()
        logs = MemoryLogExporter()
        server = FakeServer()
    }

    override func tearDown() {
        TracewayClient.resetForTesting()
        super.tearDown()
    }

    func testAnExceptionOfABufferingSessionUploadsPicturesAndTheSessionReportsTheirBytes() throws {
        let recorder = WireframeRecorder(maxFrames: 150, fps: 4)
        #if canImport(UIKit)
        recorder.windows = { [] }
        #endif
        var options = TracewayOptions(screenCapture: true, collection: ["replay": ["images": "always"]],
                                      remoteConfig: false)
        options.exportDelayMs = 50
        let client = try TracewayClient.start(
            token: "token", baseUrl: "https://traceway.example.com", options: options,
            overrides: TracewayTestOverrides(logExporter: logs, spanExporter: MemorySpanExporter(), transport: server,
                                             deviceAttributes: ["os.name": "ios"], replaySource: recorder)
        )
        let budget = client.replay.budget
        recorder.imageBudget = budget
        let session = try XCTUnwrap(client.currentSessionId)
        XCTAssertTrue(eventually { recorder.isRunning }, "buffer mode records")

        // 240 pictures of 20 KiB, two new ones a minute: 4.7 MiB, more than
        // the 4 MiB. The last screen was shown two seconds ago.
        let bytes = 20 * 1024
        let pictures = EncodedPictures(budget: budget, bytes: bytes)
        let last = Clock.nowMs() - 2000
        for screen in 0..<120 {
            recorder.push(WireframeFrame(screen: pictures.screen(shown: [2 * screen, 2 * screen + 1]), width: 390,
                                         height: 844, timestampMs: last - Int64(119 - screen) * 60_000, href: "/home"))
        }
        XCTAssertEqual(budget.snapshot(session)["traceway.replay.image_bytes"], 0, "nothing left the device yet")
        XCTAssertTrue(server.segments.isEmpty)

        struct Boom: Error {}
        Traceway.captureException(Boom())
        XCTAssertTrue(eventually { !self.server.segments.isEmpty }, "the error's clip is uploaded")
        let clip = try XCTUnwrap(server.segments.first)
        let events = clip["events"]?.array ?? []
        let drawn = replay(events).pictures().drawn
        XCTAssertTrue(drawn.isSuperset(of: ["p238", "p239"]), "the screen the error happened on has its pictures: \(drawn)")
        // The clip's 30 seconds begin on the screen before: its pictures
        // are in the clip too, and count.
        let carried = Self.pictureRules(in: events)
        XCTAssertTrue(carried.isSuperset(of: drawn))
        client.flush(timeout: 5)
        let update = try XCTUnwrap(logs.events("traceway.session.update").last)
        XCTAssertEqual(update.string("session.id"), session)
        XCTAssertEqual(update.int("traceway.replay.image_bytes"), carried.count * bytes, "what the clip carried")
    }

    /// The classes of the picture rules anywhere in `events`: in a
    /// snapshot, or added by a later change of the screen.
    private static func pictureRules(in events: [JSON]) -> Set<String> {
        var classes = Set<String>()
        for part in JSON.array(events).encoded().components(separatedBy: ".im.").dropFirst() {
            let cls = part.prefix { $0 != "{" }
            if cls.hasPrefix("p"), cls.dropFirst().allSatisfy({ $0.isNumber }), cls.count < part.count {
                classes.insert(String(cls))
            }
        }
        return classes
    }
}
