import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import Traceway

// A server that refuses the token or the address (401, 403, 404) refuses
// every batch. Each sender (the live OTLP exports, the outbox, the replay
// uploads, the metrics) drops the refused batch and then makes no request to
// that endpoint for a minute, twice as long after each further refusal in a
// row, up to 30 minutes; a 2xx ends it. Every test here runs on a clock it
// moves itself.

/// The 100 minutes of the tests below: a batch every 10 seconds.
private let batchCount = 600
private let batchEveryMs: Int64 = 10_000
/// When a server that always refuses is asked, in seconds: at once, then
/// after pauses of 1, 2, 4, 8, 16, 30 and 30 minutes.
private let refusedAt: [Int64] = [0, 60, 180, 420, 900, 1860, 3660, 5460]

/// Answers every request on another thread, as a network would, and keeps
/// when each one left: in seconds on `clock`, since this was made.
/// Thread-safe.
final class ClockedHTTP: HTTPTransport {
    struct Seen {
        let url: URL
        let seconds: Int64
        let body: Data
    }

    private let lock = NSLock()
    private let clock: ManualClock
    private let start: Int64
    private var seen: [Seen] = []
    private let status: (URL, Int) -> Int

    /// `status`: the answer to a request, from its URL and how many requests
    /// that URL got before it.
    init(_ clock: ManualClock, _ status: @escaping (URL, Int) -> Int) {
        self.clock = clock
        start = clock.now()
        self.status = status
    }

    /// Answers with `statuses` in turn, then 200.
    static func sequence(_ clock: ManualClock, _ statuses: [Int]) -> ClockedHTTP {
        ClockedHTTP(clock) { _, earlier in earlier < statuses.count ? statuses[earlier] : 200 }
    }

    var requests: [Seen] {
        lock.lock(); defer { lock.unlock() }
        return seen
    }

    /// When the requests to `url` left.
    func seconds(to url: URL) -> [Int64] { requests.filter { $0.url == url }.map(\.seconds) }

    func bodies(to url: URL) -> [String] {
        requests.filter { $0.url == url }.map { String(decoding: $0.body, as: UTF8.self) }
    }

    func post(url: URL, headers: [String: String], body: Data, timeout: TimeInterval,
              completion: @escaping (HTTPResult) -> Void) {
        lock.lock()
        let earlier = seen.filter { $0.url == url }.count
        seen.append(Seen(url: url, seconds: (clock.now() - start) / 1000, body: body))
        lock.unlock()
        let code = status(url, earlier)
        DispatchQueue.global().async { completion(HTTPResult(statusCode: code)) }
    }
}

private let logsURL = URL(string: "https://traceway.test/api/otel/v1/logs")!
private let tracesURL = URL(string: "https://traceway.test/api/otel/v1/traces")!

private func claimedOutbox(_ test: XCTestCase, _ http: HTTPTransport, _ clock: ManualClock) -> Outbox {
    let outbox = Outbox(
        directory: scratchDirectory(test),
        destinations: [
            "logs": OtlpDestination(url: logsURL, headers: [:]),
            "traces": OtlpDestination(url: tracesURL, headers: [:]),
        ],
        transport: http,
        now: clock.now
    )
    outbox.claim()
    test.addTeardownBlock { outbox.dispose() }
    return outbox
}

// MARK: - The live OTLP exports

/// The HTTP client the OTLP log and span exporters send through.
final class RefusedExportTests: XCTestCase {
    /// One export of a batch, until the exporter has its result: true when
    /// it was told the batch failed.
    private func exportFails(_ client: OutboxHTTPClient, to url: URL) -> Bool {
        var request = URLRequest(url: url)
        request.httpBody = Data("batch".utf8)
        let failed = Locked(false)
        XCTAssertTrue(completes { done in
            client.send(request: request) { result in
                if case .failure = result { failed.value = true }
                done()
            }
        })
        return failed.value
    }

