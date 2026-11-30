import Foundation

/// What a sender remembers of a server that refuses its token or its address
/// (401, 403, 404). Such an answer is not about one batch: the next batch
/// would get it too, and an app with a wrong or revoked token asked the
/// server again with every batch for as long as it ran.
///
/// The sender hands every answer to `answered` and asks `paused` before
/// each request. After a refusal it makes no request to the endpoint for a
/// minute, and drops what it would have sent as it drops a refused batch.
/// The first request after the pause shows whether the server takes them
/// again: a 2xx ends the backoff, another refusal pauses for twice as long,
/// up to 30 minutes, and anything else (no answer, 429, 5xx) leaves the
/// backoff where it was.
///
/// One gate per endpoint URL: a refused logs endpoint does not pause the
/// spans. It is kept in memory, so a new run asks once more. Thread-safe.
final class RefusalGate {
    /// The server refuses the token or the address, and with it every
    /// request.
    static let statuses: Set<Int> = [401, 403, 404]
    static let firstPauseMs: Int64 = 60_000
    static let maxPauseMs: Int64 = 30 * 60_000
    /// From this many refusals in a row on, the pause is the longest.
    private static let maxDoublings = 5

    private let endpoint: String
    private let now: () -> Int64
    private let lock = NSLock()
    /// Refusals in a row; a 2xx sets it back to none.
    private var refusals = 0
    /// Until when nothing is sent, on `now`'s clock; nil without a pause.
    private var pausedUntilMs: Int64?

    /// `endpoint`: what the log calls it (`name` of its URL). `now`: the
    /// sender's clock, in milliseconds.
    init(endpoint: String, now: @escaping () -> Int64) {
        self.endpoint = endpoint
        self.now = now
    }

    /// `url` as the log names it: without a query, a fragment or a user,
    /// any of which may carry a key.
    static func name(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.host ?? "" }
        parts.query = nil
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        return parts.string ?? url.host ?? ""
    }

    /// True while nothing is sent to the endpoint.
    var paused: Bool {
        let nowMs = now()
        lock.lock(); defer { lock.unlock() }
        return pausedLocked(nowMs)
    }

    /// A pause that reads longer than the longest there is means the clock
    /// was set back: it is over.
    private func pausedLocked(_ nowMs: Int64) -> Bool {
        guard let until = pausedUntilMs else { return false }
        let (left, overflow) = until.subtractingReportingOverflow(nowMs)
        return !overflow && left > 0 && left <= RefusalGate.maxPauseMs
    }

    /// Takes the status of an answer, 0 when none came. True when it is a
    /// refusal: the batch is dropped, with what the sender holds in memory
    /// for the endpoint.
    @discardableResult
    func answered(_ status: Int) -> Bool {
        if (200..<300).contains(status) {
            lock.lock()
            refusals = 0
            pausedUntilMs = nil
            lock.unlock()
            return false
        }
        guard RefusalGate.statuses.contains(status) else { return false }
        let nowMs = now()
        lock.lock()
        // The refusal of a request that left before the pause began belongs
        // to that pause: it is not a further one.
        if !pausedLocked(nowMs) {
            let pause = min(RefusalGate.firstPauseMs << refusals, RefusalGate.maxPauseMs)
            if refusals < RefusalGate.maxDoublings { refusals += 1 }
            pausedUntilMs = Int64.saturatingSum(nowMs, pause)
        }
        lock.unlock()
        Log.debugOnce("refused \(endpoint) \(status)", "\(endpoint) answered \(status): the token or the address "
            + "is refused. Uploads to it pause, for a minute at first and up to 30 minutes while it keeps refusing.")
        return true
    }
}
