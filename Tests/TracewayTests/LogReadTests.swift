import Foundation
import XCTest
@testable import Traceway

/// When the unified log is read. Written against the API 2.1.0 has, so it
/// also runs against it (CI/red-on-main.txt).
final class LogReadTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TracewayClient.resetForTesting()
    }

    override func tearDown() {
        TracewayClient.resetForTesting()
        super.tearDown()
    }

    func testGoingToTheBackgroundReadsTheUnifiedLog() throws {
        let source = FakeOSLogSource()
        var options = TracewayOptions(remoteConfig: false)
        options.exportDelayMs = 50
        let client = try TracewayClient.start(
            token: "token",
            baseUrl: "https://traceway.example.com",
            options: options,
            overrides: TracewayTestOverrides(logExporter: MemoryLogExporter(), transport: FakeServer(),
                                             osLogSource: source)
        )
        source.add("checkout opened", at: Date())
        let reads = source.reads
        // The app may be killed in the background: what it logged since the
        // last read is read now, not only when the next minute is up.
        let paused = expectation(description: "paused")
        client.appPaused { paused.fulfill() }
        wait(for: [paused], timeout: 5)
        XCTAssertGreaterThan(source.reads, reads)
    }
}