    /// A batch every 10 seconds for 100 minutes under a server that answers
    /// `status` to every one: when the requests left, and what the exporter
    /// and the outbox were left with.
    private func hundredMinutes(_ status: Int) -> (seconds: [Int64], failed: Int, queued: Int) {
        let clock = ManualClock()
        let http = ClockedHTTP(clock) { _, _ in status }
        let outbox = claimedOutbox(self, http, clock)
        let client = OutboxHTTPClient(kind: "logs", outbox: outbox, transport: http)
        var failed = 0
        for _ in 0..<batchCount {
            if exportFails(client, to: logsURL) { failed += 1 }
            clock.advance(batchEveryMs)
        }
        return (http.seconds(to: logsURL), failed, outbox.pendingCount)
    }

    func testARefusedTokenIsAskedAgainAfter1MinuteThen2And4And8And16And30And30() {
        let ran = hundredMinutes(401)
        XCTAssertEqual(ran.seconds, refusedAt)
        XCTAssertEqual(ran.failed, batchCount, "every batch is a failed export, sent or not")
        XCTAssertEqual(ran.queued, 0, "nothing is written to disk for a batch that is dropped")
    }

    func testA403AndA404PauseAsA401Does() {
        for status in [403, 404] {
            let ran = hundredMinutes(status)
            XCTAssertEqual(ran.seconds, refusedAt, "HTTP \(status)")
            XCTAssertEqual(ran.failed, batchCount, "HTTP \(status)")
            XCTAssertEqual(ran.queued, 0, "HTTP \(status)")
        }
    }

    func testA2xxAfterAPauseEndsTheBackoff() {
        let clock = ManualClock()
        // 401 at 0 pauses until 60, 401 at 60 until 180, where the server
        // takes the batch, and the next. Refused again at 200: one minute,
        // not four.
        let http = ClockedHTTP.sequence(clock, [401, 401, 200, 200, 401, 401])
        let client = OutboxHTTPClient(kind: "logs", outbox: claimedOutbox(self, http, clock), transport: http)
        var failed = 0
        for _ in 0..<27 {
            if exportFails(client, to: logsURL) { failed += 1 }
            clock.advance(batchEveryMs)
        }
        XCTAssertEqual(http.seconds(to: logsURL), [0, 60, 180, 190, 200, 260])
        XCTAssertEqual(failed, 25)
    }

    func testA400A413AndA422DropThatBatchOnly() {
        for status in [400, 413, 422] {
            let clock = ManualClock()
            let http = ClockedHTTP(clock) { _, _ in status }
            let client = OutboxHTTPClient(kind: "logs", outbox: claimedOutbox(self, http, clock), transport: http)
            for _ in 0..<3 {
                XCTAssertTrue(exportFails(client, to: logsURL))
                clock.advance(batchEveryMs)
            }
            XCTAssertEqual(http.seconds(to: logsURL), [0, 10, 20], "HTTP \(status)")
        }
    }

    func testARefusedLogsEndpointDoesNotPauseTheSpans() {
        let clock = ManualClock()
        let http = ClockedHTTP(clock) { url, _ in url == logsURL ? 401 : 200 }
        let outbox = claimedOutbox(self, http, clock)
        let logs = OutboxHTTPClient(kind: "logs", outbox: outbox, transport: http)
        let traces = OutboxHTTPClient(kind: "traces", outbox: outbox, transport: http)
        for _ in 0..<3 {
            XCTAssertTrue(exportFails(logs, to: logsURL))
            XCTAssertFalse(exportFails(traces, to: tracesURL))
            clock.advance(batchEveryMs)
        }
        XCTAssertEqual(http.seconds(to: logsURL), [0])
        XCTAssertEqual(http.seconds(to: tracesURL), [0, 10, 20])
    }

