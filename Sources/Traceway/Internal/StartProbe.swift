import Foundation

/// TEMPORARY (release review, round 1): where `Traceway.initialize` spends
/// its time on the calling thread. Removed with the fix.
enum StartProbe {
    private static let lock = NSLock()
    private static var on = false
    private static var marks: [(name: String, at: UInt64, main: Bool)] = []

    static func begin() {
        lock.lock()
        on = true
        marks = [("begin", DispatchTime.now().uptimeNanoseconds, Thread.isMainThread)]
        lock.unlock()
    }

    static func mark(_ name: String) {
        lock.lock()
        if on { marks.append((name, DispatchTime.now().uptimeNanoseconds, Thread.isMainThread)) }
        lock.unlock()
    }

    /// Each step with the milliseconds since the step before it.
    static func end() -> [(name: String, ms: Double, main: Bool)] {
        lock.lock(); defer { lock.unlock() }
        on = false
        var out: [(String, Double, Bool)] = []
        for i in marks.indices.dropFirst() {
            out.append((marks[i].name, Double(marks[i].at - marks[i - 1].at) / 1e6, marks[i].main))
        }
        return out
    }
}
