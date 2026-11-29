import Foundation

/// When the wireframe captures the screen, by the rules every Traceway
/// mobile SDK follows:
///
/// - At most 5 captures a second: two capture starts are at least
///   `minIntervalMs` (200 ms) apart, more for a lower `fps`.
/// - Only when the screen may have changed (`dirty`).
/// - Never queued: a tick that comes while a capture is under way is
///   dropped.
/// - A capture still under way when the next tick came (its own work took
///   longer than its interval) doubles the interval, down to one capture a
///   second. Its own work is the main-thread read and what the capture
///   queue does with the frame; the time it waited for the main run loop to
///   be about to wait (a navigation that keeps the main thread busy) is not
///   the capture falling behind, and does not count. A main-thread read
///   over `slowReadMs` is one step down only: to at most twice the base
///   interval, never the floor. Each capture that keeps up brings the
///   interval half of the way back.
/// - The main-thread reads use at most `mainBudgetMs` (100 ms) a second:
///   a capture starts only while the reads counted in the last second are
///   under it, and ticks are dropped until then. One read cannot be cut
///   short, so a read that overdraws the bank is paid back first: what it
///   took beyond the budget counts in the seconds after it (a 300 ms read
///   is followed by no capture for three seconds). The bank is the main
///   thread's, so the recorders of a process share it
///   (`MainThreadBank.shared`).
/// - Settle captures, at the next tick the time bank allows and whatever
///   the interval, but never sooner than `minIntervalMs` after the last
///   capture start: `typingPauseMs` after the last keystroke, and when
///   `settle()` is asked for (a scroll that came to rest, a screen that
///   appeared, the keyboard done moving). The replay then shows the typed
///   text, the final scroll position and the new screen even at a low rate.
///
/// Times are milliseconds on one clock, passed in, so the rules can be
/// tested on a fake one. The recorder's is the wall clock, which can be set
/// back: a tick earlier than the last capture start captures as if none had
/// been. Thread-safe.
final class CapturePacer {
    static let minIntervalMs: Int64 = 200
    static let maxIntervalMs: Int64 = 1000
    static let mainBudgetMs = 100.0
    static let bankWindowMs: Int64 = 1000
    static let slowReadMs = 8.0
    static let typingPauseMs: Int64 = 300
    /// The most captures a second, and the rate an `fps` of 0 or less means.
    static let maxFps = 5
    private static let maxGaps = 600

    enum Decision: Equatable {
        /// Read the screen now, then call `finished`.
        case capture
        /// Too soon after the last capture.
        case wait
        /// Nothing can have changed since the last capture.
        case clean
        /// The last capture is still under way: dropped.
        case busy
        /// The main thread's time bank is spent: dropped.
        case bank
    }

    /// How the capture kept up since the last `reset`.
    struct Stats: Equatable {
        var captures: Int
        /// Ticks dropped because a capture was under way or the time bank
        /// was spent.
        var dropped: Int
        /// Ticks that found nothing changed.
        var clean: Int
        /// Captures a second, from the median time between capture starts.
        var medianRate: Double?
        /// Average milliseconds per capture on the main thread, and of its
        /// own work in all (the read and the capture queue's part).
        var mainMs: Double
        var totalMs: Double
        /// Average milliseconds a capture waited for the main run loop
        /// before its read.
        var waitMs: Double
        var intervalMs: Int64
    }

    /// `fps` held to 1–5; 0 or less is 5.
    static func clampedFps(_ fps: Int) -> Int {
        fps <= 0 ? maxFps : min(fps, maxFps)
    }

    let baseIntervalMs: Int64
    private let lock = NSLock()
    private let bank: MainThreadBank
    private var interval: Int64
    private var lastStart: Int64?
    private var underWay = false
    private var gaps: [Int64] = []
    private var nextGap = 0
    private var settlePending = false
    private var lastKeystroke: Int64?
    private var captures = 0
    private var dropped = 0
    private var clean = 0
    private var mainSum = 0.0
    private var totalSum = 0.0
    private var waitSum = 0.0

    /// `bank`: the main thread's time bank; a pacer of its own by default
    /// (tests), `.shared` for the recorders of the app.
    init(fps: Int, bank: MainThreadBank = MainThreadBank()) {
        baseIntervalMs = max(CapturePacer.minIntervalMs, 1000 / Int64(CapturePacer.clampedFps(fps)))
        interval = baseIntervalMs
        self.bank = bank
    }

    /// The interval capture starts keep now.
    var intervalMs: Int64 {
        lock.lock(); defer { lock.unlock() }
        return interval
    }

    /// A tick of the capture clock at `nowMs`; `dirty` when something on
    /// screen may have changed since the last capture.
    func tick(nowMs: Int64, dirty: Bool) -> Decision {
        lock.lock(); defer { lock.unlock() }
        if underWay {
            dropped += 1
            return .busy
        }
        // The wall clock was set back (by the user, or a time sync): the
        // last capture and the last keystroke are, by the clock, still to
        // come, and a wait counted from them would last until the clock
        // has caught up. They count as long ago.
        if let last = lastStart, nowMs < last { lastStart = nil }
        if let typed = lastKeystroke, nowMs < typed || nowMs - typed >= CapturePacer.typingPauseMs {
            lastKeystroke = nil
            settlePending = true
        }
        let settling = settlePending
        if settling {
            // Whatever the interval, but at most 5 a second.
            if let last = lastStart, nowMs - last < CapturePacer.minIntervalMs { return .wait }
        } else {
            if let last = lastStart, nowMs - last < interval { return .wait }
            guard dirty else {
                clean += 1
                return .clean
            }
        }
        if bank.spent(nowMs: nowMs) >= CapturePacer.mainBudgetMs {
            dropped += 1
            return .bank
        }
        if let last = lastStart { addGap(nowMs - last) }
        lastStart = nowMs
        underWay = true
        settlePending = false
        captures += 1
        return .capture
    }