    /// The batches that wait on disk go to the same endpoint as the live
    /// ones: a refusal of a live batch keeps them there, unsent, until the
    /// pause is over.
    func testWhatWaitsOnDiskIsNotSentWhileTheLiveExportIsPaused() {
        let clock = ManualClock()
        let http = ClockedHTTP(clock) { url, _ in url == logsURL ? 401 : 200 }
        let outbox = claimedOutbox(self, http, clock)
        let client = OutboxHTTPClient(kind: "logs", outbox: outbox, transport: http)
        outbox.add(kind: "logs", body: Data("queued log".utf8), gzipped: false)
        outbox.add(kind: "traces", body: Data("queued span".utf8), gzipped: false)
        XCTAssertTrue(exportFails(client, to: logsURL))
        XCTAssertTrue(drains(outbox))
        XCTAssertEqual(http.bodies(to: logsURL), ["batch"])
        XCTAssertEqual(http.bodies(to: tracesURL), ["queued span"])
        XCTAssertEqual(outbox.pendingCount, 1, "a refusal deletes nothing that waits on disk")
        clock.advance(59_999)
        XCTAssertTrue(drains(outbox))
        XCTAssertEqual(http.bodies(to: logsURL), ["batch"])
        clock.advance(1)
        XCTAssertTrue(drains(outbox))
        XCTAssertEqual(http.bodies(to: logsURL), ["batch", "queued log"])
        XCTAssertEqual(http.seconds(to: logsURL), [0, 60])
    }
}

// MARK: - The outbox

/// The batches kept on disk, sent by the outbox's drains.
final class RefusedOutboxTests: XCTestCase {
    private func add(_ outbox: Outbox, _ kind: String, _ bodies: [String]) {
        for body in bodies { XCTAssertTrue(outbox.add(kind: kind, body: Data(body.utf8), gzipped: false)) }
    }

    /// Twelve batches on disk and a drain every 10 seconds, `drainCount`
    /// times, under a server that answers `status` to every request.
    private func drainsEvery10Seconds(_ drainCount: Int, status: Int) -> (seconds: [Int64], bodies: [String], queued: Int) {
        let clock = ManualClock()
        let http = ClockedHTTP(clock) { _, _ in status }
        let outbox = claimedOutbox(self, http, clock)
        add(outbox, "logs", (0..<12).map { "n\($0)" })
        for _ in 0..<drainCount {
            XCTAssertTrue(drains(outbox))
            clock.advance(batchEveryMs)
        }
        return (http.seconds(to: logsURL), http.bodies(to: logsURL), outbox.pendingCount)
    }

    func testARefusedTokenIsAskedAgainAfter1MinuteThen2And4And8And16And30And30() {
        let ran = drainsEvery10Seconds(batchCount, status: 401)
        XCTAssertEqual(ran.seconds, refusedAt)
        // The refused batch is deleted, as before; the others are not sent
        // and stay on disk.
        XCTAssertEqual(ran.bodies, (0..<8).map { "n\($0)" })
        XCTAssertEqual(ran.queued, 4)
    }

    /// (33 minutes each: a drain reads the directory, and 100 minutes of
    /// them take seconds.)
    func testA403AndA404PauseAsA401Does() {
        for status in [403, 404] {
            let ran = drainsEvery10Seconds(200, status: status)
            XCTAssertEqual(ran.seconds, Array(refusedAt.prefix(6)), "HTTP \(status)")
            XCTAssertEqual(ran.queued, 6, "HTTP \(status)")
        }
    }

    func testA2xxAfterAPauseEndsTheBackoff() {
        let clock = ManualClock()
        let http = ClockedHTTP.sequence(clock, [401, 401, 200, 200, 200, 401, 401])
        let outbox = claimedOutbox(self, http, clock)
        add(outbox, "logs", ["n0", "n1", "n2", "n3", "n4"])
        // 401 at 0 pauses until 60, 401 at 60 until 180, where the server
        // takes the batch and with it the rest of the queue.
        for _ in 0..<20 {
            XCTAssertTrue(drains(outbox))
            clock.advance(batchEveryMs)
        }
        XCTAssertEqual(http.seconds(to: logsURL), [0, 60, 180, 180, 180])
        XCTAssertEqual(outbox.pendingCount, 0)
        // Refused again at 200: one minute, not four.
        add(outbox, "logs", ["m0", "m1"])
        for _ in 0..<7 {
            XCTAssertTrue(drains(outbox))
            clock.advance(batchEveryMs)
        }
        XCTAssertEqual(http.seconds(to: logsURL), [0, 60, 180, 180, 180, 200, 260])
        XCTAssertEqual(http.bodies(to: logsURL), ["n0", "n1", "n2", "n3", "n4", "m0", "m1"])
    }

