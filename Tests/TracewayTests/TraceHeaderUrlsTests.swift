import Foundation
import XCTest
@testable import Traceway

/// `propagateTraceHeaderUrls`: an entry that names a host sends the
/// `traceparent` header to that host only. Asked of the client, where the
/// URLSession instrumentation asks for each request.
final class TraceHeaderUrlsTests: XCTestCase {
    /// Whether a request to `url` carries the header with `entry` as the
    /// only one listed. (A client that is not started: the answer reads
    /// only its options and endpoints.)
    private func propagates(_ entry: String, _ url: String) throws -> Bool {
        let client = try TracewayClient(token: "token", baseUrl: "https://traceway.example.com",
                                        options: TracewayOptions(propagateTraceHeaderUrls: [entry]))
        return client.propagatesTrace(to: url)
    }

    private func check(_ entry: String, _ cases: [(url: String, matches: Bool)],
                       file: StaticString = #filePath, line: UInt = #line) throws {
        for (url, matches) in cases {
            XCTAssertEqual(try propagates(entry, url), matches, "entry \(entry), request \(url)", file: file, line: line)
        }
    }

    func testAnEntryThatNamesAHostMatchesThatHostOnly() throws {
        try check("https://api.example.com", [
            ("https://api.example.com", true),
            ("https://api.example.com/x", true),
            ("https://api.example.com?x=1", true),
            ("https://api.example.com#top", true),
            ("https://api.example.com:8443/x", true),
            ("https://api.example.com:8443", true),
            ("https://API.example.com/x", true),
            ("HTTPS://api.example.com/x", true),
            ("https://api.example.com.other.net/x", false),
            ("https://api.example.com@other.host/x", false),
            ("https://api.example.com:pass@other.host/x", false),
            ("https://api.example.com:443@other.host/x", false),
            ("https://api.example.community/x", false),
            ("https://api.example.com-other.net/x", false),
            ("https://api.example.com:8443x/x", false),
            ("https://api.example.com:/x", false),
            ("http://api.example.com/x", false),
            ("https://api.example.co", false),
        ])
    }

    func testAnEntryWithAPathIsAPrefixOnItsHost() throws {
        try check("https://api.example.com/", [
            ("https://api.example.com/x", true),
            ("https://API.Example.com/x", true),
            ("https://api.example.com", false),
            ("https://api.example.com.other.net/", false),
            ("https://api.example.com:8443/x", false),
        ])
        // A path prefix on the right host; the path compares as written.
        try check("https://api.example.com/v1", [
            ("https://api.example.com/v1/users", true),
            ("https://api.example.com/v1beta", true),
            ("https://API.EXAMPLE.COM/v1", true),
            ("https://api.example.com/V1/users", false),
            ("https://api.example.com.other.net/v1/users", false),
        ])
        try check("https://api.example.com?key=", [
            ("https://api.example.com?key=1", true),
            ("https://api.example.com?KEY=1", false),
        ])
    }

    func testAnEntryWithAPortNamesThatPort() throws {
        try check("https://api.example.com:8443", [
            ("https://api.example.com:8443/x", true),
            ("https://api.example.com:8443", true),
            ("https://api.example.com:8443?x=1", true),
            ("https://api.example.com:84430/x", false),
            ("https://api.example.com:8443@h/", false),
            ("https://api.example.com:8443:1/x", false),
            ("https://api.example.com/x", false),
        ])
        // The brackets of an IPv6 host are not a port.
        try check("http://[::1]", [
            ("http://[::1]/x", true),
            ("http://[::1]:8080/x", true),
            ("http://[::1]1/x", false),
        ])
        try check("http://[::1]:8080", [
            ("http://[::1]:8080/x", true),
            ("http://[::1]:8080:1/x", false),
            ("http://[::1]:80801/x", false),
        ])
    }

    func testTheSchemeAndTheHostCompareWithoutRegardToCase() throws {
        try check("HTTPS://API.EXAMPLE.COM", [
            ("https://api.example.com/x", true),
            ("https://api.example.com.other.net/x", false),
        ])
        try check("HTTPS://API.EXAMPLE.COM/V1", [
            ("https://api.example.com/V1/users", true),
            ("https://api.example.com/v1/users", false),
        ])
    }

    func testAnEntryThatNamesNoHostStaysAPlainPrefix() throws {
        try check("https://", [
            ("https://api.example.com/x", true),
            ("https://other.host/", true),
            ("http://api.example.com/x", false),
        ])
        try check("http", [
            ("https://api.example.com/x", true),
            ("http://other.host/", true),
            ("ftp://other.host/", false),
        ])
        try check("", [("https://api.example.com/x", true)])
    }

    /// The SDK's own requests carry no header, whatever is listed.
    func testTheSDKsOwnRequestsCarryNoHeader() throws {
        try check("https://traceway.example.com", [
            ("https://traceway.example.com/api/otel/v1/logs", false),
            ("https://traceway.example.com/api/recordings", false),
            ("https://traceway.example.com/api/users", true),
        ])
    }

    func testAnyEntryOfTheListMayMatch() throws {
        let client = try TracewayClient(
            token: "token", baseUrl: "https://traceway.example.com",
            options: TracewayOptions(propagateTraceHeaderUrls: ["https://api.example.com", "https://cdn.example.net/v2/"])
        )
        XCTAssertTrue(client.propagatesTrace(to: "https://api.example.com/x"))
        XCTAssertTrue(client.propagatesTrace(to: "https://cdn.example.net/v2/a.png"))
        XCTAssertFalse(client.propagatesTrace(to: "https://cdn.example.net/v1/a.png"))
        XCTAssertFalse(client.propagatesTrace(to: "https://cdn.example.net.other.host/v2/a.png"))
        XCTAssertFalse(try propagates("https://api.example.com", ""))
    }
}
