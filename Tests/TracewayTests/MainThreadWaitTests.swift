import Foundation
import XCTest
@testable import Traceway

/// A server that never answers: every request waits for its timeout.
final class StalledServer: HTTPTransport {
    private let lock = NSLock()
    private var count = 0

    var requests: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    func post(url: URL, headers: [String: String], body: Data, timeout: TimeInterval,
              completion: @escaping (HTTPResult) -> Void) {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

/// Holds the thread that makes the first request (the client's queue,
/// while it starts) until `open` is called, the way slow storage or a busy
/// device holds it; then answers everything.
final class GatedServer: HTTPTransport {
    private let gate = DispatchSemaphore(value: 0)
    private let inner = FakeServer()
    private let waited = Locked(false)
    private let timedOut = Locked(false)

    /// Whether the first request gave up waiting for `open`: its caller
    /// was held for as long as the request's thread.
    var gaveUp: Bool { timedOut.value }
    var requests: [FakeServer.Request] { inner.requests }

    func open() { gate.signal() }

    func post(url: URL, headers: [String: String], body: Data, timeout: TimeInterval,
              completion: @escaping (HTTPResult) -> Void) {
        // The OpAMP poll is made on the client's queue, inside its start.
        let first = url.path.hasSuffix("/opamp") && waited.withValue { seen -> Bool in
            defer { seen = true }
            return !seen
        }
        if first, gate.wait(timeout: .now() + 3) == .timedOut { timedOut.value = true }
        inner.post(url: url, headers: headers, body: body, timeout: timeout, completion: completion)
    }
}

/// What the SDK makes its caller wait for. `initialize`, the getters and
/// `shutdown` are called on the app's main thread: they must not wait for
/// the SDK's queue, storage or the network longer than the SDK says.
final class MainThreadWaitTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TracewayClient.resetForTesting()
    }

    override func tearDown() {
        TracewayClient.shared?.killForTesting()
        TracewayClient.resetForTesting()
        super.tearDown()
    }

    /// `asAnApp`: `start` returns as `Traceway.initialize` does in an app,
    /// while the client still starts; otherwise once it has, as tests want.
    private func start(_ transport: HTTPTransport, asAnApp: Bool = false,
                       options: TracewayOptions = TracewayOptions(exportDelayMs: 50)) throws -> TracewayClient {
        try TracewayClient.start(
            token: "token", baseUrl: "https://traceway.example.com",
            options: options,
            overrides: TracewayTestOverrides(transport: transport,
                                             deviceAttributes: ["os.name": "ios", "device.model": "iPhone15,2"],
                                             waitsForStart: !asAnApp)
        )
    }

    private func sent(_ text: String, to server: GatedServer, path: String = "/api/otel/v1/logs") -> Bool {
        let needle = Data(text.utf8)
        return server.requests.filter { $0.url.path == path }.contains { request in
            var body = request.body
            if request.headers["Content-Encoding"] == "gzip", let plain = Gzip.decompress(body) { body = plain }
            return body.range(of: needle) != nil
        }
    }

    // MARK: - initialize

    /// The client's queue is held while it starts (its first request waits
    /// for the gate). `initialize` returns without waiting for it.
    func testInitializeDoesNotWaitForTheClientsQueue() throws {
        let server = GatedServer()
        let client = try start(server, asAnApp: true)
        // Only now may the queue go on. (Waited for on the queue itself,
        // not for a time.)
        server.open()
        client.onQueueSync {}
        XCTAssertFalse(server.requests.isEmpty, "the client started once its queue was free")
        XCTAssertFalse(server.gaveUp, "initialize returned only once the client's queue was free")
    }

    /// Nothing recorded right after `initialize` is lost, though the client
    /// is still starting when it is recorded.
    func testWhatIsRecordedWhileTheClientStartsIsSent() throws {
        let server = GatedServer()
        let client = try start(server, asAnApp: true)
        Traceway.setAttribute("user.id", "u-42")
        Traceway.captureMessage("recorded while starting")
        Traceway.captureException(NSError(domain: "launch", code: 7))
        server.open()
        // The start, then what was recorded, in order, on the client's queue.
        client.onQueueSync {}
        XCTAssertTrue(eventually(timeout: 10) {
            client.flush(timeout: 1)
            return self.sent("recorded while starting", to: server) && self.sent("launch", to: server)
        })
        XCTAssertTrue(sent("u-42", to: server))
    }