    func testA400A413AndA422DropThatBatchOnly() {
        for status in [400, 413, 422] {
            let clock = ManualClock()
            let http = ClockedHTTP(clock) { _, _ in status }
            let outbox = claimedOutbox(self, http, clock)
            add(outbox, "logs", ["n0", "n1", "n2"])
            XCTAssertTrue(drains(outbox))
            XCTAssertEqual(http.bodies(to: logsURL), ["n0", "n1", "n2"], "HTTP \(status)")
            XCTAssertEqual(outbox.pendingCount, 0, "HTTP \(status)")
        }
    }

    func testARefusedLogsEndpointDoesNotPauseTheSpans() {
        let clock = ManualClock()
        let http = ClockedHTTP(clock) { url, _ in url == logsURL ? 401 : 200 }
        let outbox = claimedOutbox(self, http, clock)
        add(outbox, "logs", ["log 0"])
        add(outbox, "traces", ["span 0"])
        add(outbox, "logs", ["log 1"])
        add(outbox, "traces", ["span 1"])
        XCTAssertTrue(drains(outbox))
        XCTAssertEqual(http.bodies(to: logsURL), ["log 0"])
        XCTAssertEqual(http.bodies(to: tracesURL), ["span 0", "span 1"])
        XCTAssertEqual(outbox.pendingCount, 1)
    }

    /// The request after a pause is the probe. A 503 to it is handled as
    /// any 503 (the outbox's own backoff of 10 seconds), and the refusal
    /// after it is the second in a row: two minutes.
    func testAProbeThatGetsA503KeepsTheBackoffWhereItWas() {
        let clock = ManualClock()
        let http = ClockedHTTP.sequence(clock, [401, 503, 401])
        let outbox = claimedOutbox(self, http, clock)
        add(outbox, "logs", ["n0", "n1", "n2", "n3"])
        for _ in 0..<20 {
            XCTAssertTrue(drains(outbox))
            clock.advance(batchEveryMs)
        }
        // n0 refused at 0; n1 gets the 503 at 60; at 70 the batch that has
        // not failed goes first and is refused: nothing until 190, where the
        // server takes what is left.
        XCTAssertEqual(http.seconds(to: logsURL), [0, 60, 70, 190, 190])
        XCTAssertEqual(http.bodies(to: logsURL), ["n0", "n1", "n2", "n3", "n1"])
        XCTAssertEqual(outbox.pendingCount, 0)
    }
}

// MARK: - The replay uploads

/// `RecordingsTransport`, which `TracewayClient` and the standalone
/// `TracewayReplay` both upload through.
final class RefusedRecordingsTests: XCTestCase {
    private let url = URL(string: "https://traceway.test/api/recordings")!

    private func segment(_ exceptionId: String = "e1") -> RecordingSegment {
        RecordingSegment(exceptionId: exceptionId, events: [["type": 2, "data": "AAAA", "timestamp": 1]],
                         startedAtMs: 1000, endedAtMs: 2000)
    }

    /// Hands a segment over and waits until the transport is done with what
    /// it has: sent, given up or waiting for a retry.
    private func upload(_ transport: RecordingsTransport, _ exceptionId: String = "e1") {
        transport.send([segment(exceptionId)])
        XCTAssertTrue(completes { done in transport.flush(done) })
    }

