import XCTest
import UIKit
import ObjectiveC
import MachO
@testable import Traceway

// TEMPORARY (release review, round 1): measurements and confirmations that
// need UIKit and the Simulator. Each prints lines that start with
// RR_PROBE; the confirmed ones become tests with the fixes.

/// Runs first in the bundle (class names sort): the first real
/// `Traceway.initialize` of the process, as an app's launch makes it.
final class AAStartProbeTests: XCTestCase {
    private func ms(_ from: UInt64) -> Double {
        let now = DispatchTime.now().uptimeNanoseconds
        return now > from ? Double(now - from) / 1e6 : 0
    }

    func testAAColdInitializeTimings() {
        guard TracewayClient.shared == nil, !TracewayClient.everStarted else {
            print("RR_PROBE start skipped: a client was started before")
            return
        }
        let classes = objc_getClassList(nil, 0)
        let images = _dyld_image_count()
        StartProbe.begin()
        let began = DispatchTime.now().uptimeNanoseconds
        let client = Traceway.initialize(token: "probe-token", baseUrl: "http://127.0.0.1:9",
                                         options: TracewayOptions(version: "probe"))
        let total = ms(began)
        let marks = StartProbe.end()
        print(String(format: "RR_PROBE start total_ms=%.2f main=%d objc_classes=%d dyld_images=%d started=%d",
                     total, Thread.isMainThread ? 1 : 0, Int(classes), Int(images), client == nil ? 0 : 1))
        for mark in marks {
            print(String(format: "RR_PROBE start step_ms=%8.2f thread=%@ %@", mark.ms, mark.main ? "main" : "queue", mark.name))
        }

        // What the classes of the app's own images (the executable, its
        // frameworks, the test bundle) cost to list and read, against every
        // class of the process.
        let bundle = Bundle.main.bundlePath
        var appImages = 0, appClasses = 0, withMethods = 0
        let listed = DispatchTime.now().uptimeNanoseconds
        for index in 0..<_dyld_image_count() {
            guard let raw = _dyld_get_image_name(index) else { continue }
            guard String(cString: raw).hasPrefix(bundle) else { continue }
            appImages += 1
            var count: UInt32 = 0
            guard let names = objc_copyClassNamesForImage(raw, &count) else { continue }
            for i in 0..<Int(count) {
                guard let cls = objc_lookUpClass(names[i]) else { continue }
                appClasses += 1
                var methods: UInt32 = 0
                if let list = class_copyMethodList(cls, &methods) {
                    withMethods += 1
                    free(list)
                }
            }
            free(names)
        }
        print(String(format: "RR_PROBE start app_images=%d app_classes=%d with_methods=%d list_ms=%.2f",
                     appImages, appClasses, withMethods, ms(listed)))

        // A second start in the same process: what is paid at every start,
        // without what is installed once (the swizzles, the class scan).
        Traceway.shutdown()
        StartProbe.begin()
        let again = DispatchTime.now().uptimeNanoseconds
        _ = Traceway.initialize(token: "probe-token", baseUrl: "http://127.0.0.1:9",
                                options: TracewayOptions(version: "probe"))
        let second = ms(again)
        for mark in StartProbe.end() {
            print(String(format: "RR_PROBE restart step_ms=%8.2f thread=%@ %@", mark.ms, mark.main ? "main" : "queue", mark.name))
        }
        print(String(format: "RR_PROBE restart total_ms=%.2f", second))
        Traceway.shutdown()
        TracewayClient.resetForTesting()
    }
}

