import Foundation

struct RecordingSegment {
    /// The `traceway.exception.id` of the exception this segment is a clip of.
    var exceptionId: String?
    var sessionId: String?
    var segmentIndex: Int?
    var events: [JSON]
    var startedAtMs: Int64?
    var endedAtMs: Int64?
    /// Size of the events as JSON when known.
    var approxBytes: Int?

    /// What the segment weighs in the upload queue.
    var bytes: Int { approxBytes ?? JSON.array(events).encoded().utf8.count }

    func toJSON() -> JSON {
        var out: [String: JSON] = ["events": .array(events)]
        if let v = exceptionId { out["exceptionId"] = .string(v) }
        if let v = sessionId { out["sessionId"] = .string(v) }
        if let v = segmentIndex { out["segmentIndex"] = JSON(v) }
        if let v = startedAtMs { out["startedAt"] = .string(ISO8601.format(millis: v)) }
        if let v = endedAtMs { out["endedAt"] = .string(ISO8601.format(millis: v)) }
        return .object(out)
    }
}

/// Sends replay clips to the dedicated, non-OpenTelemetry recordings
/// endpoint. Failed batches are retried a few times with growing delays and
/// then dropped, so a server that keeps rejecting them cannot grow memory;
/// what waits is bounded by `maxQueuedBytes` too, oldest first.
///
/// A 401, 403 or 404 (a wrong or revoked token, a wrong address) is not
/// about one batch: what waits is given up with the refused batch, and
/// while the endpoint's `RefusalGate` is paused (a minute at first, up to
/// 30 while the server keeps refusing) segments are given up at once,
/// without a request. Thread-safe.
final class RecordingsTransport {
    static let defaultRetryDelaysMs: [Int] = [5000, 30_000, 120_000]
    static let permanentFailures: Set<Int> = [400, 401, 403, 404, 413, 422]

    let url: URL?
    let token: String
    let maxQueuedBytes: Int
    private let transport: HTTPTransport
    private let retryDelaysMs: [Int]
    private let gate: RefusalGate
    private let queue = DispatchQueue(label: "app.traceway.recordings", qos: .utility)

    private struct Batch {
        let segments: [RecordingSegment]
        let bytes: Int
        let generation: Int
        var attempts = 0
    }

    private var batches: [Batch] = []
    private var queuedBytes = 0
    private var timer: (work: DispatchWorkItem, fromServer: Bool)?
    private var inFlight = false
    private let generation = Locked(0)
    private var idleWaiters: [() -> Void] = []
    private var _failedSegments = 0
    private var _sentSegments = 0
    /// Called on the transport's queue whenever segments are given up.
    var onFailure: (() -> Void)?

    /// `now`: a monotonic clock in milliseconds, for the pause after a
    /// refusal.
    init(
        url: URL?,
        token: String,
        transport: HTTPTransport,
        retryDelaysMs: [Int] = RecordingsTransport.defaultRetryDelaysMs,
        maxQueuedBytes: Int = 10 * 1024 * 1024,
        now: @escaping () -> Int64 = Outbox.monotonicMs
    ) {
        self.url = url
        self.token = token
        self.transport = transport
        self.retryDelaysMs = retryDelaysMs
        self.maxQueuedBytes = maxQueuedBytes
        gate = RefusalGate(endpoint: url.map(RefusalGate.name) ?? "the recordings endpoint", now: now)
    }

    var failedSegments: Int { queue.sync { _failedSegments } }
    var sentSegments: Int { queue.sync { _sentSegments } }
    var pending: Int { queue.sync { batches.reduce(0) { $0 + $1.segments.count } } }

    func send(_ segments: [RecordingSegment], persisting store: StateStore? = nil) {
        guard !segments.isEmpty, url != nil else { return }
        let generation = self.generation.value
        let bytes = segments.reduce(0) { $0 + $1.bytes }
        queue.async {
            // Save the next index off the client's queue before uploading.
            // A kill before the delayed write could otherwise let the next
            // run overwrite this segment. Recheck consent after the write.
            if let store = store, store.persistent { store.flush() }
            guard generation == self.generation.value else { return }
            if self.gate.paused {
                // Given up as the refused batch was, without a request.
                self.failed(segments.count)
                return
            }
            self.batches.append(Batch(segments: segments, bytes: bytes, generation: generation))
            self.queuedBytes += bytes
            self.trimQueue()
            // An in-flight response will either drain the next batch or
            // schedule its retry. A second timer could skip that delay.
            if !self.inFlight { self.schedule(afterMs: 0) }
        }
    }