    private func hundredMinutes(_ status: Int) -> (seconds: [Int64], failed: Int, failures: Int, pending: Int) {
        let clock = ManualClock()
        let http = ClockedHTTP(clock) { _, _ in status }
        let transport = RecordingsTransport(url: url, token: "tok", transport: http, now: clock.now)
        let failures = Locked(0)
        transport.onFailure = { failures.withValue { $0 += 1 } }
        for _ in 0..<batchCount {
            upload(transport)
            clock.advance(batchEveryMs)
        }
        return (http.seconds(to: url), transport.failedSegments, failures.value, transport.pending)
    }

    func testARefusedTokenIsAskedAgainAfter1MinuteThen2And4And8And16And30And30() {
        let ran = hundredMinutes(401)
        XCTAssertEqual(ran.seconds, refusedAt)
        // A segment dropped without a request is counted as the refused one.
        XCTAssertEqual(ran.failed, batchCount)
        XCTAssertEqual(ran.failures, batchCount)
        XCTAssertEqual(ran.pending, 0)
    }

    func testA403AndA404PauseAsA401Does() {
        for status in [403, 404] {
            let ran = hundredMinutes(status)
            XCTAssertEqual(ran.seconds, refusedAt, "HTTP \(status)")
            XCTAssertEqual(ran.failed, batchCount, "HTTP \(status)")
            XCTAssertEqual(ran.pending, 0, "HTTP \(status)")
        }
    }

    func testA2xxAfterAPauseEndsTheBackoff() {
        let clock = ManualClock()
        let http = ClockedHTTP.sequence(clock, [401, 401, 200, 200, 401, 401])
        let transport = RecordingsTransport(url: url, token: "tok", transport: http, now: clock.now)
        for _ in 0..<27 {
            upload(transport)
            clock.advance(batchEveryMs)
        }
        XCTAssertEqual(http.seconds(to: url), [0, 60, 180, 190, 200, 260])
        XCTAssertEqual(transport.sentSegments, 2)
        XCTAssertEqual(transport.failedSegments, 25)
    }

    func testA400A413AndA422DropThatBatchOnly() {
        for status in [400, 413, 422] {
            let clock = ManualClock()
            let http = ClockedHTTP(clock) { _, _ in status }
            let transport = RecordingsTransport(url: url, token: "tok", transport: http, now: clock.now)
            for _ in 0..<3 {
                upload(transport)
                clock.advance(batchEveryMs)
            }
            XCTAssertEqual(http.seconds(to: url), [0, 10, 20], "HTTP \(status)")
            XCTAssertEqual(transport.failedSegments, 3, "HTTP \(status)")
        }
    }

    func testWhatIsQueuedBehindARefusedBatchIsDroppedWithIt() {
        let first = Locked(true)
        let http = HeldHTTP { _ in
            first.withValue { isFirst -> HTTPResult? in
                defer { isFirst = false }
                return isFirst ? nil : HTTPResult(statusCode: 401)
            }
        }
        let clock = ManualClock()
        let transport = RecordingsTransport(url: url, token: "tok", transport: http, now: clock.now)
        transport.send([segment("e1")])
        XCTAssertTrue(eventually { http.unanswered == 1 })
        transport.send([segment("e2")])
        transport.send([segment("e3")])
        XCTAssertEqual(transport.pending, 2)
        http.release(HTTPResult(statusCode: 401))
        XCTAssertTrue(completes { done in transport.flush(done) })
        XCTAssertEqual(http.requests.count, 1)
        XCTAssertEqual(transport.failedSegments, 3)
        XCTAssertEqual(transport.pending, 0)
    }