    /// The recorder stopped: a capture `tick` started whose read went with
    /// the recorder (its request is dropped when the recorder stops) is no
    /// longer under way, so the recorder captures at its pace when it starts
    /// again instead of finding every tick `.busy`. A read that was already
    /// under way still calls `finished`, and its time counts as before.
    func abandon() {
        lock.lock(); defer { lock.unlock() }
        underWay = false
    }

    /// A key was typed at `nowMs`: when typing pauses for `typingPauseMs`,
    /// a settle capture follows.
    func typed(atMs nowMs: Int64) {
        lock.lock(); defer { lock.unlock() }
        lastKeystroke = nowMs
    }

    /// The screen came to rest (a scroll stopped, a screen appeared, the
    /// keyboard is done moving): one capture at the next tick the time bank
    /// and the 5-a-second cap allow.
    func settle() {
        lock.lock(); defer { lock.unlock() }
        settlePending = true
    }

    /// The capture `tick` started is done: its main-thread read began at
    /// `readAtMs` and took `mainMs`; from the tick to its end it took
    /// `totalMs`, the wait for the main run loop included.
    func finished(readAtMs: Int64, mainMs: Double, totalMs: Double) {
        lock.lock(); defer { lock.unlock() }
        underWay = false
        bank.add(atMs: readAtMs, ms: mainMs)
        // Waiting for a busy main thread is not this capture being slow.
        let waitedMs = Double(max(0, readAtMs - (lastStart ?? readAtMs)))
        let ownMs = max(mainMs, totalMs - waitedMs)
        mainSum += mainMs
        totalSum += ownMs
        waitSum += waitedMs
        let slowStep = min(baseIntervalMs * 2, CapturePacer.maxIntervalMs)
        if ownMs > Double(interval) {
            // Still under way when the next tick came: behind, and further
            // each time.
            interval = min(interval * 2, CapturePacer.maxIntervalMs)
        } else if mainMs > CapturePacer.slowReadMs {
            // A long read is one step down from the base rate, no more: on a
            // slow device every read is long, and the time bank bounds them.
            interval = interval < slowStep ? slowStep : max(slowStep, interval - (interval - slowStep + 1) / 2)
        } else if interval > baseIntervalMs {
            // Keeping up again: half of the way back to the base rate.
            interval = max(baseIntervalMs, interval - (interval - baseIntervalMs + 1) / 2)
        }
    }

    var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        var rate: Double?
        if !gaps.isEmpty {
            let sorted = gaps.sorted()
            let median = sorted.count % 2 == 1
                ? Double(sorted[sorted.count / 2])
                : Double(sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
            if median > 0 { rate = 1000 / median }
        }
        let done = Double(max(captures - (underWay ? 1 : 0), 1))
        return Stats(captures: captures, dropped: dropped, clean: clean, medianRate: rate,
                     mainMs: mainSum / done, totalMs: totalSum / done, waitMs: waitSum / done, intervalMs: interval)
    }

    /// A new session counts from zero; the pace stays as it is.
    func reset() {
        lock.lock(); defer { lock.unlock() }
        gaps.removeAll()
        nextGap = 0
        captures = underWay ? 1 : 0
        dropped = 0
        clean = 0
        mainSum = 0
        totalSum = 0
        waitSum = 0
    }

    private func addGap(_ gap: Int64) {
        if gaps.count < CapturePacer.maxGaps {
            gaps.append(gap)
        } else {
            gaps[nextGap] = gap
            nextGap = (nextGap + 1) % CapturePacer.maxGaps
        }
    }
}

/// The main thread's capture time in the last second: what the time bank of
/// `CapturePacer` spends. A read that takes more than the second has left
/// (a very large screen, a slow device) overdraws it: what it took beyond
/// the budget is carried into the seconds after it, 100 ms each, so the next
/// capture waits until the reads are back at 100 ms a second. A 300 ms read
/// is followed by none for three seconds. Thread-safe.
final class MainThreadBank {
    /// The app's: every recorder of the process reads on the same main thread.
    static let shared = MainThreadBank()

    private let lock = NSLock()
    /// Read time by the moment it counts from: a read's own start, and one
    /// entry a second after it for each further 100 ms it overdrew.
    private var reads: [(at: Int64, ms: Double)] = []

    /// Main-thread milliseconds counted in the second before `nowMs`.
    func spent(nowMs: Int64) -> Double {
        lock.lock(); defer { lock.unlock() }
        return spentLocked(nowMs)
    }

    func add(atMs: Int64, ms: Double) {
        guard ms.isFinite, ms > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        let budget = CapturePacer.mainBudgetMs
        // What the second of the read has left; the rest is carried.
        let now = min(ms, max(0, budget - spentLocked(atMs)))
        if now > 0 { reads.append((atMs, now)) }
        var carried = ms - now
        // After what earlier reads still carry.
        var at = max(atMs, reads.map { $0.at }.max() ?? atMs)
        while carried > 0, reads.count < MainThreadBank.maxEntries {
            at = Int64.saturatingSum(at, CapturePacer.bankWindowMs)
            reads.append((at, min(carried, budget)))
            carried -= budget
        }
    }

    /// A read of ten minutes' budget is the most that is carried.
    private static let maxEntries = 600

    private func spentLocked(_ nowMs: Int64) -> Double {
        reads.removeAll { nowMs - $0.at >= CapturePacer.bankWindowMs }
        return reads.reduce(0) { $1.at <= nowMs ? $0 + $1.ms : $0 }
    }
}
