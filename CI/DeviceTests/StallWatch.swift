#if canImport(UIKit)
import Darwin
import Foundation
import XCTest

/// CI diagnosis: the Simulator suite stalls for seconds in tests that do
/// nothing slow, a fake-clock pacer test included (pacing round 5). The test
/// bundle's principal class (project.yml `NSPrincipalClass`):
/// - logs each test case's start and duration (`TEST_TIMING`);
/// - a watchdog thread asks the main thread for a beat every 250 ms and logs
///   a `STALL` when none came for 2 s, and when it ends, with the busiest
///   threads of the process over the stall: CPU, pthread name and the
///   dispatch queue they were running (so the SDK's `app.traceway.*` queues
///   show if they were the ones running);
/// - logs a `STALL` too when the watchdog itself slept a second or more
///   instead of 250 ms (the whole process held).
@objc(TracewayStallWatch)
final class StallWatch: NSObject, XCTestObservation {
    private let lock = NSLock()
    private var lastBeat = DispatchTime.now().uptimeNanoseconds
    private var beatPending = false
    private var currentTest = "-"
    private var testStarted: Date?
    private let mainThreadId: UInt64?

    // The watchdog thread's own state.
    private var history: [(at: UInt64, cpu: [UInt64: UInt64])] = []
    private var names: [UInt64: String] = [:]
    private var previousCPU: [UInt64: UInt64] = [:]
    private var openStall: (from: UInt64, test: String)?

