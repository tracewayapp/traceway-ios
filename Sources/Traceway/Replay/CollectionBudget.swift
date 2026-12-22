import Foundation

/// Bounds what replay uploads per session, as the browser SDK does: 50 MiB
/// and 10,000 events (rrweb events of the segments admitted). A streaming
/// capture that runs for hours stops uploading once a session has used its
/// budget; the counts are reported on the session's lifecycle events (its
/// start, the update sent when the app goes to the background or flushes,
/// and its end, also when the next start ends a session the app was killed
/// in).
///
/// Within that, the pictures the wireframe inlines get at most
/// `maxImageBytes` of encoded data per session; past it images stay
/// placeholders. What counts are the pictures that leave the device: a
/// picture is counted the first time a segment that carries it is admitted,
/// once per session, and not when it is encoded. Counted at the encoding, a
/// session that buffers spent its allowance on pictures that were never
/// uploaded, and the clip of a later error had none. The counts are kept
/// with the session in the state store, so a restart within the session
/// goes on from them.
///
/// Thread-safe: segments are admitted on the client's queue, clips are
/// assembled on the replay's, pictures are encoded on the main thread.
final class CollectionBudget {
    let maxBytes: Int
    let maxEvents: Int
    let maxImageBytes: Int
    private let lock = NSLock()
    private var _store: StateStore?

    private final class Usage {
        let id: String?
        var bytes = 0
        var events = 0
        var dropped = 0
        var imageBytes = 0
        var countedPictures = Set<String>()
        // Pictures carried by clips that have not yet been admitted or
        // dropped. Clips showing the same picture reserve its bytes once.
        var heldPictures: [String: (bytes: Int, clips: Int)] = [:]
        var heldBytes = 0

        init(_ id: String?) { self.id = id }

        func release(_ pictures: [ClipPicture]) {
            for picture in pictures {
                guard var hold = heldPictures[picture.key] else { continue }
                hold.clips -= 1
                if hold.clips > 0 {
                    heldPictures[picture.key] = hold
                } else {
                    heldPictures[picture.key] = nil
                    heldBytes -= hold.bytes
                }
            }
        }
    }

    // The last segment of the previous session can finish after the next
    // one starts. Only the current session owns the persisted counters.
    private var current: Usage?
    private var previous: Usage?
    private let unscoped = Usage(nil)
    private var managed = false

    init(
        maxBytes: Int = 50 * 1024 * 1024,
        maxEvents: Int = 10_000,
        maxImageBytes: Int = 4 * 1024 * 1024,
        store: StateStore? = nil
    ) {
        self.maxBytes = maxBytes
        self.maxEvents = maxEvents
        self.maxImageBytes = maxImageBytes
        _store = store
    }

    var store: StateStore? {
        get {
            lock.lock(); defer { lock.unlock() }
            return _store
        }
        set {
            lock.lock()
            _store = newValue
            current = nil
            previous = nil
            managed = false
            lock.unlock()
        }
    }

