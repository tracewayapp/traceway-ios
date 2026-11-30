import Foundation
import XCTest
import OpenTelemetrySdk
@testable import Traceway

/// Stands in for `WireframeImages`, which needs UIKit: a picture seen for
/// the first time is encoded, and the session's allowance is asked when its
/// encoding is done, as there (`CollectionBudget.admitImage`). One that is
/// turned away stays a placeholder.
final class EncodedPictures {
    let budget: CollectionBudget
    /// The encoded size of every picture.
    let bytes: Int
    private var rules: [Int: String?] = [:]

    init(budget: CollectionBudget, bytes: Int) {
        self.budget = budget
        self.bytes = bytes
    }

    /// The rule of picture `n`, nil when the allowance turned it away.
    func rule(_ n: Int) -> String? {
        if let known = rules[n] { return known }
        let rule = budget.admitImage(bytes: bytes)
            ? WireframeImageEncoding.rule(cls: "p\(n)", mime: "image/jpeg",
                                          data: Data(repeating: UInt8(n % 251), count: bytes))
            : nil
        rules[n] = .some(rule)
        return rule
    }

    /// A screen showing the pictures `shown` as the capture draws it: a
    /// style node for each one that is encoded, then one node per picture,
    /// a placeholder (`im` alone) for one that is not.
    func screen(shown: [Int]) -> VNode {
        var styles: [VNode] = []
        var cells: [VNode] = []
        for (slot, n) in shown.enumerated() {
            let place = "left:\(slot % 2 * 195)px;top:\(slot / 2 * 160)px;width:190px;height:152px"
            if let rule = rule(n) {
                styles.append(VNode(element: 1000 + n, tag: "style", attributes: ["_cssText": rule], children: []))
                cells.append(VNode(element: 3000 + slot, tag: "div", attributes: ["class": "im p\(n)", "style": place],
                                   children: []))
            } else {
                cells.append(VNode(element: 3000 + slot, tag: "div", attributes: ["class": "im", "style": place],
                                   children: []))
            }
        }
        return VNode(element: screenNodeId, tag: "div", attributes: ["id": "tw", "style": "width:390px;height:844px"],
                     children: styles + cells)
    }
}

/// The session's allowance of replay pictures (4 MiB) counts the pictures
/// that leave the device: one is counted when a segment that carries it is
/// taken for upload, once per session, and not when it is encoded. The
/// recorder, the controller and the budget are the SDK's own; the frames
/// are pushed by hand.
final class ReplayPictureBudgetTests: XCTestCase {
    private static let imageBytesKey = "traceway.replay.image_bytes"
    /// 30 KiB encoded: 40 KiB as a data URL, so three fit one segment.
    private static let pictureBytes = 30 * 1024

    private let queue = DispatchQueue(label: "test.replay.pictures")
    private let http = FakeHTTP()
    private let clock = ManualClock()
    private var index = 0
    private var session: String? = "s1"
    private var controllers: [ReplayController] = []

    override func tearDown() {
        for c in controllers { queue.sync { c.stop() } }
        controllers = []
        super.tearDown()
    }

    private func controller(_ budget: CollectionBudget, _ recorder: WireframeRecorder, mode: Mode) -> ReplayController {
        let c = ReplayController(
            transport: RecordingsTransport(url: URL(string: "https://h/api/recordings"), token: "tok", transport: http),
            queue: queue,
            sessionId: { self.session },
            nextSegmentIndex: {
                defer { self.index += 1 }
                return self.index
            },
            segmentMs: 600_000,
            budget: budget,
            now: clock.now
        )
        controllers.append(c)
        // As the client does when a session starts.
        budget.use(session)
        queue.sync {
            c.attach(recorder)
            c.apply(mode, maxAgeMs: 600_000)
        }
        return c
    }

    private func recorder(_ budget: CollectionBudget) -> WireframeRecorder {
        let recorder = WireframeRecorder(maxFrames: 150, fps: 4, now: clock.now)
        #if canImport(UIKit)
        recorder.windows = { [] }
        #endif
        recorder.imageBudget = budget
        return recorder
    }

    private func drain(_ c: ReplayController) -> Bool {
        completes { done in queue.async { c.drain(done) } }
    }

    private func uploaded() -> [[String: JSON]] { http.requests.flatMap(segments(of:)) }

    /// The picture classes whose rule, data and all, a segment carries.
    private func drawn(_ segment: [String: JSON]) -> Set<String> {
        replay(segment["events"]?.array ?? []).pictures().drawn
    }

    /// Shows `screens` screens of two new pictures each, a second apart.
    private func show(_ screens: Range<Int>, _ pictures: EncodedPictures, on recorder: WireframeRecorder) {
        for screen in screens {
            recorder.push(WireframeFrame(screen: pictures.screen(shown: [2 * screen, 2 * screen + 1]), width: 390,
                                         height: 844, timestampMs: clock.now(), href: "/home"))
            clock.advance(1000)
        }
    }

