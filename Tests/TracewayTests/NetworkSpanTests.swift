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
/// classes of the process for delegates. A request with a completion
/// handler is a span, and so is one of a session with a delegate (its class
/// is instrumented when the session's first task resumes). Runs on macOS
/// and the iOS Simulator.
///
/// CI runs this class a second time in a process of its own with
/// `TRACEWAY_URLSESSION_CLASS_SCAN=1`: there the instrumentation looks
/// through every class, as it does by itself, so the two runs show what the
/// scan would add.
final class NetworkSpanTests: XCTestCase {
    private var server: FakeServer!

    /// Whether this process installs the instrumentation with its class scan.
    private static let scans = ProcessInfo.processInfo.environment["TRACEWAY_URLSESSION_CLASS_SCAN"] == "1"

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
        NetworkInstrumentation.install(scanningEveryClass: NetworkSpanTests.scans)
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

    /// An `async` request is answered with the instrumentation installed.
    /// Its span is an open item: with opentelemetry-swift 2.6.0 on this OS
    /// none reaches the server (see the note this test prints, in both of
    /// CI's runs), so that part is an expected failure until it does.
    func testAnAsyncRequestIsAnsweredAndItsSpanIsExpected() async throws {
        let client = try start()
        let session = self.session()
        defer { session.invalidateAndCancel() }
        let target = try url("async")
        let (data, _) = try await session.data(from: target)
        XCTAssertEqual(data, Data("ok".utf8))
        let sent = sentSpan("/network-span/async", client)
        print("NETWORK_SPAN_NOTE class scan: \(NetworkSpanTests.scans), async span sent: \(sent), "
            + "spans begun and not ended: \(NetworkInstrumentation.unfinishedSpans)")
        XCTExpectFailure("the span of an async request", options: XCTExpectedFailure.Options.nonStrict()) {
            XCTAssertTrue(sent, "no span for an async request")
        }
    }

    /// With the class scan: the classes that implement the completion
    /// callback themselves, which the scan instruments and the default
    /// installation does not (session delegates apart).
    func testNoteTheDelegateClassesAScanFinds() throws {
        guard NetworkSpanTests.scans else { throw XCTSkip("only in the run with the class scan") }
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:didCompleteWithError:))
        let count = Int(objc_getClassList(nil, 0))
        guard count > 0 else { return }
        let buffer = UnsafeMutablePointer<AnyClass>.allocate(capacity: count)
        defer { buffer.deallocate() }
        let filled = Int(objc_getClassList(AutoreleasingUnsafeMutablePointer<AnyClass>(buffer), Int32(count)))
        var names: [String] = []
        for index in 0..<min(count, filled) {
            let cls: AnyClass = buffer[index]
            var methods: UInt32 = 0
            guard let list = class_copyMethodList(cls, &methods) else { continue }
            for position in 0..<Int(methods) where method_getName(list[position]) == selector {
                names.append(NSStringFromClass(cls))
                break
            }
            free(list)
        }
        print("NETWORK_SPAN_NOTE \(names.count) of \(filled) classes implement didCompleteWithError: "
            + names.sorted().prefix(120).joined(separator: ", "))
    }
}
#endif