    /// Counts `bytes` and `count` events of a segment of `sessionId`, or
    /// refuses the segment when they do not fit any more. `pictures` are
    /// the ones the segment carries (`holdImage`): an admitted segment is
    /// taken for upload, so those not counted for the session yet are
    /// counted now; a refused one counts none.
    func admit(_ sessionId: String?, bytes: Int, events count: Int = 1, pictures: [ClipPicture] = []) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let usage = forUpload(sessionId) else { return false }
        if bytes > maxBytes - usage.bytes || count > maxEvents - usage.events {
            usage.dropped += count
            usage.release(pictures)
            save(usage)
            return false
        }
        usage.bytes += bytes
        usage.events += count
        if sessionId != nil {
            for picture in pictures where usage.countedPictures.insert(picture.key).inserted {
                usage.imageBytes += picture.bytes
                // Counted: no longer only spoken for, whatever other clip carries it too.
                if let hold = usage.heldPictures.removeValue(forKey: picture.key) { usage.heldBytes -= hold.bytes }
            }
        }
        save(usage)
        return true
    }

    /// Makes `sessionId` the session pictures are counted for.
    func use(_ sessionId: String?) {
        lock.lock(); defer { lock.unlock() }
        managed = true
        if let id = sessionId {
            _ = select(id)
        } else if let leaving = current {
            previous = leaving
            current = nil
        }
    }

    private func select(_ id: String) -> Usage {
        if let current = current, current.id == id { return current }
        let next = previous.flatMap { $0.id == id ? $0 : nil } ?? read(id)
        if current != nil { previous = current }
        current = next
        if previous === current { previous = nil }
        return next
    }

    private func find(_ id: String?) -> Usage? {
        guard let id = id else { return unscoped }
        if current?.id == id { return current }
        if previous?.id == id { return previous }
        return nil
    }

    private func forUpload(_ id: String?) -> Usage? {
        if let usage = find(id) { return usage }
        // Without a session manager the first segment selects the session.
        // With one, refuse clips so old their totals are no longer available.
        guard !managed, let id = id else { return nil }
        return select(id)
    }

    /// The session pictures are counted for now.
    var currentSession: String? {
        lock.lock(); defer { lock.unlock() }
        return current?.id
    }

    /// Whether a picture of `bytes` encoded bytes is kept for the replay
    /// of the current session. Nothing is counted until admission.
    func admitImage(bytes: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let usage = current else { return false }
        return bytes <= maxImageBytes - usage.imageBytes
    }

    var hasImageAllowance: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let usage = current else { return false }
        return usage.imageBytes < maxImageBytes
    }

    /// A picture already counted rides along. A new picture reserves its
    /// bytes until this clip is admitted or dropped, in its own session.
    func holdImage(_ sessionId: String?, _ picture: ClipPicture) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard sessionId != nil, let usage = forUpload(sessionId) else { return false }
        if usage.countedPictures.contains(picture.key) { return true }
        if var hold = usage.heldPictures[picture.key] {
            hold.clips += 1
            usage.heldPictures[picture.key] = hold
            return true
        }
        guard picture.bytes <= maxImageBytes - usage.imageBytes - usage.heldBytes else { return false }
        usage.heldPictures[picture.key] = (picture.bytes, 1)
        usage.heldBytes += picture.bytes
        return true
    }

    /// A clip was dropped, or its pictures were taken out before upload.
    func release(_ pictures: [ClipPicture], for sessionId: String?) {
        lock.lock(); defer { lock.unlock() }
        find(sessionId)?.release(pictures)
    }

    /// Whether `sessionId` has uploaded any replay.
    func hasUploaded(_ sessionId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (find(sessionId) ?? read(sessionId)).events > 0
    }

    /// The counters of `sessionId`, as session events and health reports carry them.
    func snapshot(_ sessionId: String?) -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        let usage = find(sessionId) ?? read(sessionId)
        return [
            "traceway.collection.bytes": usage.bytes,
            "traceway.collection.events": usage.events,
            "traceway.collection.dropped": usage.dropped,
            "traceway.collection.max_bytes": maxBytes,
            "traceway.collection.max_events": maxEvents,
            "traceway.replay.image_bytes": usage.imageBytes,
        ]
    }

    private func read(_ id: String?) -> Usage {
        let usage = Usage(id)
        if let id = id, let saved = _store?.get("budget")?.object, saved["sessionId"]?.string == id {
            usage.bytes = max(0, saved["bytes"]?.int ?? 0)
            usage.events = max(0, saved["events"]?.int ?? 0)
            usage.dropped = max(0, saved["dropped"]?.int ?? 0)
            usage.imageBytes = max(0, saved["imageBytes"]?.int ?? 0)
        }
        return usage
    }

    private func save(_ usage: Usage) {
        guard usage === current, let id = usage.id else { return }
        _store?.set("budget", [
            "sessionId": .string(id),
            "bytes": JSON(usage.bytes),
            "events": JSON(usage.events),
            "dropped": JSON(usage.dropped),
            "imageBytes": JSON(usage.imageBytes),
        ])
    }
}
