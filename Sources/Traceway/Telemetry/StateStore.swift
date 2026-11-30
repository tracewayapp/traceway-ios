import Foundation

/// Small key-value state the SDK keeps between app starts: the OpAMP
/// instance uid, the last applied remote config, the current session,
/// trigger progress. One JSON file; without a directory it lives in memory
/// only, and so it does for the run that found the file unreadable (see
/// `LeftFile`). Used on the client's queue; writes happen on a queue of
/// their own.
final class StateStore {
    let destination: String?
    private let directory: URL?
    private var values: [String: JSON] = [:]
    private var writeScheduled = false
    /// Set when a newer client took over the file: nothing is written then.
    private var sealed = false
    /// Set when the file was there and could not be read (`load`): nothing
    /// is written over it in this run.
    private var unreadable = false
    private let writer = DispatchQueue(label: "app.traceway.state", qos: .utility)
    private let lock = NSLock()

    init(directory: URL?, destination: String? = nil) {
        self.directory = directory
        self.destination = destination
    }

    /// Whether values outlive this run.
    var persistent: Bool {
        lock.lock(); defer { lock.unlock() }
        return directory != nil && !unreadable
    }

    private var file: URL? { directory?.appendingPathComponent("state.json") }

    func load() {
        guard let file = file else { return }
        guard let data = try? Data(contentsOf: file) else {
            // There and not readable now (the device is locked): this run
            // keeps its state in memory and leaves the file as it is, or an
            // empty state would be written over the installation's.
            if LeftFile.waitsForALaterStart(file) {
                lock.lock()
                unreadable = true
                lock.unlock()
            }
            return
        }
        guard let decoded = try? JSON.parse(data).object else { return }
        // State saved for other destinations (another project's token) is
        // not this installation's.
        if decoded["destination"]?.string == destination {
            lock.lock()
            values = decoded
            lock.unlock()
        }
    }

    func get(_ key: String) -> JSON? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }

    func set(_ key: String, _ value: JSON?) {
        lock.lock()
        if let value = value, !value.isNull { values[key] = value } else { values.removeValue(forKey: key) }
        let schedule = !writeScheduled
        writeScheduled = true
        lock.unlock()
        if schedule {
            writer.asyncAfter(deadline: .now() + .milliseconds(250)) { self.write() }
        }
    }

    /// Stops writing the file for good: a newer client owns it now.
    func seal() {
        lock.lock()
        sealed = true
        lock.unlock()
    }

    /// Writes now; returns once the file is on disk.
    func flush() {
        writer.sync { self.write() }
    }

    private func write() {
        lock.lock()
        writeScheduled = false
        var snapshot = values
        let sealed = self.sealed || unreadable
        lock.unlock()
        guard !sealed, let file = file, let directory = directory else { return }
        if let destination = destination { snapshot["destination"] = .string(destination) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSON.object(snapshot).encodedData().write(to: file, options: .atomic)
        } catch {
            // State is a convenience; losing it only costs a fresh id or config.
        }
    }
}

/// A file an earlier run left that is there and cannot be read now. While
/// the device is locked, the files of an app with Data Protection cannot be
/// read (nor any app's before the first unlock after a restart), and the
/// system may start the app then, in the background. Such a file is left
/// where it is for a start that can read it: removed, or written over, the
/// crash, the hang or the installation's state in it would be lost unread.
enum LeftFile {
    /// A file not written for this long that still cannot be read is
    /// unreadable for good, and given up.
    static let unreadableMaxAge: TimeInterval = 7 * 86_400

    /// Whether `file`, which could not be read, is left for a later start:
    /// when it is there and was written less than `unreadableMaxAge` ago.
    static func waitsForALaterStart(_ file: URL, now: Date = Date()) -> Bool {
        guard let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        else { return false }
        return now.timeIntervalSince(modified) < unreadableMaxAge
    }
}