    func testARefusedEndpointDoesNotPauseAnother() {
        let other = URL(string: "https://other.test/api/recordings")!
        let clock = ManualClock()
        let http = ClockedHTTP(clock) { url, _ in url == other ? 200 : 401 }
        let refused = RecordingsTransport(url: url, token: "tok", transport: http, now: clock.now)
        let taken = RecordingsTransport(url: other, token: "tok", transport: http, now: clock.now)
        for _ in 0..<3 {
            upload(refused)
            upload(taken)
            clock.advance(batchEveryMs)
        }
        XCTAssertEqual(http.seconds(to: url), [0])
        XCTAssertEqual(http.seconds(to: other), [0, 10, 20])
        XCTAssertEqual(taken.sentSegments, 3)
    }

    /// The probe gets a 503 and is sent again as any batch is (here after a
    /// millisecond); the refusal of that attempt is the second in a row.
    func testAProbeThatGetsA503KeepsTheBackoffWhereItWas() {
        let clock = ManualClock()
        let http = ClockedHTTP.sequence(clock, [401, 503, 401])
        let transport = RecordingsTransport(url: url, token: "tok", transport: http, retryDelaysMs: [1, 1, 1],
                                            now: clock.now)
        upload(transport)
        clock.advance(60_000)
        transport.send([segment()])
        XCTAssertTrue(eventually { transport.failedSegments == 2 })
        XCTAssertEqual(http.seconds(to: url), [0, 60, 60])
        clock.advance(119_999)
        upload(transport)
        XCTAssertEqual(http.seconds(to: url), [0, 60, 60])
        XCTAssertEqual(transport.failedSegments, 3)
        clock.advance(1)
        upload(transport)
        XCTAssertEqual(http.seconds(to: url), [0, 60, 60, 180])
        XCTAssertEqual(transport.sentSegments, 1)
    }
}

// MARK: - The metrics

final class RefusedMetricsTests: XCTestCase {
    /// A recorder whose uploads are answered with `statuses` in turn, then
    /// 200, and when each one left, in seconds on the scheduler's clock.
    private func recorder(_ statuses: [Int], ioInline: Bool = true) -> (Recorded, Locked<[Int64]>) {
        let scheduler = ManualMetricsScheduler(ioInline: ioInline)
        let start = scheduler.nowMs
        let seconds = Locked<[Int64]>([])
        let made = makeRecorder(statuses: statuses, scheduler: scheduler, onSend: { _ in
            seconds.withValue { $0.append((scheduler.nowMs - start) / 1000) }
        })
        return (made, seconds)
    }

    /// One more measurement, uploaded as the flush timer would.
    private func upload(_ r: Recorded, final: Bool = false) {
        r.recorder.crash()
        r.recorder.flush(final: final)
    }

    private func waiting(_ r: Recorded) -> Int { r.store.get("metricsPending")?.array?.count ?? 0 }

    private func hundredMinutes(_ status: Int) -> (seconds: [Int64], waiting: Int) {
        let (r, seconds) = recorder(Array(repeating: status, count: batchCount))
        for _ in 0..<batchCount {
            upload(r)
            r.scheduler.advance(batchEveryMs)
        }
        return (seconds.value, waiting(r))
    }

    func testARefusedTokenIsAskedAgainAfter1MinuteThen2And4And8And16And30And30() {
        let ran = hundredMinutes(401)
        XCTAssertEqual(ran.seconds, refusedAt)
        XCTAssertEqual(ran.waiting, 0, "nothing is stored for a payload that is dropped")
    }

    func testA403AndA404PauseAsA401Does() {
        for status in [403, 404] {
            let ran = hundredMinutes(status)
            XCTAssertEqual(ran.seconds, refusedAt, "HTTP \(status)")
            XCTAssertEqual(ran.waiting, 0, "HTTP \(status)")
        }
    }

    func testA2xxAfterAPauseEndsTheBackoff() {
        let (r, seconds) = recorder([401, 401, 200, 200, 401, 401])
        for _ in 0..<27 {
            upload(r)
            r.scheduler.advance(batchEveryMs)
        }
        XCTAssertEqual(seconds.value, [0, 60, 180, 190, 200, 260])
    }

