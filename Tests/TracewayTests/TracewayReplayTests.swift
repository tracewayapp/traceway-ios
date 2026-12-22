import Foundation
import XCTest
#if canImport(UIKit)
import UIKit
#endif
@testable import Traceway

/// `TracewayReplay`, the replay engine that runs without a client: the
/// caller names the session and the mode, the engine records, cuts and
/// uploads. Here with a server in memory, a recorder that has frames in
/// every window and a clock moved by hand.
final class TracewayReplayTests: XCTestCase {
    private var server: FakeServer!
    private var directory: URL!
    /// The engines this test started, also the ones it stopped since: they
    /// are helped along while the test waits (`settle`).
    private let engines = Locked<[ReplayEngine]>([])

    override func setUp() {
        super.setUp()
        ReplayEngine.resetForTesting()
        server = FakeServer()
        directory = scratchDirectory(self)
        engines.value = []
    }

    override func tearDown() {
        ReplayEngine.resetForTesting()
        super.tearDown()
    }

    @discardableResult
    private func start(
        _ source: ReplaySource = ClipSource(),
        clock: ManualClock? = nil,
        segmentMs: Int = 60_000,
        token: String = "token"
    ) -> ReplayEngine? {
        let engine = ReplayEngine.start(
            options: TracewayReplayOptions(token: token, baseUrl: "https://traceway.example.com"),
            overrides: ReplayEngine.Overrides(
                transport: server, source: source, now: clock?.now,
                stateDirectory: directory, segmentMs: segmentMs
            )
        )
        if let engine = engine { track(engine) }
        return engine
    }

    private func track(_ engine: ReplayEngine) {
        engines.withValue { known in
            if !known.contains(where: { $0 === engine }) { known.append(engine) }
        }
    }

    /// Names the session and streams it; done when this returns, so a
    /// clock moved next is moved after the stream began.
    private func stream(_ session: String?) {
        TracewayReplay.setSession(session)
        TracewayReplay.apply(mode: "stream", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "off")
        settle()
    }

    /// Everything asked for so far has run: the calls on the engine's queue
    /// (completions run there too), the clips they asked for and what the
    /// uploads' queue had to do. These are utility queues, the first to
    /// wait when a CI runner is busy; waiting on them from here runs them
    /// at this thread's priority.
    private func settle() {
        ReplayEngine.queue.sync {}
        if let running = ReplayEngine.current { track(running) }
        for engine in engines.value { engine.settleForTesting() }
    }

    /// Waits until `condition` holds, helping the engine's queues along
    /// between looks.
    private func settles(within timeout: TimeInterval = 30, _ condition: () -> Bool) -> Bool {
        eventually(timeout: timeout) {
            settle()
            return condition()
        }
    }

    /// The replay mode in effect once what was asked for has run.
    private func mode(of engine: ReplayEngine) -> Mode {
        settle()
        return engine.onQueueForTesting { engine.replay.mode }
    }

    private func setSession(_ session: String?) {
        TracewayReplay.setSession(session)
        settle()
    }

    private func drained(_ timeout: TimeInterval = 30) -> Bool {
        let sent = Locked<Bool?>(nil)
        TracewayReplay.drain(timeout: timeout) { sent.value = $0 }
        _ = settles(within: timeout + 5) { sent.value != nil }
        return sent.value ?? false
    }

    private func flushed(_ lookbackMs: Int64 = 30_000, exceptionId: String? = nil) -> Bool? {
        let made = Locked<Bool?>(nil)
        TracewayReplay.flush(lookbackMs: lookbackMs, exceptionId: exceptionId) { made.value = $0 }
        _ = settles { made.value != nil }
        return made.value
    }

    /// `[sessionId, segmentIndex]` of the session segments uploaded, in the
    /// order of their indexes per session.
    private func uploadedIndexes(_ session: String) -> [Int] {
        server.segments.filter { $0["sessionId"]?.string == session }.compactMap { $0["segmentIndex"]?.int }.sorted()
    }

    // MARK: - Start and stop