    override init() {
        // XCTest makes the principal class on the main thread.
        mainThreadId = StallWatch.identifier(pthread_mach_thread_np(pthread_self()))?.id
        super.init()
        XCTestObservationCenter.shared.addTestObserver(self)
        let thread = Thread { [weak self] in self?.watch() }
        thread.name = "stall-watch"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func testCaseWillStart(_ testCase: XCTestCase) {
        lock.lock()
        currentTest = testCase.name
        testStarted = Date()
        lock.unlock()
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        lock.lock()
        let started = testStarted ?? Date()
        lock.unlock()
        StallWatch.emit(String(format: "TEST_TIMING %@ started %@ took %.3f s",
                               testCase.name, StallWatch.iso(started), Date().timeIntervalSince(started)))
    }

    private func beat() {
        lock.lock()
        lastBeat = DispatchTime.now().uptimeNanoseconds
        beatPending = false
        lock.unlock()
    }

    private func watch() {
        var lastTick = DispatchTime.now().uptimeNanoseconds
        while true {
            usleep(250_000)
            let now = DispatchTime.now().uptimeNanoseconds
            let slept = now - lastTick
            lastTick = now
            var ask = false
            lock.lock()
            if !beatPending {
                beatPending = true
                ask = true
            }
            let beatAt = lastBeat
            let test = currentTest
            lock.unlock()
            if ask { DispatchQueue.main.async { [weak self] in self?.beat() } }

            let cpu = sampleThreads()
            let before = history.last
            history.append((now, cpu))
            history.removeAll { now - $0.at > 30_000_000_000 }

            if slept >= 1_000_000_000, let before = before {
                StallWatch.emit(String(format: "STALL the watchdog slept %.1f s instead of 0.25 s (the whole process held) during %@; busiest: %@",
                                       Double(slept) / 1e9, test, busiest(from: before.cpu, to: cpu)))
            }
            if let open = openStall {
                if beatAt > open.from {
                    let base = history.last { $0.at <= open.from } ?? history[0]
                    StallWatch.emit(String(format: "STALL ended: the main thread ran no block for %.1f s during %@; busiest over it: %@",
                                           Double(beatAt - open.from) / 1e9, open.test, busiest(from: base.cpu, to: cpu)))
                    openStall = nil
                }
            } else if now - beatAt >= 2_000_000_000 {
                openStall = (beatAt, test)
                let base = history.last { $0.at <= beatAt } ?? history[0]
                StallWatch.emit(String(format: "STALL the main thread has run no block for %.1f s during %@; busiest since: %@",
                                       Double(now - beatAt) / 1e9, test, busiest(from: base.cpu, to: cpu)))
            }
        }
    }

    /// The six threads that used the most CPU between two samples, and the
    /// process's total over them.
    private func busiest(from: [UInt64: UInt64], to: [UInt64: UInt64]) -> String {
        let used = to.map { (id: $0.key, ns: $0.value &- (from[$0.key] ?? 0)) }.filter { $0.ns > 0 && $0.ns < UInt64.max / 2 }
        let total = used.reduce(0) { $0 + $1.ns }
        let top = used.sorted { $0.ns > $1.ns }.prefix(6).map { item -> String in
            let name = item.id == mainThreadId ? "main" : (names[item.id] ?? "?")
            return String(format: "%@ %.0f ms", name.isEmpty ? "thread \(item.id)" : name, Double(item.ns) / 1e6)
        }
        return String(format: "total %.0f ms; ", Double(total) / 1e6) + top.joined(separator: ", ")
    }

    /// Each thread's CPU time so far, in nanoseconds; names the threads that
    /// ran since the last sample (their pthread name and current queue).
    private func sampleThreads() -> [UInt64: UInt64] {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let threads = list else { return [:] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: threads)),
                          vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        }
        var out: [UInt64: UInt64] = [:]
        for index in 0..<Int(count) {
            let thread = threads[index]
            defer { mach_port_deallocate(mach_task_self_, thread) }
            guard let ident = StallWatch.identifier(thread), let cpu = StallWatch.cpuNanos(thread) else { continue }
            out[ident.id] = cpu
            // Busy right now: its queue is the one it runs.
            if cpu > (previousCPU[ident.id] ?? 0) + 5_000_000 || names[ident.id] == nil {
                names[ident.id] = StallWatch.name(thread, queueAddress: ident.queueAddress)
            }
        }
        previousCPU = out
        return out
    }

    private static func identifier(_ thread: thread_act_t) -> (id: UInt64, queueAddress: UInt64)? {
        var info = thread_identifier_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_identifier_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? (info.thread_id, info.dispatch_qaddr) : nil
    }

    private static func cpuNanos(_ thread: thread_act_t) -> UInt64? {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let seconds = UInt64(info.user_time.seconds) + UInt64(info.system_time.seconds)
        let micros = UInt64(info.user_time.microseconds) + UInt64(info.system_time.microseconds)
        return seconds * 1_000_000_000 + micros * 1_000
    }

    /// "pthread name/queue label", either part when there is one.
    private static func name(_ thread: thread_act_t, queueAddress: UInt64) -> String {
        var parts: [String] = []
        if let pthread = pthread_from_mach_thread_np(thread) {
            var buffer = [CChar](repeating: 0, count: 64)
            if pthread_getname_np(pthread, &buffer, buffer.count) == 0, buffer[0] != 0 {
                parts.append(String(cString: buffer))
            }
        }
        if let label = queueLabel(queueAddress), !label.isEmpty { parts.append(label) }
        return parts.joined(separator: "/")
    }

    /// The label of the dispatch queue a thread is running (read the way
    /// crash reporters do: the queue pointer copied with vm_read_overwrite).
    private static func queueLabel(_ address: UInt64) -> String? {
        guard address != 0 else { return nil }
        var queuePointer: UInt = 0
        var size: vm_size_t = 0
        let read = withUnsafeMutablePointer(to: &queuePointer) {
            vm_read_overwrite(mach_task_self_, vm_address_t(address), vm_size_t(MemoryLayout<UInt>.size),
                              vm_address_t(UInt(bitPattern: $0)), &size)
        }
        guard read == KERN_SUCCESS, size == vm_size_t(MemoryLayout<UInt>.size),
              let raw = UnsafeRawPointer(bitPattern: queuePointer)
        else { return nil }
        return Unmanaged<DispatchQueue>.fromOpaque(raw).takeUnretainedValue().label
    }

    private static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func emit(_ line: String) {
        NSLog("%@", line)
    }
}
#endif
