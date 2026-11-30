import Foundation

/// A picture a clip carries, as the session's image allowance counts it
/// (`CollectionBudget`).
struct ClipPicture: Equatable {
    /// Names the picture: the same picture in two clips has the same key.
    let key: String
    /// Its encoded bytes (the JPEG or PNG, not its data URL).
    let bytes: Int
}

/// One screen-recording clip a recorder hands the replay controller: the
/// rrweb events of a wireframe recording, each a JSON object with `type`,
/// `data` and `timestamp`. The controller wraps it in a `RecordingSegment`
/// for upload.
struct SessionRecordingPayload {
    /// Names the clip while it is assembled; not sent.
    let clipId: String
    let events: [JSON]
    /// Wall-clock time of the first frame in this recording.
    let startedAtMs: Int64?
    let endedAtMs: Int64?
    /// The recorder's size estimate, or the measured size of the emitted layout.
    let approxBytes: Int
    /// The pictures the events carry that the recorder holds in the
    /// session's image allowance: counted when the clip is admitted for
    /// upload. None when the clip was reduced to its layout.
    let pictures: [ClipPicture]

    init(
        clipId: String, events: [JSON], startedAtMs: Int64?, endedAtMs: Int64?, approxBytes: Int? = nil,
        pictures: [ClipPicture] = []
    ) {
        self.clipId = clipId
        self.startedAtMs = startedAtMs
        self.endedAtMs = endedAtMs
        if let layout = WireframeRasterBudget.layoutOnlyIfNeeded(events) {
            self.events = layout
            self.approxBytes = JSON.array(layout).encoded().utf8.count
            self.pictures = []
        } else {
            self.events = events
            self.approxBytes = approxBytes ?? JSON.array(events).encoded().utf8.count
            self.pictures = pictures
        }
    }
}

/// What the replay controller needs from a screen recorder; lets tests stand
/// in for the wireframe recorder. Every method is called on the client's
/// queue; a recorder that needs the main thread hops there itself.
protocol ReplaySource: AnyObject {
    var isRunning: Bool { get }
    func start()
    func stop()
    func clearBuffer()

    /// Whether any frame was captured at or after `sinceMs` and before
    /// `untilMs`.
    func hasFrames(sinceMs: Int64?, untilMs: Int64?) -> Bool

    /// Whether anything was recorded at or after `sinceMs` and before
    /// `untilMs`: a frame that showed a change, the app leaving, or a
    /// touch. False for a screen at rest, whose only frame is the one
    /// carried over from before; a streamed segment of it would repeat
    /// what was uploaded.
    func hasActivity(sinceMs: Int64, untilMs: Int64) -> Bool

    /// The app left the foreground: nothing is on screen from now on. Told
    /// before the segment cut on the way out, so that segment ends with
    /// the app away whichever of the two hears of the background first.
    /// True when what recorded it is stamped this millisecond, by this
    /// call or just before it; false when it was recorded earlier, or the
    /// source records no such thing.
    @discardableResult
    func appLeft() -> Bool

    /// Makes one clip of what was on screen at or after `sinceMs` and before
    /// `untilMs` (now when nil). The frames are chosen when this is called.
    /// Nil when nothing was on screen then, or when the window is empty or
    /// inverted (`sinceMs` at or after its end).
    func captureRecording(clipId: String, sinceMs: Int64?, untilMs: Int64?) -> SessionRecordingPayload?

    /// The same clip for an upload that counts against the replay budget
    /// of `session`: a source that inlines pictures holds the ones the clip
    /// carries in that session's image allowance and leaves out those that
    /// do not fit it (`SessionRecordingPayload.pictures`).
    func captureRecording(
        clipId: String, sinceMs: Int64?, untilMs: Int64?, countedFor session: String?
    ) -> SessionRecordingPayload?

    /// Where the session's frames from `sinceMs` to `untilMs` have to be
    /// cut into segments of their own, so that each keeps its pictures
    /// within the 128 KiB of data URLs a segment allows
    /// (`WireframeRasterBudget`): the start of each segment after the
    /// first, in order. Empty when one segment holds them.
    func rasterCuts(sinceMs: Int64, untilMs: Int64) -> [Int64]

    /// How the screen capture kept up since `resetCaptureStats`; nil for a
    /// source without a capture loop.
    var captureStats: CapturePacer.Stats? { get }

    /// A new session: its capture stats count from zero.
    func resetCaptureStats()
}

extension ReplaySource {
    func captureRecording(
        clipId: String, sinceMs: Int64?, untilMs: Int64?, countedFor session: String?
    ) -> SessionRecordingPayload? {
        captureRecording(clipId: clipId, sinceMs: sinceMs, untilMs: untilMs)
    }

    func hasActivity(sinceMs: Int64, untilMs: Int64) -> Bool { hasFrames(sinceMs: sinceMs, untilMs: untilMs) }
    @discardableResult
    func appLeft() -> Bool { false }
    func rasterCuts(sinceMs: Int64, untilMs: Int64) -> [Int64] { [] }
    var captureStats: CapturePacer.Stats? { nil }
    func resetCaptureStats() {}
}