    func testStartStopStart() {
        XCTAssertFalse(TracewayReplay.isRunning)
        let first = start()
        XCTAssertNotNil(first)
        XCTAssertTrue(TracewayReplay.isRunning)
        XCTAssertTrue(start() === first, "a second start keeps the engine that runs")
        TracewayReplay.stop()
        XCTAssertFalse(TracewayReplay.isRunning)
        TracewayReplay.stop()
        let second = start()
        XCTAssertNotNil(second)
        XCTAssertFalse(second === first)
        XCTAssertTrue(TracewayReplay.isRunning)
    }

    func testABlankTokenOrABadServerDoesNotStart() {
        XCTAssertFalse(TracewayReplay.start(options: TracewayReplayOptions(token: "  \n")))
        XCTAssertFalse(TracewayReplay.start(options: TracewayReplayOptions(token: "token", baseUrl: "ftp://example.com")))
        XCTAssertFalse(TracewayReplay.start(options: TracewayReplayOptions(token: "token", baseUrl: "https://")))
        XCTAssertFalse(TracewayReplay.isRunning)
    }

    func testTheServerIsNormalizedLikeTheSDKsBaseUrl() throws {
        let engine = try XCTUnwrap(ReplayEngine.start(
            options: TracewayReplayOptions(token: " token ", baseUrl: "Traceway.Example.com/api/"),
            overrides: ReplayEngine.Overrides(transport: server, source: ClipSource(), stateDirectory: directory)
        ))
        XCTAssertEqual(engine.recordings.url?.absoluteString, "https://traceway.example.com/api/recordings")
        XCTAssertEqual(engine.recordings.token, "token")
        TracewayReplay.stop()
        let cloud = try XCTUnwrap(ReplayEngine.start(
            options: TracewayReplayOptions(token: "token", baseUrl: "  "),
            overrides: ReplayEngine.Overrides(transport: server, source: ClipSource(), stateDirectory: directory)
        ))
        XCTAssertEqual(cloud.recordings.url?.absoluteString, "https://cloud.tracewayapp.com/api/recordings")
    }

    /// One recorder per process: while something else records the screen the
    /// engine does not start, and while it runs nothing else gets the screen.
    func testOneRecorderHoldsTheScreen() {
        final class Client {}
        let client = Client()
        let clientId = ObjectIdentifier(client)
        XCTAssertTrue(ScreenClaim.take(clientId))
        XCTAssertNil(start())
        XCTAssertFalse(TracewayReplay.isRunning)
        ScreenClaim.release(clientId)

        XCTAssertNotNil(start())
        XCTAssertFalse(ScreenClaim.take(clientId), "the engine records the screen")
        TracewayReplay.stop()
        XCTAssertTrue(ScreenClaim.take(clientId))
        ScreenClaim.release(clientId)
        XCTAssertFalse(ScreenClaim.isTaken)
    }

    /// The engine is the replay and nothing else of the SDK: no client, no
    /// signal handlers, and no request but the recordings.
    func testStartingTheEngineStartsNothingElseOfTheSDK() {
        TracewayClient.resetForTesting()
        let signals = CrashReporter.recordsSignals
        let clock = ManualClock()
        start(clock: clock)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        XCTAssertNil(Traceway.client)
        XCTAssertNil(Traceway.currentSessionId)
        XCTAssertEqual(CrashReporter.recordsSignals, signals)
        XCTAssertFalse(server.requests.isEmpty)
        XCTAssertEqual(Set(server.requests.map { $0.url.path }), ["/api/recordings"])
        XCTAssertEqual(TracewayReplay.sdkVersion, TracewaySDK.version)
    }

    // MARK: - Segments and clips