    private func counted(_ budget: CollectionBudget) -> Int? { budget.snapshot("s1")[Self.imageBytesKey] }

    /// A session that buffers shows more pictures than its allowance over
    /// time and uploads nothing. Then an error: its clip shows the screen
    /// with its pictures, and the session has used what that clip carried.
    func testAnErrorClipCarriesPicturesAfterABufferingSessionShowedMoreThanTheAllowance() throws {
        let budget = CollectionBudget()
        let recorder = self.recorder(budget)
        let c = controller(budget, recorder, mode: .buffer)
        let pictures = EncodedPictures(budget: budget, bytes: Self.pictureBytes)
        // 160 pictures of 30 KiB: 4.7 MiB, more than the 4 MiB.
        show(0..<80, pictures, on: recorder)
        XCTAssertTrue(http.requests.isEmpty)
        XCTAssertEqual(counted(budget), 0, "nothing left the device yet")

        XCTAssertTrue(queue.sync { c.flush(lookbackMs: 500, exceptionId: "e1") })
        XCTAssertTrue(drain(c))
        let clip = try XCTUnwrap(uploaded().first)
        XCTAssertEqual(clip["exceptionId"], "e1")
        XCTAssertEqual(drawn(clip), ["p158", "p159"], "the pictures of the screen the error happened on")
        XCTAssertEqual(counted(budget), 2 * Self.pictureBytes, "what the clip carried")
    }

    /// A streaming session uploads its pictures as it goes, and behaves as
    /// it did when a picture was counted while it was encoded: the same
    /// pictures until the allowance is used, the same total, placeholders
    /// from then on.
    func testAStreamingSessionSendsTheSamePicturesAndCountsTheSameBytes() throws {
        // Room for six pictures of 30 KiB and a part of a seventh.
        let budget = CollectionBudget(maxImageBytes: 200 * 1024)
        let recorder = self.recorder(budget)
        let c = controller(budget, recorder, mode: .stream)
        let pictures = EncodedPictures(budget: budget, bytes: Self.pictureBytes)
        var sent = Set<String>()
        for screen in 0..<6 {
            show(screen..<screen + 1, pictures, on: recorder)
            queue.sync { c.cutSegmentForTesting() }
            XCTAssertTrue(drain(c))
            let segments = uploaded()
            XCTAssertEqual(segments.count, screen + 1, "one segment for each screen")
            sent.formUnion(segments.last.map(drawn) ?? [])
            XCTAssertLessThanOrEqual(counted(budget) ?? .max, budget.maxImageBytes)
        }
        XCTAssertEqual(sent, ["p0", "p1", "p2", "p3", "p4", "p5"])
        XCTAssertEqual(counted(budget), 6 * Self.pictureBytes)
    }

    /// The session's 50 MiB turn the clip away: its pictures did not leave
    /// the device and are not counted.
    func testAClipTheSessionBudgetTurnsAwayCountsNoPictures() {
        let budget = CollectionBudget(maxBytes: 1024)
        let recorder = self.recorder(budget)
        let c = controller(budget, recorder, mode: .buffer)
        let pictures = EncodedPictures(budget: budget, bytes: Self.pictureBytes)
        show(0..<1, pictures, on: recorder)
        XCTAssertTrue(queue.sync { c.flush(lookbackMs: 500, exceptionId: "e1") })
        XCTAssertTrue(drain(c))
        XCTAssertTrue(uploaded().isEmpty)
        XCTAssertEqual(budget.snapshot("s1")["traceway.collection.dropped"], 3, "the clip's events were turned away")
        XCTAssertEqual(counted(budget), 0)
    }

    /// Masking got stricter while the clip waited to be counted: it is
    /// dropped, and its pictures are not counted.
    func testAClipDroppedBeforeItIsUploadedCountsNoPictures() {
        let budget = CollectionBudget()
        let recorder = self.recorder(budget)
        let c = controller(budget, recorder, mode: .buffer)
        let pictures = EncodedPictures(budget: budget, bytes: Self.pictureBytes)
        show(0..<1, pictures, on: recorder)
        queue.sync {
            _ = c.flush(lookbackMs: 500, exceptionId: "e1")
            c.discardRecorded()
        }
        XCTAssertTrue(drain(c))
        XCTAssertTrue(uploaded().isEmpty)
        XCTAssertEqual(counted(budget), 0)
    }

