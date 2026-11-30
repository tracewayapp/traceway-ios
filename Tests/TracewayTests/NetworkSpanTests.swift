#if canImport(Darwin)
import Foundation
import XCTest
@testable import Traceway

/// Answers every request of the sessions it is installed in with 200 and a
/// short body: no request leaves the process.
private final class StubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "text/plain"])
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("ok".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A session delegate that is told when a task is over, as an app's own
/// networking layer is.
private final class CompletionDelegate: NSObject, URLSessionDataDelegate {
    let done = DispatchSemaphore(value: 0)

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        done.signal()
    }
}

/// The app's URLSession requests as spans, with the instrumentation
/// installed as `initialize` installs it: without looking through the
/// classes of the process for delegates. The three ways an app makes a
/// request are each a span: with a completion handler, through a session
/// delegate (its class is instrumented when the session's first task
/// resumes), and with `async` (the instrumentation gives the task a
/// delegate of its own, whose class the SDK hands to it). Runs on macOS and
/// the iOS Simulator.
final class NetworkSpanTests: XCTestCase {
    private var server: FakeServer!

    override func setUp() {
        super.setUp()
        TracewayClient.resetForTesting()
        server = FakeServer()
    }

    override func tearDown() {
        TracewayClient.resetForTesting()
        super.tearDown()
    }

    private func start() throws -> TracewayClient {
        NetworkInstrumentation.install()
        return try TracewayClient.start(
            token: "token", baseUrl: "https://traceway.example.com",
            options: TracewayOptions(recordAllSessions: true, exportDelayMs: 50),
            overrides: TracewayTestOverrides(transport: server, deviceAttributes: ["os.name": "ios"])
        )
    }

    private func session(delegate: URLSessionDelegate? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    private func url(_ name: String) throws -> URL {
        try XCTUnwrap(URL(string: "https://app.example.test/network-span/\(name)"))
    }

    /// Whether a span that names `marker` reaches the server.
    private func sentSpan(_ marker: String, _ client: TracewayClient) -> Bool {
        let needle = Data(marker.utf8)
        return eventually(timeout: 10) {
            // (The span is routed on the client's queue: waited for there.)
            client.onQueueSync {}
            client.flush(timeout: 1)
            return self.server.requests(to: "/api/otel/v1/traces").contains { request in
                var body = request.body
                if request.headers["Content-Encoding"] == "gzip", let plain = Gzip.decompress(body) { body = plain }
                return body.range(of: needle) != nil
            }
        }
    }

    func testARequestWithACompletionHandlerIsASpan() throws {
        let client = try start()
        let session = self.session()
        defer { session.invalidateAndCancel() }
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: try url("handler")) { _, _, _ in done.signal() }.resume()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success, "the request was answered")
        XCTAssertTrue(sentSpan("/network-span/handler", client))
    }

    func testARequestOfASessionWithADelegateIsASpan() throws {
        let client = try start()
        let delegate = CompletionDelegate()
        let session = self.session(delegate: delegate)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: try url("delegate")).resume()
        XCTAssertEqual(delegate.done.wait(timeout: .now() + 10), .success, "the delegate was told")
        XCTAssertTrue(sentSpan("/network-span/delegate", client))
    }

    /// Without the instrumentation's own task delegate among the classes it
    /// instruments, the span of an `async` request was begun and never
    /// ended (and never sent).
    func testAnAsyncRequestIsASpan() async throws {
        let client = try start()
        let unfinished = NetworkInstrumentation.unfinishedSpans
        let session = self.session()
        defer { session.invalidateAndCancel() }
        let target = try url("async")
        let (data, _) = try await session.data(from: target)
        XCTAssertEqual(data, Data("ok".utf8))
        XCTAssertTrue(sentSpan("/network-span/async", client), "no span for an async request")
        XCTAssertLessThanOrEqual(NetworkInstrumentation.unfinishedSpans, unfinished, "a span begun and not ended")
    }

    /// The instrumentation keeps the request of every task that resumes,
    /// whether it makes a span of it or not, until a delegate of the task's
    /// session is told the task is over. The SDK's own uploads are such
    /// tasks (every batch, every replay segment, every config poll): none
    /// of them stays there once it was answered.
    func testTheSDKsOwnUploadsLeaveNoRequestInTheInstrumentation() throws {
        _ = try start()
        let transport = URLSessionTransport(protocolClasses: [StubProtocol.self])
        defer { transport.session.invalidateAndCancel() }
        let before = try XCTUnwrap(NetworkInstrumentation.keptRequests,
                                   "this version of the instrumentation keeps its requests elsewhere")
        // The client's own server: the stub answers in its place.
        let logs = try XCTUnwrap(URL(string: "https://traceway.example.com/api/otel/v1/logs"))
        let answered = DispatchGroup()
        let statuses = Locked<[Int]>([])
        for _ in 0..<20 {
            answered.enter()
            transport.post(url: logs, headers: [:], body: Data("a batch".utf8), timeout: 10) { result in
                statuses.withValue { $0.append(result.statusCode) }
                answered.leave()
            }
        }
        XCTAssertEqual(answered.wait(timeout: .now() + 30), .success, "the uploads were answered")
        XCTAssertEqual(statuses.value, Array(repeating: 200, count: 20))
        // (The instrumentation hears of a task's end on the session's
        // delegate queue, a moment after the upload's own completion.)
        XCTAssertTrue(eventually(timeout: 10) { NetworkInstrumentation.keptRequests == before },
                      "requests kept: \(String(describing: NetworkInstrumentation.keptRequests)), before the uploads: \(before)")
    }

    /// The instrumentation's own delegate classes are found by name: a
    /// version that renames them must not lose the async spans unnoticed.
    func testTheInstrumentationsOwnDelegateClassesAreFound() {
        XCTAssertEqual(NetworkInstrumentation.ownDelegateClasses().count,
                       NetworkInstrumentation.ownDelegateClassNames.count)
    }

}
#endif