    func testAStreamingSessionPostsConsecutiveSegments() {
        start(FakeReplaySource(), segmentMs: 200)
        stream("s1")
        XCTAssertTrue(settles { self.uploadedIndexes("s1").count >= 3 })
        let indexes = uploadedIndexes("s1")
        XCTAssertEqual(indexes, Array(0..<indexes.count))
        XCTAssertTrue(server.segments.allSatisfy { $0["sessionId"]?.string == "s1" && $0["exceptionId"] == nil })
        let request = server.requests(to: "/api/recordings").first
        XCTAssertEqual(request?.headers["Authorization"], "Bearer token")
        XCTAssertEqual(request?.url.absoluteString, "https://traceway.example.com/api/recordings")
    }

    func testAFlushInBufferModePostsTheExceptionsClip() {
        let source = ClipSource()
        start(source)
        TracewayReplay.setSession("s1")
        TracewayReplay.apply(mode: "buffer", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "off")
        XCTAssertEqual(flushed(exceptionId: "e1"), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(server.segments.count, 1)
        let clip = server.segments.first
        XCTAssertEqual(clip?["exceptionId"], "e1")
        XCTAssertEqual(clip?["sessionId"], "s1")
        XCTAssertEqual(clip?["segmentIndex"], 0)
        XCTAssertTrue(source.isRunning)
    }

    /// In buffer mode nothing cuts segments: what was asked for is done,
    /// and nothing was uploaded, until a flush.
    func testBufferModeUploadsNothingUntilAFlush() throws {
        let engine = try XCTUnwrap(start(FakeReplaySource(), segmentMs: 200))
        TracewayReplay.setSession("s1")
        TracewayReplay.apply(mode: "buffer", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "off")
        XCTAssertEqual(mode(of: engine), .buffer)
        XCTAssertTrue(drained())
        XCTAssertTrue(server.segments.isEmpty)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s1"), [0])
    }

    /// A session outside the sample, and the time without a session, never
    /// stream (they buffer); an exception still gets its clip.
    func testAnUnsampledSessionAndNoSessionNeverStream() throws {
        let engine = try XCTUnwrap(start(FakeReplaySource(), segmentMs: 200))
        TracewayReplay.apply(mode: "stream", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "off")
        XCTAssertEqual(mode(of: engine), .buffer, "no session")
        // The session is told to be outside the sample before it is named:
        // the settings in effect when a session begins are the ones it
        // records under.
        TracewayReplay.apply(mode: "stream", maxAgeMs: 600_000, sessionSampled: false, maskAllInputs: true, images: "off")
        TracewayReplay.setSession("s1")
        XCTAssertEqual(mode(of: engine), .buffer, "not sampled")
        XCTAssertTrue(drained())
        XCTAssertTrue(server.segments.isEmpty)
        XCTAssertEqual(flushed(exceptionId: "e1"), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(server.segments.count, 1)
        XCTAssertEqual(server.segments.first?["exceptionId"], "e1")

        TracewayReplay.apply(mode: "stream", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "off")
        XCTAssertEqual(mode(of: engine), .stream, "in the sample")
        TracewayReplay.setSession(nil)
        XCTAssertEqual(mode(of: engine), .buffer, "the session ended")
    }

    /// React Native names the new session and then applies its settings. A
    /// session outside the sample that follows a streamed one uploads
    /// nothing for the moment in between.
    func testASessionOutsideTheSampleUploadsNothingAfterAStreamedOne() throws {
        let clock = ManualClock()
        let engine = try XCTUnwrap(start(clock: clock))
        stream("s1")
        clock.advance(4000)
        setSession("s2")
        clock.advance(1)
        TracewayReplay.apply(mode: "stream", maxAgeMs: 600_000, sessionSampled: false, maskAllInputs: true, images: "off")
        XCTAssertEqual(mode(of: engine), .buffer)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s1"), [0])
        XCTAssertEqual(uploadedIndexes("s2"), [], "nothing of the session outside the sample")
        XCTAssertEqual(server.segments.count, 1)
    }

    func testSwitchingTheSessionCutsTheOldOnesLastSegmentAndRestartsTheIndex() {
        let clock = ManualClock()
        start(clock: clock)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        clock.advance(1000)
        setSession("s2")
        clock.advance(1000)
        setSession(nil)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s1"), [0, 1])
        XCTAssertEqual(uploadedIndexes("s2"), [0])
        XCTAssertEqual(server.segments.count, 3)
        // Segments of a session follow each other without a gap.
        let first = server.segments.filter { $0["sessionId"]?.string == "s1" }
            .sorted { ($0["segmentIndex"]?.int ?? 0) < ($1["segmentIndex"]?.int ?? 0) }
        XCTAssertEqual(first.first?["endedAt"], first.last?["startedAt"])
    }

    func testTheSessionCanBeNamedBeforeOrAfterTheMode() {
        let clock = ManualClock()
        start(clock: clock)
        TracewayReplay.apply(mode: "stream", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "off")
        setSession(" s1 ")
        setSession("s1")
        clock.advance(1000)
        setSession("")
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s1"), [0])
    }

    func testTheNextSegmentIndexSurvivesAKillAsSoonAsTheUploadFinishes() throws {
        let clock = ManualClock()
        let engine = try XCTUnwrap(start(clock: clock))
        stream("s1")
        engine.store.flush()
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s1"), [0])

        // Only what was on disk at the time of the upload survives.
        let file = directory.appendingPathComponent("state.json")
        let saved = try Data(contentsOf: file)
        TracewayReplay.stop()
        settle()
        try saved.write(to: file)
        start(clock: clock)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s1"), [0, 1])
    }

    func testADamagedCounterDoesNotRestartTheCallersSessionAtZero() {
        let store = StateStore(directory: directory, destination: "https://traceway.example.com")
        store.set("session", ["sessionId": "s1", "segmentIndex": "broken"])
        store.flush()
        store.seal()
        let clock = ManualClock()
        start(clock: clock)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), false)
        setSession("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), false)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s1"), [])

