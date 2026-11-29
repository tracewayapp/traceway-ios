import Foundation
import XCTest
@testable import Traceway

/// Polls the server can cause, or the app with attributes that change
/// often, have a floor: neither makes the client poll in a loop.
final class OpampPollFloorTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.opamp-floor")

    /// A server that asks for the full state in every answer (it cannot
    /// evaluate the client): the client answers at once, a few times, then
    /// keeps to its interval.
    func testAServerThatAlwaysAsksForTheFullStateIsNotPolledInALoop() {
        let http = FakeHTTP { _ in
            HTTPResult(statusCode: 200, body: Data(encodeServerToAgent(flags: serverFlagReportFullState)))
        }
        let client = OpampClient(
            endpoint: URL(string: "https://traceway.test/api/otel/v1/opamp")!,
            headers: [:],
            instanceUid: Ids.randomBytes(16),
            capabilities: 0,
            customCapabilities: [],
            describe: { AgentDescription(identifying: [:], nonIdentifying: [:]) },
            onRemoteConfig: { _ in .applied },
            transport: http,
            queue: queue
        )
        queue.sync { client.start() }
        addTeardownBlock { self.queue.sync { client.stop() } }
        Thread.sleep(forTimeInterval: 1)
        XCTAssertLessThanOrEqual(http.requests.count, 3, "polls in one second")
    }

    /// An attribute that changes all the time (a cart count, the item on
    /// screen) asks the server again 2 s after each change: twice a minute
    /// at most, not every 2 s for as long as it changes.
    func testAnAttributeThatKeepsChangingIsNotAPollEveryTwoSeconds() throws {
        TracewayClient.resetForTesting()
        addTeardownBlock { TracewayClient.resetForTesting() }
        let server = FakeServer()
        let client = try TracewayClient.start(
            token: "token", baseUrl: "https://traceway.example.com",
            options: TracewayOptions(exportDelayMs: 50),
            overrides: TracewayTestOverrides(transport: server, deviceAttributes: ["os.name": "ios"])
        )
        func polls() -> Int { server.requests(to: "/api/otel/v1/opamp").count }
        XCTAssertTrue(eventually(timeout: 4) { polls() == 1 }, "the start's poll")
        // The first changes are reported 2 s later, each.
        client.setAttribute("user.id", "u-42")
        XCTAssertTrue(eventually(timeout: 4) { polls() == 2 })
        client.setAttribute("cart.items", "1")
        XCTAssertTrue(eventually(timeout: 4) { polls() == 3 })
        for count in 2...12 {
            client.setAttribute("cart.items", "\(count)")
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTAssertEqual(polls(), 3, "eleven more changes in 3 s")
    }

    /// A server that offers a config with another hash in every answer.
    func testAConfigThatChangesInEveryAnswerIsNotPolledInALoop() {
        let lock = NSLock()
        var n = 0
        let http = FakeHTTP { _ in
            lock.lock(); n += 1; let hash = n; lock.unlock()
            let config = RemoteConfig(
                configMap: ["traceway": AgentConfigObject(body: Array("{}".utf8), contentType: "application/json")],
                configHash: Array("h\(hash)".utf8)
            )
            return HTTPResult(statusCode: 200, body: Data(encodeServerToAgent(remoteConfig: config)))
        }
        let client = OpampClient(
            endpoint: URL(string: "https://traceway.test/api/otel/v1/opamp")!,
            headers: [:],
            instanceUid: Ids.randomBytes(16),
            capabilities: 0,
            customCapabilities: [],
            describe: { AgentDescription(identifying: [:], nonIdentifying: [:]) },
            onRemoteConfig: { _ in .applied },
            transport: http,
            queue: queue
        )
        queue.sync { client.start() }
        addTeardownBlock { self.queue.sync { client.stop() } }
        Thread.sleep(forTimeInterval: 1)
        XCTAssertLessThanOrEqual(http.requests.count, 3, "polls in one second")
    }
}