    /// The tracer is there from the first moment: an interaction (or a
    /// request) begun while the client still starts is a real span, sent
    /// under the client's whole resource once it has started.
    func testASpanBegunWhileTheClientStartsIsSentUnderTheClientsResource() throws {
        let server = GatedServer()
        let client = try start(server, asAnApp: true,
                               options: TracewayOptions(recordAllSessions: true, exportDelayMs: 50))
        let interaction = client.startInteraction("launch-interaction")
        XCTAssertFalse(server.gaveUp, "starting a span waited for the client's queue")
        interaction.end()
        server.open()
        let traces = "/api/otel/v1/traces"
        XCTAssertTrue(eventually(timeout: 10) {
            client.flush(timeout: 1)
            return self.sent("launch-interaction", to: server, path: traces)
        })
        XCTAssertTrue(sent(client.instanceId, to: server, path: traces), "service.instance.id")
        XCTAssertTrue(sent("iPhone15,2", to: server, path: traces), "the device")
    }

    /// The getters answer right after `initialize` as they did when it
    /// returned only after the start: with the session and the installation.
    func testTheGettersAnswerRightAfterInitialize() throws {
        let server = GatedServer()
        let client = try start(server, asAnApp: true)
        XCTAssertFalse(server.gaveUp)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { server.open() }
        XCTAssertNotNil(client.currentSessionId)
        XCTAssertEqual(client.instanceId.count, 36)
        XCTAssertNotEqual(client.instanceId, "00000000-0000-0000-0000-000000000000")
    }

    // MARK: - Getters

    /// Once started, reading the session or the installation id does not
    /// wait behind what the client's queue is doing.
    func testTheGettersDoNotWaitForTheClientsQueue() throws {
        let client = try start(FakeServer())
        let session = try XCTUnwrap(client.currentSessionId)
        let instance = client.instanceId
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let gaveUp = Locked(false)
        client.queue.async {
            entered.signal()
            if release.wait(timeout: .now() + 3) == .timedOut { gaveUp.value = true }
        }
        entered.wait()
        XCTAssertEqual(client.currentSessionId, session)
        XCTAssertEqual(client.instanceId, instance)
        release.signal()
        client.queue.sync {}
        XCTAssertFalse(gaveUp.value, "the getters waited for the client's queue")
    }

    // MARK: - shutdown

    /// `shutdown` on the main thread with a network that does not answer
    /// waits as long as `flush` does there (2 s), not 10 s.
    func testShutdownOnTheMainThreadWaitsNoLongerThanAFlush() throws {
        guard Thread.isMainThread else { throw XCTSkip("the test runs off the main thread here") }
        let server = StalledServer()
        let client = try start(server)
        Traceway.captureMessage("never delivered")
        client.onQueueSync {}
        let started = DispatchTime.now()
        client.shutdown()
        let waited = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
        // No upper bound on the time, which a runner that stalls makes
        // wrong. `shutdown` is back though nothing was answered, and it was
        // its limit that ended the wait, not the stop (a lower bound: a slow
        // runner only adds to it). The limit is `flush`'s there.
        XCTAssertGreaterThan(server.requests, 0, "the last flush had the network to wait for")
        XCTAssertGreaterThanOrEqual(waited, TracewayClient.mainThreadFlushLimit - 0.1, "shutdown waited for its limit")
        XCTAssertEqual(TracewayClient.waitLimit(10, onMainThread: true), TracewayClient.mainThreadFlushLimit)
        XCTAssertEqual(TracewayClient.waitLimit(10, onMainThread: false), 10)
        // The SDK is off for the app, though the client still finishes.
        XCTAssertNil(TracewayClient.shared)
        client.killForTesting()
    }
}