        setSession("s2")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s2"), [0])
    }

    func testTheIndexContinuesAfterARestartWithTheSameSessionAndRestartsForAnother() {
        let clock = ManualClock()
        start(clock: clock)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s1"), [0, 1])
        // The app restarts; its JavaScript resumes the session.
        TracewayReplay.stop()
        start(clock: clock)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s1"), [0, 1, 2])

        TracewayReplay.stop()
        start(clock: clock)
        stream("s2")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s2"), [0])
        // Back to the first one: only the last session's counter is kept.
        TracewayReplay.stop()
        start(clock: clock)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s1"), [0, 0, 1, 2])
    }

    func testAnotherProjectKeepsItsOwnCounter() {
        let clock = ManualClock()
        start(clock: clock)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        TracewayReplay.stop()
        settle()
        // The same directory, another server: its state is not this one's.
        let other = ReplayEngine.start(
            options: TracewayReplayOptions(token: "token", baseUrl: "https://other.example.com"),
            overrides: ReplayEngine.Overrides(
                transport: server, source: ClipSource(), now: { clock.now() }, stateDirectory: directory, segmentMs: 60_000
            )
        )
        XCTAssertNotNil(other)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("s1"), [0, 0])
    }

    func testStopCutsTheStreamingTail() {
        let clock = ManualClock()
        let source = ClipSource()
        start(source, clock: clock)
        stream("s1")
        clock.advance(1500)
        TracewayReplay.stop()
        XCTAssertTrue(settles { self.server.segments.count == 1 })
        XCTAssertEqual(server.segments.first?["sessionId"], "s1")
        XCTAssertEqual(server.segments.first?["segmentIndex"], 0)
        XCTAssertEqual(source.captures.first?.until, clock.now())
        XCTAssertEqual(source.captures.first?.since, clock.now() - 1500)
        XCTAssertTrue(settles { !source.isRunning })
    }

    func testModeOffStopsRecordingAndDiscards() {
        let source = ClipSource()
        start(source)
        TracewayReplay.setSession("s1")
        TracewayReplay.apply(mode: "buffer", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "off")
        settle()
        XCTAssertTrue(source.isRunning)
        let clears = source.clears
        TracewayReplay.apply(mode: "off", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "off")
        settle()
        XCTAssertFalse(source.isRunning)
        XCTAssertEqual(source.clears, clears + 1)
        XCTAssertEqual(flushed(exceptionId: "e1"), false)
        XCTAssertTrue(drained())
        XCTAssertTrue(server.segments.isEmpty)

        // An unknown mode is the strictest one.
        TracewayReplay.apply(mode: "buffer", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "off")
        settle()
        XCTAssertTrue(source.isRunning)
        TracewayReplay.apply(mode: "STREAM!", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "off")
        settle()
        XCTAssertFalse(source.isRunning)
        XCTAssertEqual(flushed(exceptionId: "e2"), false)
    }

    /// Nothing is recorded before `apply` names a mode.
    func testNothingIsRecordedBeforeAMode() {
        let source = ClipSource()
        start(source)
        TracewayReplay.setSession("s1")
        settle()
        XCTAssertFalse(source.isRunning)
        XCTAssertEqual(flushed(exceptionId: "e1"), false)
    }

    /// The recorder's masking and image policy follow `apply`; a stricter
    /// one drops the frames recorded under the laxer one.
    func testAStricterSettingDropsWhatWasRecorded() {
        let recorder = WireframeRecorder()
        start(recorder)
        TracewayReplay.setSession("s1")
        XCTAssertTrue(recorder.maskAllInputs)
        XCTAssertEqual(recorder.imagePolicy, .off)
        TracewayReplay.apply(mode: "buffer", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: false, images: "always")
        settle()
        XCTAssertFalse(recorder.maskAllInputs)
        XCTAssertEqual(recorder.imagePolicy, .always)
        let frame = WireframeFrame(
            screen: VNode(element: screenNodeId, tag: "div", attributes: [:], children: []),
            width: 320, height: 600, timestampMs: Clock.nowMs(), href: "/"
        )
        XCTAssertTrue(recorder.push(frame))
        XCTAssertEqual(recorder.bufferedFrameCount, 1)
        TracewayReplay.apply(mode: "buffer", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: false, images: "wifi")
        settle()
        XCTAssertEqual(recorder.imagePolicy, .wifi)
        XCTAssertEqual(recorder.bufferedFrameCount, 0)
        XCTAssertTrue(recorder.push(frame))
        TracewayReplay.apply(mode: "buffer", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "wifi")
        settle()
        XCTAssertTrue(recorder.maskAllInputs)
        XCTAssertEqual(recorder.bufferedFrameCount, 0)
        // An unknown image policy is the strictest one.
        TracewayReplay.apply(mode: "buffer", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "sometimes")
        settle()
        XCTAssertEqual(recorder.imagePolicy, .off)
    }

    func testStatsCarryTheSessionsBudgetAndTheFailedSegments() {
        let clock = ManualClock()
        start(clock: clock)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        let stats = Locked<[String: Double]?>(nil)
        TracewayReplay.stats { stats.value = $0 }
        XCTAssertTrue(settles { stats.value != nil })
        let values = stats.value ?? [:]
        XCTAssertEqual(values["traceway.collection.events"], 1)
        XCTAssertGreaterThan(values["traceway.collection.bytes"] ?? 0, 0)
        XCTAssertEqual(values["traceway.collection.dropped"], 0)
        XCTAssertEqual(values["traceway.collection.max_events"], 10_000)
        XCTAssertEqual(values["traceway.replay.failed_segments"], 0)
        XCTAssertNotNil(values["traceway.replay.image_bytes"])
        XCTAssertTrue(values.values.allSatisfy { $0.isFinite })
    }

    func testAServerThatRejectsTheSegmentsCountsThemAsFailed() {
        server.recordingsStatus = 403
        let clock = ManualClock()
        start(clock: clock)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained(), "given up: nothing is left to send")
        let stats = Locked<[String: Double]?>(nil)
        TracewayReplay.stats { stats.value = $0 }
        XCTAssertTrue(settles { stats.value != nil })
        XCTAssertEqual(stats.value?["traceway.replay.failed_segments"], 1)
    }

    func testTheDeviceAttributesAreTheSDKs() {
        let attributes = TracewayReplay.deviceAttributes()
        XCTAssertEqual(attributes, DeviceInfoCollector.collectSync())
        XCTAssertEqual(attributes["os.name"], "ios")
        XCTAssertNotNil(attributes["os.version"])
        XCTAssertNil(attributes["service.name"])
    }

    // MARK: - Any call, any time (CONTRACT §13)

    private func callEverything(_ i: Int, completions: Locked<Int>) {
        let huge = String(repeating: "x", count: 100_000)
        TracewayReplay.setSession(i % 3 == 0 ? nil : "session-\(i % 4)")
        TracewayReplay.setSession(huge)
        TracewayReplay.apply(mode: ["off", "buffer", "stream", "", huge][i % 5], maxAgeMs: [Int64.min, -1, 0, 600_000, Int64.max][i % 5],
                             sessionSampled: i % 2 == 0, maskAllInputs: i % 3 == 0, images: ["off", "wifi", "always", huge][i % 4])
        for lookback in [Int64.min, -1, 0, 30_000, Int64.max] {
            TracewayReplay.flush(lookbackMs: lookback, exceptionId: [nil, "", "e\(i)", huge][i % 4]) { _ in
                completions.withValue { $0 += 1 }
            }
        }
        TracewayReplay.flush(lookbackMs: 1000, exceptionId: nil)
        TracewayReplay.setScreenName([nil, "", "/home", huge][i % 4])
        TracewayReplay.stats { _ in completions.withValue { $0 += 1 } }
        let timeouts: [TimeInterval] = [.nan, -.infinity, -1, 0, 0.05]
        for timeout in timeouts {
            TracewayReplay.drain(timeout: timeout) { _ in completions.withValue { $0 += 1 } }
        }
        _ = TracewayReplay.isRunning
        _ = TracewayReplay.deviceAttributes()
        TracewayReplay.onTap = i % 2 == 0 ? { _ in } : nil
        _ = TracewayReplay.onTap
    }

    private static let completionsPerCall = 11

    func testEveryCallIsSafeBeforeStartAndAfterStop() {
        let completions = Locked(0)
        callEverything(1, completions: completions)
        TracewayReplay.stop()
        XCTAssertTrue(settles { completions.value == TracewayReplayTests.completionsPerCall },
                      "before a start every completion ran: \(completions.value)")
        XCTAssertFalse(TracewayReplay.isRunning)
        XCTAssertTrue(server.requests.isEmpty)

        start()
        callEverything(2, completions: completions)
        TracewayReplay.stop()
        TracewayReplay.stop()
        callEverything(3, completions: completions)
        XCTAssertTrue(settles { completions.value == 3 * TracewayReplayTests.completionsPerCall },
                      "while it ran and after the stop every completion ran: \(completions.value)")
    }

    func testEveryCallIsSafeFromManyThreadsAtOnce() {
        let completions = Locked(0)
        start(FakeReplaySource(), segmentMs: 200)
        DispatchQueue.concurrentPerform(iterations: 24) { i in
            if i % 8 == 7 {
                TracewayReplay.stop()
                self.start(FakeReplaySource(), segmentMs: 200)
            }
            self.callEverything(i, completions: completions)
        }
        XCTAssertTrue(settles(within: 60) { completions.value == 24 * TracewayReplayTests.completionsPerCall },
                      "every completion ran, once: \(completions.value)")
        // The engine still works.
        TracewayReplay.stop()
        server = FakeServer()
        let clock = ManualClock()
        start(clock: clock)
        stream("after")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        XCTAssertTrue(drained())
        XCTAssertEqual(uploadedIndexes("after"), [0])
    }

    /// A drain whose upload never answers gives up at its timeout, once.
    func testADrainEndsAtItsTimeout() {
        final class Silent: HTTPTransport {
            func post(url: URL, headers: [String: String], body: Data, timeout: TimeInterval,
                      completion: @escaping (HTTPResult) -> Void) {}
        }
        let clock = ManualClock()
        let engine = ReplayEngine.start(
            options: TracewayReplayOptions(token: "token"),
            overrides: ReplayEngine.Overrides(
                transport: Silent(), source: ClipSource(), now: { clock.now() }, stateDirectory: nil, segmentMs: 60_000
            )
        )
        XCTAssertNotNil(engine)
        stream("s1")
        clock.advance(1000)
        XCTAssertEqual(flushed(), true)
        let answers = Locked<[Bool]>([])
        TracewayReplay.drain(timeout: 0.2) { sent in answers.withValue { $0.append(sent) } }
        XCTAssertTrue(settles { !answers.value.isEmpty })
        // The upload never answers: the drain itself can only end at its
        // timeout, and what the engine has queued is done.
        settle()
        XCTAssertEqual(answers.value, [false])
    }
}

