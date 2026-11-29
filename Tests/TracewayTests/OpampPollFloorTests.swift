import Foundation
import XCTest
@testable import Traceway

/// Polls the server can cause have a floor: it cannot make the client poll
/// in a loop. (The floor of the polls attribute changes ask for is in
/// `ConfigRefreshFloorTests`.)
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
