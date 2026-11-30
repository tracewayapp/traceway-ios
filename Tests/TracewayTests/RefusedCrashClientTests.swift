// A crash while the server refuses the token, through a running client. The
// crash record is made as `captureFatalException` makes it, with
// OpenTelemetry's types, so like `TracewayClientTests` this file is not
// built into the iOS Simulator bundle (see project.yml).
import Foundation
import OpenTelemetryApi
import XCTest
@testable import Traceway

final class RefusedCrashClientTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TracewayClient.resetForTesting()
    }

    override func tearDown() {
        TracewayClient.resetForTesting()
        super.tearDown()
    }

    /// The write of a crash to disk is not held back by the pause: nothing
    /// is sent for it while the pause lasts, and it leaves with a drain
    /// after it (or at the next start).
    func testACrashDuringThePauseIsWrittenToDiskAndSentAfterIt() throws {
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
        func logRequests() -> [FakeServer.Request] { server.requests.filter { $0.url.path == "/api/otel/v1/logs" } }
        func queued() -> [String] { fileNames(state.appendingPathComponent("outbox")).filter { $0.hasSuffix(".pb") } }
        func crashes(_ request: FakeServer.Request) -> [String] {
            var body = request.body
            if request.headers["Content-Encoding"] == "gzip", let plain = Gzip.decompress(body) { body = plain }
            return Otlp.logs(body).filter { $0.attributes["traceway.crash"] == "true" }
                .compactMap { $0.attributes["exception.type"] }
        }
        Traceway.captureMessage("one")
        client.flush(timeout: 5)
        let first = logRequests().count
        XCTAssertGreaterThanOrEqual(first, 1)
        let before = queued().count
        // What an uncaught NSException emits (`captureFatalException`).
        client.onQueueSync {
            client.emit(eventName: Events.exception, severity: .fatal, attributes: [
                "exception.type": .string("NSInvalidArgumentException"),
                "exception.escaped": .bool(true),
                "traceway.crash": .bool(true),
            ])
        }
        client.flush(timeout: 5)
        XCTAssertEqual(queued().count, before + 1, "the crash is on disk")
        XCTAssertEqual(logRequests().count, first, "and nothing was sent for it")
        // The first request after a pause is the probe, whichever batch it
        // is: a record the flush itself makes, or the crash from disk.
        func crashSent() -> Bool { logRequests().contains { crashes($0) == ["NSInvalidArgumentException"] } }
        var pauseMs: Int64 = 60_000
        for _ in 0..<5 where !crashSent() {
            clock.advance(pauseMs)
            client.flush(timeout: 5)
            pauseMs *= 2
        }
        XCTAssertTrue(crashSent())
        XCTAssertLessThanOrEqual(queued().count, before, "refused again: that batch is deleted, as before")
    }
}
