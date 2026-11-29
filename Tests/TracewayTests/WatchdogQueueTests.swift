import Foundation
import XCTest
@testable import Traceway

/// Counts where timers are asked for; none of them fires.
private final class RecordingScheduler: MetricsScheduler {
    let watchdogTimers = Locked(0)
    let otherTimers = Locked<[Int64]>([])

    func now() -> Int64 { Clock.nowMs() }

    func schedule(afterMs delayMs: Int64, _ task: @escaping () -> Void) -> MetricsCancellable {
        otherTimers.withValue { $0.append(delayMs) }
        return DispatchWorkItem {}
    }

    func io(_ task: @escaping () -> Void) {
        DispatchQueue.global().async(execute: task)
    }

    func scheduleWatchdog(afterMs delayMs: Int64, _ task: @escaping () -> Void) -> MetricsCancellable {
        watchdogTimers.withValue { $0 += 1 }
        return DispatchWorkItem {}
    }
}

/// A platform side that does nothing but take the watchdog's probes.
private final class QuietHost: VitalsHost {
    func install(_ vitals: AppVitals) {}
    func uninstall() {}
    func requestDraw() {}
    func cancelDraw() {}
    func postToMain(_ task: @escaping () -> Void) -> Bool { true }
    func checkLaunch(_ result: @escaping (LaunchInfo) -> Void) {}
    func debuggerAttached() -> Bool { false }
}

/// The hang watchdog has to tick while the app is busy: that is when the
/// main thread hangs. Its ticks are scheduled apart from the metrics
/// timers, on a queue that is not the first to wait for a processor.
final class WatchdogQueueTests: XCTestCase {
    override func setUp() {
        super.setUp()
        TracewayClient.resetForTesting()
    }

    override func tearDown() {
        TracewayClient.resetForTesting()
        super.tearDown()
    }

    func testTheHangWatchdogTicksOnTheSchedulersWatchdogTimer() throws {
        let scheduler = RecordingScheduler()
        _ = try TracewayClient.start(
            token: "token", baseUrl: "https://traceway.example.com",
            options: TracewayOptions(exportDelayMs: 50),
            overrides: TracewayTestOverrides(transport: FakeServer(), deviceAttributes: ["os.name": "ios"],
                                             metricsScheduler: scheduler, vitalsHost: QuietHost())
        )
        XCTAssertEqual(scheduler.watchdogTimers.value, 1, "the watchdog's next tick")
        XCTAssertFalse(scheduler.otherTimers.value.contains(500), "a watchdog tick among the metrics timers")
    }

    #if canImport(Darwin)
    func testTheWatchdogsTimerRunsAboveTheMetricsTimersPriority() {
        let scheduler = DispatchMetricsScheduler()
        let watchdog = Locked<UInt32>(0)
        let metrics = Locked<UInt32>(0)
        let done = DispatchGroup()
        done.enter()
        done.enter()
        _ = scheduler.scheduleWatchdog(afterMs: 1) {
            watchdog.value = qos_class_self().rawValue
            done.leave()
        }
        _ = scheduler.schedule(afterMs: 1) {
            metrics.value = qos_class_self().rawValue
            done.leave()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(watchdog.value, QOS_CLASS_USER_INITIATED.rawValue)
        XCTAssertEqual(metrics.value, QOS_CLASS_UTILITY.rawValue)
    }
    #endif
}
