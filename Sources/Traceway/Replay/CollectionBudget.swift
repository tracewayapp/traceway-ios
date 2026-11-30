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
    private var sessionId: String?
    private var bytes = 0
    private var events = 0
    private var dropped = 0
    /// The encoded bytes of the pictures counted for the session.
    private var imageBytes = 0
    /// The pictures counted (`ClipPicture.key`), by session: for the
    /// current one and the one before it, whose last segment is assembled
    /// and admitted when the next session has begun.
    private var countedPictures: [String: Set<String>] = [:]
    /// Pictures not counted yet, carried by clips that are assembled and
    /// neither admitted nor dropped yet, with how many such clips carry
    /// each: their bytes are spoken for, so two such clips together cannot
    /// pass the allowance either.
    private var heldPictures: [String: (bytes: Int, clips: Int)] = [:]
    private var heldBytes = 0
    private var loaded = false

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
            loaded = false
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
        switchTo(sessionId)
        if bytes + self.bytes > maxBytes || events + count > maxEvents {
            dropped += count
            letGo(pictures)
            save()
            return false
        }
        self.bytes += bytes
        events += count
        if let session = self.sessionId {
            for picture in pictures where countedPictures[session, default: []].insert(picture.key).inserted {
                imageBytes += picture.bytes
                // Counted: no longer only spoken for, whatever other clip
                // carries it too.
                if let hold = heldPictures.removeValue(forKey: picture.key) { heldBytes -= hold.bytes }
            }
        }
        save()
        return true
    }

    /// Makes `sessionId` the session pictures are counted for.
    func use(_ sessionId: String?) {
        lock.lock(); defer { lock.unlock() }
        switchTo(sessionId)
    }

    /// The session pictures are counted for now.
    var currentSession: String? {
        lock.lock(); defer { lock.unlock() }
        return sessionId
    }

    /// Whether a picture of `bytes` encoded bytes is kept for the replay
    /// of the current session: while it still fits what is left of the
    /// session's image allowance. Asked when a picture has been encoded;
    /// nothing is counted here.
    func admitImage(bytes: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sessionId != nil && imageBytes + bytes <= maxImageBytes
    }

    /// Whether the current session has any of its image allowance left: a
    /// new picture is copied and encoded only while it has.
    var hasImageAllowance: Bool {
        lock.lock(); defer { lock.unlock() }
        return sessionId != nil && imageBytes < maxImageBytes
    }

    /// Whether a clip of `sessionId` that is being assembled may carry
    /// `picture`: one counted for the session already, or one that still
    /// fits its allowance beside the pictures other clips hold. A picture
    /// that is not counted yet is held until the clip is admitted (`admit`
    /// counts it) or dropped (`release`). False leaves the picture out of
    /// the clip, also without a session, which nothing is counted for.
    func holdImage(_ sessionId: String?, _ picture: ClipPicture) -> Bool {
        guard let sessionId = sessionId else { return false }
        lock.lock(); defer { lock.unlock() }
        switchTo(sessionId)
        if countedPictures[sessionId]?.contains(picture.key) == true { return true }
        if var hold = heldPictures[picture.key] {
            hold.clips += 1
            heldPictures[picture.key] = hold
            return true
        }
        guard imageBytes + heldBytes + picture.bytes <= maxImageBytes else { return false }
        heldPictures[picture.key] = (picture.bytes, 1)
        heldBytes += picture.bytes
        return true
    }

    /// A clip that carries `pictures` is not uploaded (it was dropped, or
    /// its pictures were taken out of it): they are not counted for it.
    func release(_ pictures: [ClipPicture]) {
        lock.lock(); defer { lock.unlock() }
        letGo(pictures)
    }

    /// One clip less carries each of `pictures`. Called with the lock held.
    private func letGo(_ pictures: [ClipPicture]) {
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

    /// Whether `sessionId` has uploaded any replay.
    func hasUploaded(_ sessionId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        switchTo(sessionId)
        return events > 0
    }

    /// The counters of `sessionId`, as session events and health reports
    /// carry them.
    func snapshot(_ sessionId: String?) -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        switchTo(sessionId)
        return [
            "traceway.collection.bytes": bytes,
            "traceway.collection.events": events,
            "traceway.collection.dropped": dropped,
            "traceway.collection.max_bytes": maxBytes,
            "traceway.collection.max_events": maxEvents,
            "traceway.replay.image_bytes": imageBytes,
        ]
    }

    private func switchTo(_ sessionId: String?) {
        if loaded, sessionId == self.sessionId { return }
        loaded = true
        // What was counted for the session left is kept until the one after
        // the next: a clip of it may still come (its last segment).
        let left = self.sessionId
        countedPictures = countedPictures.filter { $0.key == sessionId || $0.key == left }
        self.sessionId = sessionId
        bytes = 0
        events = 0
        dropped = 0
        imageBytes = 0
        if let sessionId = sessionId, let saved = _store?.get("budget")?.object,
           saved["sessionId"]?.string == sessionId {
            bytes = max(0, saved["bytes"]?.int ?? 0)
            events = max(0, saved["events"]?.int ?? 0)
            dropped = max(0, saved["dropped"]?.int ?? 0)
            imageBytes = max(0, saved["imageBytes"]?.int ?? 0)
        }
    }

    private func save() {
        guard let sessionId = sessionId else { return }
        _store?.set("budget", [
            "sessionId": .string(sessionId),
            "bytes": JSON(bytes),
            "events": JSON(events),
            "dropped": JSON(dropped),
            "imageBytes": JSON(imageBytes),
        ])
    }
}
