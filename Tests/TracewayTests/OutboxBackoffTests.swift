import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import Traceway

/// The outbox while the server fails: it keeps to its backoff whatever asks
/// for a drain (a captured issue, a return to the foreground, a flush), and
/// one batch the server keeps failing does not hold the batches behind it.
final class OutboxBackoffTests: XCTestCase {
    private let logsURL = URL(string: "https://traceway.test/api/otel/v1/logs")!
    private let tracesURL = URL(string: "https://traceway.test/api/otel/v1/traces")!

    private func outbox(_ dir: URL, _ http: FakeHTTP) -> Outbox {
        let outbox = Outbox(
            directory: dir,
            destinations: [
                "logs": OtlpDestination(url: logsURL, headers: [:]),
                "traces": OtlpDestination(url: tracesURL, headers: [:]),
            ],
            transport: http
        )
        outbox.claim()
        addTeardownBlock { outbox.dispose() }
        return outbox
    }

    private func drained(_ outbox: Outbox) -> Bool {
        completes(within: 5) { done in outbox.drain(completion: done) }
    }

    private func bodies(_ http: FakeHTTP) -> [String] {
        http.requests.map { String(decoding: $0.plain, as: UTF8.self) }
    }

    /// Every issue, foreground and flush asks for a drain: during an outage
    /// they must not each send the failing batch again.
    func testADrainAskedForWhileBackingOffSendsNothing() {
        let http = FakeHTTP { _ in HTTPResult(statusCode: 503) }
        let outbox = outbox(scratchDirectory(self), http)
        outbox.add(kind: "logs", body: Data("one".utf8), gzipped: false)
        XCTAssertTrue(drained(outbox))
        XCTAssertEqual(http.requests.count, 1)
        for _ in 0..<5 { XCTAssertTrue(drained(outbox)) }
        XCTAssertEqual(http.requests.count, 1, "five more drains inside the backoff")
        XCTAssertEqual(outbox.pendingCount, 1)
    }

    /// A batch the server answers 503 to every time (it cannot process it)
    /// is the first in the queue; the batches queued after it still leave.
    func testABatchThatKeepsFailingDoesNotHoldTheBatchesBehindIt() {
        let http = FakeHTTP { request in
            HTTPResult(statusCode: String(decoding: request.body, as: UTF8.self) == "poison" ? 503 : 200)
        }
        let outbox = outbox(scratchDirectory(self), http)
        outbox.add(kind: "logs", body: Data("poison".utf8), gzipped: false)
        outbox.add(kind: "logs", body: Data("two".utf8), gzipped: false)
        outbox.add(kind: "logs", body: Data("three".utf8), gzipped: false)
        XCTAssertTrue(drained(outbox))
        // The others go once the backoff of the failure is over (10 s).
        XCTAssertTrue(eventually(timeout: 14) { Set(self.bodies(http)).isSuperset(of: ["two", "three"]) },
                      "sent: \(bodies(http))")
        XCTAssertTrue(eventually { outbox.pendingCount == 1 })
        XCTAssertLessThanOrEqual(bodies(http).filter { $0 == "poison" }.count, 2)
    }

    /// 429 says "not now": the live export does not try twice more within
    /// 1.2 s; the batch waits in the outbox.
    func testAThrottledLiveExportIsNotRetriedAtOnce() {
        let http = FakeHTTP { _ in HTTPResult(statusCode: 429, headers: ["retry-after": "30"]) }
        let outbox = outbox(scratchDirectory(self), http)
        let client = OutboxHTTPClient(kind: "logs", outbox: outbox, transport: http)
        var request = URLRequest(url: logsURL)
        request.httpBody = Data("batch".utf8)
        XCTAssertTrue(completes(within: 5) { done in client.send(request: request) { _ in done() } })
        XCTAssertEqual(http.requests.count, 1)
        XCTAssertEqual(outbox.pendingCount, 1)
        // The outbox waits as long as the server asked.
        XCTAssertTrue(drained(outbox))
        XCTAssertEqual(http.requests.count, 1)
    }
}