    /// Two errors on the same screen: both clips carry its pictures, which
    /// are counted once.
    func testAPictureInTwoClipsIsCountedOnce() throws {
        let budget = CollectionBudget()
        let recorder = self.recorder(budget)
        let c = controller(budget, recorder, mode: .buffer)
        let pictures = EncodedPictures(budget: budget, bytes: Self.pictureBytes)
        show(0..<1, pictures, on: recorder)
        for id in ["e1", "e2"] {
            XCTAssertTrue(queue.sync { c.flush(lookbackMs: 5000, exceptionId: id) })
            XCTAssertTrue(drain(c))
            clock.advance(1000)
        }
        // (The second error's window also goes up as the session's next
        // segment: three clips in all.)
        let clips = uploaded()
        XCTAssertEqual(clips.compactMap { $0["exceptionId"]?.string }, ["e1", "e2"])
        for clip in clips { XCTAssertEqual(drawn(clip), ["p0", "p1"]) }
        XCTAssertEqual(counted(budget), 2 * Self.pictureBytes)
    }

    /// The allowance runs out in the middle of what a streaming session
    /// shows between two cuts: the segments carry the pictures that fit,
    /// the others are placeholders, and the allowance is not passed.
    func testAStreamingSessionNeverPassesTheAllowance() throws {
        let budget = CollectionBudget(maxImageBytes: 200 * 1024)
        let recorder = self.recorder(budget)
        let c = controller(budget, recorder, mode: .stream)
        let pictures = EncodedPictures(budget: budget, bytes: Self.pictureBytes)
        // Eight pictures, 240 KiB, all encoded: nothing is counted yet.
        show(0..<4, pictures, on: recorder)
        XCTAssertEqual((0..<8).filter { pictures.rule($0) != nil }.count, 8)
        queue.sync { c.cutSegmentForTesting() }
        XCTAssertTrue(drain(c))
        var sent = Set<String>(), shown = Set<String>()
        for segment in uploaded() {
            let page = replay(segment["events"]?.array ?? []).pictures()
            sent.formUnion(page.drawn)
            shown.formUnion(page.used)
        }
        XCTAssertEqual(sent, ["p0", "p1", "p2", "p3", "p4", "p5"])
        XCTAssertEqual(shown, Set((0..<8).map { "p\($0)" }), "the two left out are placeholders where they were")
        XCTAssertEqual(counted(budget), 6 * Self.pictureBytes)
        XCTAssertFalse(budget.admitImage(bytes: Self.pictureBytes), "a new picture no longer fits")
    }

    /// Two clips are assembled before either is counted. Each alone fits
    /// what is left of the allowance, both together do not: the second
    /// carries only what fits beside the first.
    func testTwoClipsAssembledAtOnceCannotPassTheAllowanceTogether() throws {
        let budget = CollectionBudget(maxImageBytes: 100 * 1024)
        let recorder = self.recorder(budget)
        let c = controller(budget, recorder, mode: .buffer)
        let pictures = EncodedPictures(budget: budget, bytes: Self.pictureBytes)
        show(0..<1, pictures, on: recorder)
        let asked = DispatchSemaphore(value: 0), assembled = DispatchSemaphore(value: 0)
        queue.async {
            _ = c.flush(lookbackMs: 500, exceptionId: "e1")
            self.show(1..<2, pictures, on: recorder)
            _ = c.flush(lookbackMs: 500, exceptionId: "e2")
            asked.signal()
            // The client's queue is busy: no clip is counted yet.
            assembled.wait()
        }
        XCTAssertEqual(asked.wait(timeout: .now() + 10), .success)
        c.waitForEncodesForTesting()
        XCTAssertEqual(counted(budget), 0)
        assembled.signal()
        XCTAssertTrue(drain(c))
        let clips = uploaded()
        XCTAssertEqual(clips.compactMap { $0["exceptionId"]?.string }, ["e1", "e2"])
        XCTAssertEqual(clips.map(drawn), [["p0", "p1"], ["p2"]])
        XCTAssertEqual(counted(budget), 3 * Self.pictureBytes)
    }

    /// An error while there is no session (the last one ended in the
    /// background): nothing can be counted, so its clip carries no picture.
    func testAClipWithoutASessionCarriesNoPictures() throws {
        let budget = CollectionBudget()
        let recorder = self.recorder(budget)
        let c = controller(budget, recorder, mode: .buffer)
        let pictures = EncodedPictures(budget: budget, bytes: Self.pictureBytes)
        show(0..<1, pictures, on: recorder)
        session = nil
        XCTAssertTrue(queue.sync { c.flush(lookbackMs: 500, exceptionId: "e1") })
        XCTAssertTrue(drain(c))
        let clip = try XCTUnwrap(uploaded().first)
        XCTAssertEqual(drawn(clip), [])
        XCTAssertEqual(replay(clip["events"]?.array ?? []).pictures().used, ["p0", "p1"])
        XCTAssertEqual(counted(budget), 0)
    }
}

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