#if canImport(UIKit)
// MARK: - The recorder (Simulator)

/// Stands in for `UIApplication`'s background tasks.
private final class FakeReplayBackgroundTasks: BackgroundTasks {
    var begun = 0
    var ended: [UIBackgroundTaskIdentifier] = []

    func begin(name: String, expiration: @escaping () -> Void) -> UIBackgroundTaskIdentifier {
        begun += 1
        return UIBackgroundTaskIdentifier(rawValue: 500 + begun)
    }

    func end(_ task: UIBackgroundTaskIdentifier) {
        ended.append(task)
    }
}

extension TracewayReplayTests {
    /// Runs the main run loop until `condition` holds, helping the engine's
    /// queues along between looks (a busy CI Simulator takes many seconds
    /// to give a utility queue its turn).
    private func spin(until condition: () -> Bool, timeout: TimeInterval = 60) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            settle()
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// The engine with the wireframe recorder itself: a window streamed as
    /// rrweb segments under the screen name it was given, and a background
    /// task around the upload when the app leaves the foreground.
    func testTheRecorderStreamsTheScreenAndUploadsInTheBackground() throws {
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow()
        }
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let controller = UIViewController()
        controller.view.backgroundColor = .white
        let label = UILabel(frame: CGRect(x: 20, y: 100, width: 300, height: 24))
        label.text = "Recorded by the engine"
        controller.view.addSubview(label)
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        let tasks = FakeReplayBackgroundTasks()
        let saved = ReplayEngine.backgroundTasks
        ReplayEngine.backgroundTasks = tasks
        defer { ReplayEngine.backgroundTasks = saved }