    func testA400A413AndA422DropThatPayloadOnly() {
        for status in [400, 413, 422] {
            let (r, seconds) = recorder([status, status, status])
            for _ in 0..<3 {
                upload(r)
                r.scheduler.advance(batchEveryMs)
            }
            XCTAssertEqual(seconds.value, [0, 10, 20], "HTTP \(status)")
            XCTAssertEqual(waiting(r), 0, "HTTP \(status)")
        }
    }

    func testARefusedEndpointDoesNotPauseAnother() {
        let (refused, refusedSeconds) = recorder([401])
        let (taken, takenSeconds) = recorder([])
        for _ in 0..<3 {
            upload(refused)
            upload(taken)
            refused.scheduler.advance(batchEveryMs)
            taken.scheduler.advance(batchEveryMs)
        }
        XCTAssertEqual(refusedSeconds.value, [0])
        XCTAssertEqual(takenSeconds.value, [0, 10, 20])
    }

    /// A payload that waits on disk for its one resend is not sent to an
    /// endpoint that refuses, and is not forgotten: it leaves after the
    /// first upload the server takes.
    func testAPayloadThatWaitsIsNotResentWhileTheEndpointIsPaused() {
        let (r, seconds) = recorder([0, 404])
        upload(r)
        XCTAssertEqual(waiting(r), 1)
        r.scheduler.advance(batchEveryMs)
        upload(r)
        XCTAssertEqual(seconds.value, [0, 10], "no resend after the 404")
        XCTAssertEqual(waiting(r), 1)
        r.scheduler.advance(60_000)
        upload(r)
        XCTAssertEqual(seconds.value, [0, 10, 70, 70], "the new payload, then the one that waited")
        XCTAssertEqual(r.decoded.resource(3)["traceway.retry"], .bool(true))
        XCTAssertEqual(waiting(r), 0)
    }

    /// Going to the background and a crash store the payload first, since
    /// the process may end: that write stays, the request is not made.
    func testAPayloadStoredAsTheAppLeavesIsKeptButNotSentDuringThePause() {
        let (r, seconds) = recorder([401])
        upload(r)
        r.scheduler.advance(batchEveryMs)
        upload(r, final: true)
        XCTAssertEqual(seconds.value, [0])
        XCTAssertEqual(waiting(r), 1)
        // Any other payload is dropped at once.
        upload(r)
        XCTAssertEqual(seconds.value, [0])
        XCTAssertEqual(waiting(r), 1)
        r.scheduler.advance(50_000)
        upload(r)
        XCTAssertEqual(seconds.value, [0, 60, 60], "the new payload, then the stored one")
        XCTAssertEqual(waiting(r), 0)
    }

    func testPayloadsOnTheUploadQueueBehindARefusedOneAreDropped() {
        let (r, seconds) = recorder([401], ioInline: false)
        for _ in 0..<3 { upload(r) }
        XCTAssertEqual(waiting(r), 3)
        r.scheduler.runIo()
        XCTAssertEqual(seconds.value, [0])
        XCTAssertEqual(waiting(r), 0)
        XCTAssertTrue(r.recorder.awaitUploads(timeoutMs: 0))
    }

    /// At a start the payloads an earlier run left are resent, one request
    /// each. The first is refused: the second is not sent, and still waits
    /// on disk.
    func testAtAStartTheResendsBehindARefusedOneStayOnDisk() {
        let (left, _) = recorder([0, 0])
        upload(left)
        upload(left)
        XCTAssertEqual(waiting(left), 2)
        let sent = Locked(0)
        let next = MetricsRecorder(
            settings: left.control.settings.activeMetrics,
            sessionId: { "session-b" },
            installationId: { "i" },
            resource: { [:] },
            send: { _ in sent.withValue { $0 += 1 }; return 401 },
            store: { left.store },
            scheduler: left.scheduler,
            deferUntilStart: true
        )
        next.start()
        next.stop()
        XCTAssertEqual(sent.value, 1)
        XCTAssertEqual(waiting(left), 1)
    }