final class ABReleaseReviewProbes: XCTestCase {
    /// How late a 500 ms timer fires on a utility queue (where the hang
    /// watchdog ticks) and on a user-initiated one while every core is
    /// busy with default-priority work and the main thread is blocked.
    func testTimerLatenessWhileTheProcessorsAreBusy() {
        func measure(_ qos: DispatchQoS, busy: Bool) -> [Double] {
            let queue = DispatchQueue(label: "probe.timer", qos: qos)
            let stop = Locked(false)
            if busy {
                for _ in 0..<ProcessInfo.processInfo.activeProcessorCount {
                    let thread = Thread {
                        var x: UInt64 = 1
                        while !stop.value { for _ in 0..<50_000 { x = x &* 6364136223846793005 &+ 1442695040888963407 } }
                        _ = x
                    }
                    thread.qualityOfService = .default
                    thread.start()
                }
            }
            let late = Locked<[Double]>([])
            let done = DispatchSemaphore(value: 0)
            func tick(_ n: Int, due: DispatchTime) {
                queue.asyncAfter(deadline: due) {
                    let now = DispatchTime.now().uptimeNanoseconds
                    let lateMs = now > due.uptimeNanoseconds ? Double(now - due.uptimeNanoseconds) / 1e6 : 0
                    late.withValue { $0.append(lateMs) }
                    if n < 8 { tick(n + 1, due: .now() + .milliseconds(500)) } else { done.signal() }
                }
            }
            tick(1, due: .now() + .milliseconds(500))
            // The main thread is blocked, as in a hang.
            _ = done.wait(timeout: .now() + 60)
            stop.value = true
            return late.value
        }
        for busy in [false, true] {
            for (name, qos) in [("utility", DispatchQoS.utility), ("userInitiated", DispatchQoS.userInitiated)] {
                let late = measure(qos, busy: busy).sorted()
                print(String(format: "RR_PROBE timer qos=%@ busy=%d ticks=%d late_ms median=%.1f max=%.1f", name, busy ? 1 : 0,
                             late.count, late.isEmpty ? -1 : late[late.count / 2], late.last ?? -1))
            }
        }
    }

    /// What an app's `hitTest` override is called with when the SDK names
    /// the view under a tap (`TouchTracker.tap` calls `UIViewPath.at`).
    func testTheTapPathHitTestsWithTheTapsEvent() throws {
        final class Recording: UIView {
            var calls = 0
            var nilEvents = 0
            override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
                calls += 1
                if event == nil { nilEvents += 1 }
                return super.hitTest(point, with: event)
            }
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let view = Recording(frame: window.bounds)
        window.addSubview(view)
        window.isHidden = false
        defer { window.isHidden = true }
        _ = UIViewPath.at(CGPoint(x: 50, y: 50), in: window)
        print("RR_PROBE hittest calls=\(view.calls) nil_events=\(view.nilEvents)")
        XCTAssertEqual(view.nilEvents, 0, "the app's hitTest override was called with a nil event")
    }

    /// Whether a task without a request (a stream task) still starts once
    /// the URLSession instrumentation has replaced `resume`.
    func testAStreamTaskStartsWithTheInstrumentationInstalled() {
        NetworkInstrumentation.install()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.streamTask(withHostName: "127.0.0.1", port: 9)
        print("RR_PROBE streamtask class=\(type(of: task)) currentRequest=\(String(describing: task.currentRequest)) "
            + "state_before=\(task.state.rawValue)")
        task.resume()
        print("RR_PROBE streamtask state_after_resume=\(task.state.rawValue) (0 running, 1 suspended)")
        XCTAssertEqual(task.state, .running, "resume did not reach the task")
        task.cancel()
    }

    /// What one read of the unified log costs, and whether the store
    /// starts at the position asked for.
    func testWhatAUnifiedLogReadCosts() throws {
        guard #available(iOS 15.0, *) else { throw XCTSkip("iOS 15") }
        for i in 0..<300 { NSLog("rr-probe early line %d", i) }
        Thread.sleep(forTimeInterval: 1.5)
        let since = Date()
        Thread.sleep(forTimeInterval: 0.2)
        for i in 0..<20 { NSLog("rr-probe late line %d", i) }
        Thread.sleep(forTimeInterval: 1.0)
        for round in 0..<3 {
            var seen = 0, before = 0
            let began = DispatchTime.now().uptimeNanoseconds
            try OSLogStoreSource().entries(since: since) { line in
                seen += 1
                if line.date < since { before += 1 }
            }
            let ended = DispatchTime.now().uptimeNanoseconds
            let took = ended > began ? Double(ended - began) / 1e6 : 0
            print(String(format: "RR_PROBE oslog round=%d read_ms=%.1f visited=%d before_since=%d", round, took, seen, before))
        }
    }
}
