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

    private func start(_ transport: HTTPTransport) throws -> TracewayClient {
        try TracewayClient.start(
            token: "token", baseUrl: "https://traceway.example.com",
            options: TracewayOptions(exportDelayMs: 50),
            overrides: TracewayTestOverrides(transport: transport,
                                             deviceAttributes: ["os.name": "ios", "device.model": "iPhone15,2"])
        )
    }

    private func sent(_ text: String, to server: GatedServer) -> Bool {
        let needle = Data(text.utf8)
        return server.requests.filter { $0.url.path == "/api/otel/v1/logs" }.contains { request in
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
        _ = try start(server)
        // Only now may the queue go on.
        server.open()
        XCTAssertTrue(eventually { !server.requests.isEmpty })
        XCTAssertFalse(server.gaveUp, "initialize returned only once the client's queue was free")
    }

    /// Nothing recorded right after `initialize` is lost, though the client
    /// is still starting when it is recorded.
    func testWhatIsRecordedWhileTheClientStartsIsSent() throws {
        let server = GatedServer()
        let client = try start(server)
        Traceway.setAttribute("user.id", "u-42")
        Traceway.captureMessage("recorded while starting")
        Traceway.captureException(NSError(domain: "launch", code: 7))
        server.open()
        XCTAssertTrue(eventually(timeout: 10) {
            client.flush(timeout: 1)
            return self.sent("recorded while starting", to: server) && self.sent("launch", to: server)
        })
        XCTAssertTrue(sent("u-42", to: server))
    }

    /// The getters answer right after `initialize` as they did when it
    /// returned only after the start: with the session and the installation.
    func testTheGettersAnswerRightAfterInitialize() throws {
        let server = GatedServer()
        let client = try start(server)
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
        let client = try start(StalledServer())
        Traceway.captureMessage("never delivered")
        client.onQueueSync {}
        let started = DispatchTime.now()
        client.shutdown()
        let waited = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
        XCTAssertLessThan(waited, TracewayClient.mainThreadFlushLimit + 1.5, "shutdown held the main thread")
    }
}
