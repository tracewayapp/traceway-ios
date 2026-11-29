import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import Traceway

/// What a start finds while the app's files cannot be read: the device is
/// locked and the files are protected (Data Protection), and the system
/// started the app in the background. The files of the last run (a crash, a
/// hang, the installation's state, queued batches, the buffer) stay as they
/// are for a start that can read them. `chmod 000` stands in for the lock:
/// the tests are skipped for root, who reads any file.
final class UnreadableFilesTests: XCTestCase {
    private let crash = """
        TRACEWAY_SIGNAL_V1
        signal=11
        time=1700000000
        appVersion=1.4.0
        ---FRAMES---
        0x100123
        """

    private func lock(_ file: URL) throws {
        try XCTSkipIf(getuid() == 0, "root reads any file")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        addTeardownBlock { self.unlock(file) }
        XCTAssertNil(try? Data(contentsOf: file), "the file cannot be read")
    }

    private func unlock(_ file: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func age(_ file: URL, days: Double) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -days * 86_400)], ofItemAtPath: file.path
        )
    }

    private func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }

    // MARK: - Crash records

    func testACrashRecordThatCannotBeReadWaitsForAStartThatCan() throws {
        let dir = scratchDirectory(self)
        let file = dir.appendingPathComponent("crash-1.tw")
        try crash.write(to: file, atomically: true, encoding: .utf8)
        try lock(file)
        XCTAssertTrue(CrashRecordStore.convertPending(dir: dir).isEmpty)
        XCTAssertTrue(exists(file), "left for a start that can read it")
        unlock(file)
        let records = CrashRecordStore.convertPending(dir: dir)
        XCTAssertEqual(records.map { $0.signal }, [11])
        XCTAssertFalse(exists(file), "removed once it was read")
    }

    func testAFileThatIsNoCrashRecordIsRemovedOnceRead() throws {
        let dir = scratchDirectory(self)
        let file = dir.appendingPathComponent("crash-2.tw")
        try "not a record".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(CrashRecordStore.convertPending(dir: dir).isEmpty)
        XCTAssertFalse(exists(file), "a file that cannot be reported does not come back at every start")
    }

    func testACrashRecordThatCouldNotBeReadForAWeekIsGivenUp() throws {
        let dir = scratchDirectory(self)
        let file = dir.appendingPathComponent("crash-3.tw")
        try crash.write(to: file, atomically: true, encoding: .utf8)
        try age(file, days: 8)
        try lock(file)
        XCTAssertTrue(CrashRecordStore.convertPending(dir: dir).isEmpty)
        XCTAssertFalse(exists(file), "unreadable for good")
    }

    // MARK: - The hang that ended a run

    private func leaveFatalHang(in dir: URL) throws -> URL {
        let hang = AppHangReport(
            blockedMs: 3000, startedAtMs: Clock.nowMs() - 60_000, traceBody: "\n#00 0x1234 ShopApp",
            attributes: [:], resource: [:], fatal: false
        )
        let file = dir.appendingPathComponent(AppHangMonitor.fileName)
        try hang.encoded().encodedData().write(to: file)
        return file
    }

    func testAFatalHangThatCannotBeReadWaitsForAStartThatCan() throws {
        let dir = scratchDirectory(self)
        let file = try leaveFatalHang(in: dir)
        try lock(file)
        XCTAssertNil(AppHangMonitor.takeFatal(directory: dir))
        XCTAssertTrue(exists(file), "left for a start that can read it")
        unlock(file)
        XCTAssertEqual(AppHangMonitor.takeFatal(directory: dir)?.blockedMs, 3000)
        XCTAssertFalse(exists(file), "removed once it was read")
        XCTAssertNil(AppHangMonitor.takeFatal(directory: dir))
    }

    func testAFatalHangThatCouldNotBeReadForAWeekIsGivenUp() throws {
        let dir = scratchDirectory(self)
        let file = try leaveFatalHang(in: dir)
        try age(file, days: 8)
        try lock(file)
        XCTAssertNil(AppHangMonitor.takeFatal(directory: dir))
        XCTAssertFalse(exists(file))
    }

    // MARK: - The installation's state

    func testStateThatCannotBeReadIsNotReplacedByAnEmptyOne() throws {
        let dir = scratchDirectory(self)
        let file = dir.appendingPathComponent("state.json")
        let first = StateStore(directory: dir, destination: "d")
        first.load()
        XCTAssertTrue(first.persistent)
        first.set("instanceUid", "installation-1")
        first.flush()
        // (Its write a quarter of a second after the `set` would make the
        // file a new one.)
        first.seal()
        try lock(file)

        // The start with the device locked: nothing of the state is known.
        let locked = StateStore(directory: dir, destination: "d")
        locked.load()
        XCTAssertNil(locked.get("instanceUid"))
        XCTAssertFalse(locked.persistent, "nothing of this run outlives it")
        locked.set("instanceUid", "installation-2")
        XCTAssertEqual(locked.get("instanceUid"), "installation-2", "the run itself has its state")
        locked.flush()
        unlock(file)
        // The device was unlocked while that run went on.
        locked.set("session", "another")
        locked.flush()
        locked.seal()

        let next = StateStore(directory: dir, destination: "d")
        next.load()
        XCTAssertEqual(next.get("instanceUid"), "installation-1", "the installation is the one it was")
        XCTAssertNil(next.get("session"))
    }

    func testStateThatCouldNotBeReadForAWeekIsStartedAgain() throws {
        let dir = scratchDirectory(self)
        let file = dir.appendingPathComponent("state.json")
        let first = StateStore(directory: dir, destination: "d")
        first.set("instanceUid", "installation-1")
        first.flush()
        // (Its write a quarter of a second after the `set` would make the
        // file a new one.)
        first.seal()
        try age(file, days: 8)
        try lock(file)
        let later = StateStore(directory: dir, destination: "d")
        later.load()
        XCTAssertTrue(later.persistent)
        later.set("instanceUid", "installation-2")
        later.flush()
        later.seal()
        unlock(file)
        let next = StateStore(directory: dir, destination: "d")
        next.load()
        XCTAssertEqual(next.get("instanceUid"), "installation-2")
    }

    func testStateThatIsNotJSONIsStartedAgain() throws {
        let dir = scratchDirectory(self)
        try Data("{not json".utf8).write(to: dir.appendingPathComponent("state.json"))
        let store = StateStore(directory: dir, destination: "d")
        store.load()
        XCTAssertTrue(store.persistent)
        store.set("instanceUid", "installation-2")
        store.flush()
        store.seal()
        let next = StateStore(directory: dir, destination: "d")
        next.load()
        XCTAssertEqual(next.get("instanceUid"), "installation-2")
    }

    // MARK: - Queued batches and the buffer

    func testAQueuedBatchThatCannotBeReadStaysQueued() throws {
        let dir = scratchDirectory(self)
        let http = FakeHTTP()
        let logs = try XCTUnwrap(URL(string: "https://traceway.test/api/otel/v1/logs"))
        let outbox = Outbox(directory: dir, destinations: ["logs": OtlpDestination(url: logs, headers: [:])],
                            transport: http, now: Outbox.monotonicMs)
        outbox.claim()
        addTeardownBlock { outbox.dispose() }
        XCTAssertTrue(outbox.add(kind: "logs", body: Data("the last error".utf8), gzipped: false))
        let queued = fileNames(dir).filter { $0.hasSuffix(".pb") }
        XCTAssertEqual(queued.count, 1)
        let file = dir.appendingPathComponent(queued[0])
        try lock(file)
        XCTAssertTrue(drains(outbox))
        XCTAssertTrue(http.requests.isEmpty)
        XCTAssertTrue(exists(file), "left for a drain that can read it")
        unlock(file)
        XCTAssertTrue(drains(outbox))
        XCTAssertEqual(http.requests.map { String(decoding: $0.plain, as: UTF8.self) }, ["the last error"])
        XCTAssertFalse(exists(file))
    }

    func testABufferThatCannotBeReadIsLeft() throws {
        let dir = scratchDirectory(self)
        let file = dir.appendingPathComponent("buffer.json")
        try Data(#"{"v":1}"#.utf8).write(to: file)
        try lock(file)
        let persistence = BufferPersistence(directory: dir, destination: "d")
        XCTAssertTrue(persistence.load(sessionId: "s1", maxAgeMs: 600_000, maxBytes: 1_000_000).isEmpty)
        persistence.waitForWrites()
        XCTAssertTrue(exists(file), "left for a start that can read it")
        unlock(file)
        // Read, and not what this version saves: dropped.
        XCTAssertTrue(persistence.load(sessionId: "s1", maxAgeMs: 600_000, maxBytes: 1_000_000).isEmpty)
        persistence.waitForWrites()
        XCTAssertFalse(exists(file))
    }
}