    func discard() {
        // A flush or compression may already be ahead of us on the queue.
        // Revoke immediately and enqueue cleanup before admitting new clips.
        generation.withValue { value in
            value += 1
            queue.async {
                self.batches = []
                self.queuedBytes = 0
                // Retry-After also applies to newly masked recordings.
                if self.timer?.fromServer != true {
                    self.timer?.work.cancel()
                    self.timer = nil
                }
            }
        }
    }

    /// Sends what is queued now; `completion` runs once the queue is empty
    /// or waiting to retry.
    func flush(_ completion: @escaping () -> Void) {
        queue.async {
            // A flush may skip local backoff, but must respect Retry-After.
            if self.timer?.fromServer == true {
                completion()
                return
            }
            self.timer?.work.cancel()
            self.timer = nil
            self.idleWaiters.append(completion)
            self.drain()
        }
    }

    // MARK: - On the transport queue

    private func trimQueue() {
        while queuedBytes > maxQueuedBytes, batches.count > 1 {
            let dropped = batches.removeFirst()
            queuedBytes -= dropped.bytes
            failed(dropped.segments.count)
        }
    }

    private func schedule(afterMs delay: Int, fromServer: Bool = false) {
        guard timer == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.timer = nil
            self?.drain()
        }
        timer = (work, fromServer)
        queue.asyncAfter(deadline: .now() + .milliseconds(delay), execute: work)
    }

    private func becameIdle() {
        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters { waiter() }
    }

    private func drain() {
        guard !inFlight else { return }
        guard !batches.isEmpty, let url = url else {
            becameIdle()
            return
        }
        var batch = batches.removeFirst()
        queuedBytes -= batch.bytes
        batch.attempts += 1
        inFlight = true
        let json = JSON.object(["segments": .array(batch.segments.map { $0.toJSON() })]).encodedData()
        var headers = [
            "Content-Type": "application/json",
            "Authorization": "Bearer \(token)",
        ]
        var body = json
        if let compressed = Gzip.compress(json) {
            body = compressed
            headers["Content-Encoding"] = "gzip"
        }
        guard batch.generation == generation.value else {
            inFlight = false
            becameIdle()
            return
        }
        let sent = batch
        transport.post(url: url, headers: headers, body: body, timeout: 30) { [weak self] result in
            guard let self = self else { return }
            self.queue.async {
                self.inFlight = false
                if let retry = self.outcome(sent, result) {
                    if retry.requeue {
                        self.batches.insert(sent, at: 0)
                        self.queuedBytes += sent.bytes
                        // Newer batches may have filled the queue during this request.
                        self.trimQueue()
                    }
                    self.becameIdle()
                    self.schedule(afterMs: retry.delayMs, fromServer: result.retryAfterMs != nil)
                    return
                }
                self.drain()
            }
        }
    }

    /// Retry-After can still delay the next upload after this batch has exhausted its retries.
    private func outcome(_ batch: Batch, _ result: HTTPResult) -> (delayMs: Int, requeue: Bool)? {
        let requested = result.retryAfterMs.map { Int(clamping: $0) }
        if batch.generation != generation.value {
            // A response can arrive after consent changed. Keep the delay
            // on this endpoint without putting the revoked batch back.
            guard result.isTransientFailure else { return nil }
            return requested.map { ($0, false) }
        }
        let refused = gate.answered(result.statusCode)
        if result.isSuccess {
            _sentSegments += batch.segments.count
            return nil
        }
        if refused {
            // The token or the address is refused, and with it what waits
            // behind this batch: all of it is given up.
            failed(batches.reduce(batch.segments.count) { $0 + $1.segments.count })
            batches = []
            queuedBytes = 0
            return nil
        }
        if RecordingsTransport.permanentFailures.contains(result.statusCode) {
            failed(batch.segments.count)
            return nil
        }
        if batch.attempts > retryDelaysMs.count {
            failed(batch.segments.count)
            return requested.map { ($0, false) }
        }
        return (requested ?? retryDelaysMs[batch.attempts - 1], true)
    }

    private func failed(_ count: Int) {
        _failedSegments += count
        onFailure?()
    }
}