    /// The upload after a pause is the probe. Without an answer it is kept
    /// for a resend as any payload is, and the refusal after it is the
    /// second in a row: two minutes.
    func testAProbeWithoutAnAnswerKeepsTheBackoffWhereItWas() {
        let (r, seconds) = recorder([401, 0, 401])
        for _ in 0..<20 {
            upload(r)
            r.scheduler.advance(batchEveryMs)
        }
        // Refused at 0, no answer at 60, refused at 70: nothing until 190,
        // where the server takes the payload and then the one from 60.
        XCTAssertEqual(seconds.value, [0, 60, 70, 190, 190])
        XCTAssertEqual(waiting(r), 0)
    }
}

// MARK: - The client

/// The senders as `TracewayClient` puts them together.
final class RefusedClientTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TracewayClient.resetForTesting()
    }

    override func tearDown() {
        TracewayClient.resetForTesting()
        super.tearDown()
    }

    func testAnAppWithARefusedTokenDoesNotAskWithEveryBatch() throws {
        let clock = ManualClock()
        let server = StatusServer { _ in 401 }
        var options = TracewayOptions(captureMetrics: false, remoteConfig: false)
        options.exportDelayMs = 50
        let client = try XCTUnwrap(Traceway.begin(
            token: "wrong", baseUrl: "https://traceway.example.com", options: options,
            overrides: TracewayTestOverrides(transport: server, deviceAttributes: ["os.name": "ios"],
                                             uptimeMs: clock.now)
        ))
        func logRequests() -> Int { server.requests.filter { $0.url.path == "/api/otel/v1/logs" }.count }
        Traceway.captureMessage("one")
        client.flush(timeout: 5)
        let first = logRequests()
        XCTAssertGreaterThanOrEqual(first, 1)
        // The clock stands still: the pause after the refusal does not end.
        for text in ["two", "three", "four"] {
            Traceway.captureMessage(text)
            client.flush(timeout: 5)
        }
        XCTAssertEqual(logRequests(), first, "the batches after the refusal are dropped without a request")
        clock.advance(60_000)
        Traceway.captureMessage("five")
        client.flush(timeout: 5)
        XCTAssertGreaterThan(logRequests(), first, "the first batch after the pause is sent")
    }

    /// With a disk an issue is written to the outbox before it is sent, so
    /// that it survives the app dying. During the pause it is not written
    /// there to wait: it is dropped as the other records are.
    func testAnIssueCapturedDuringThePauseIsNotWrittenToDisk() throws {
        let clock = ManualClock()
        let server = StatusServer { _ in 401 }
        let state = scratchDirectory(self).appendingPathComponent("traceway_v2")
        var options = TracewayOptions(captureMetrics: false, remoteConfig: false)
        options.exportDelayMs = 50
        let client = try XCTUnwrap(Traceway.begin(
            token: "wrong", baseUrl: "https://traceway.example.com", options: options,
            overrides: TracewayTestOverrides(transport: server, stateDirectory: state,
                                             deviceAttributes: ["os.name": "ios"], uptimeMs: clock.now)
        ))
        func logRequests() -> Int { server.requests.filter { $0.url.path == "/api/otel/v1/logs" }.count }
        func queued() -> [String] { fileNames(state.appendingPathComponent("outbox")).filter { $0.hasSuffix(".pb") } }
        Traceway.captureMessage("one")
        client.flush(timeout: 5)
        let first = logRequests()
        XCTAssertGreaterThanOrEqual(first, 1)
        // (The refused issue was deleted, as before.)
        let before = queued()
        for text in ["two", "three", "four"] {
            Traceway.captureMessage(text)
            client.flush(timeout: 5)
        }
        XCTAssertEqual(logRequests(), first)
        XCTAssertEqual(queued(), before, "nothing is written to disk for an issue that is dropped")
        clock.advance(60_000)
        Traceway.captureMessage("five")
        client.flush(timeout: 5)
        XCTAssertGreaterThan(logRequests(), first)
    }
}