        let engine = ReplayEngine.start(
            options: TracewayReplayOptions(token: "token", baseUrl: "https://traceway.example.com"),
            overrides: ReplayEngine.Overrides(transport: server, stateDirectory: directory, segmentMs: 300)
        )
        XCTAssertNotNil(engine)
        XCTAssertFalse(ScreenClaim.take(ObjectIdentifier(self)), "the engine records the screen")
        TracewayReplay.setScreenName("/home")
        TracewayReplay.setSession("ui-1")
        TracewayReplay.apply(mode: "stream", maxAgeMs: 600_000, sessionSampled: true, maskAllInputs: true, images: "off")
        XCTAssertTrue(spin { !self.server.segments.isEmpty }, "a segment of the screen was uploaded")
        let segment = try XCTUnwrap(server.segments.first)
        XCTAssertEqual(segment["sessionId"], "ui-1")
        XCTAssertEqual(segment["segmentIndex"], 0)
        let events = segment["events"]?.array ?? []
        XCTAssertEqual(events.first?["type"], 4)
        XCTAssertEqual(events.first?["data"]?["href"], "/home")
        XCTAssertTrue(JSON.array(events).encoded().contains("Recorded by the engine"))

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(spin { tasks.begun == 1 && tasks.ended.count == 1 }, "the background task began and ended")

        TracewayReplay.stop()
        XCTAssertFalse(TracewayReplay.isRunning)
        XCTAssertTrue(spin { ScreenClaim.isTaken == false })
    }
}
#endif
