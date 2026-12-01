import XCTest
@testable import AppKitLogKit

/// Invariant: "the bytes are on disk" must mean what it says.
///
/// `flushBlocking` is the call a crash handler makes with half a second left to live. If it can
/// return `true` while a batch is still in memory, or `false` while everything is durable, the
/// caller makes the wrong decision at the worst possible moment — and nobody notices, because a log
/// pipeline that lies still looks healthy.
final class LogFlushSemanticsTests: LogKitTestCase {
    /// Returned `true` ⇒ every record accepted *before* the call is readable from the file on disk,
    /// with no second flush anywhere in between.
    func testFlushBlockingReturnsTrueOnlyWithEveryAcceptedRecordOnDisk() throws {
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig { $0.maxFileBytes = 8 * 1024; $0.totalBudgetBytes = 256 * 1024 }))
        for index in 0..<120 {
            kit.info("line-\(index)", tag: "flush")
        }
        XCTAssertTrue(kit.flushBlocking(timeout: 10))

        // Read straight off the filesystem: no second flush is allowed to make this true.
        let records = try readAll(kit)
        XCTAssertEqual(records.map { Int($0.seq) }, Array(0..<120))
        XCTAssertEqual(records.map(\.message), (0..<120).map { "line-\($0)" })
        XCTAssertEqual(kit.stats().queuedRecords, 0, "nothing may be left in the queue after a successful flush")
    }

    /// A flush that times out must cost *nothing*: the records stay in the queue and land afterwards.
    func testATimedOutFlushLosesNothing() throws {
        let stall = WriterStall()
        var seams = makeSeams()
        seams.wallMillis = {
            stall.stallWriterOnce()
            return 1_700_000_000_000
        }
        let kit = LogKit(seams: seams)
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig { $0.maxFileBytes = 64 * 1024; $0.totalBudgetBytes = 256 * 1024 }))

        kit.info("blocked-0", tag: "timeout")
        XCTAssertEqual(stall.entered.wait(timeout: .now() + 5), .success, "the writer never reached the stall")

        // The writer is parked, so a short flush *must* report failure rather than block forever.
        XCTAssertFalse(kit.flushBlocking(timeout: 0.2), "a flush that cannot reach the writer must time out")
        // …and the record it could not flush is still pending, not dropped. (`stats()` would block
        // until the writer is free, so the queue is observed through the drop counter instead.)
        XCTAssertEqual(kit.droppedRecordCount(), 0)

        stall.releaseWriter()
        XCTAssertTrue(kit.flushBlocking(timeout: 10), "the deferred records must flush once the writer is free")
        XCTAssertEqual(try readAll(kit).map(\.message), ["blocked-0"], "a timed-out flush must not lose the record")
    }

    /// `LogKit` documents "any thread may call any method". The writer queue is a thread too: `sync`ing
    /// onto it from inside it freezes for good, and every later record would sit in the queue forever.
    ///
    /// ⚠️ If this ever regresses, the run *hangs* rather than failing cleanly (the deadlocked writer
    /// queue keeps the process alive after the 5-second watchdog fires). A hung `AppKitLogKitTests`
    /// run whose last started case is this one means `stats()` went back to `writerQueue.sync`.
    func testStatsOnTheWriterQueueDoesNotDeadlock() throws {
        let box = LogKitBox()
        let captured = Captured<LogKitStats?>(nil)
        let elapsed = Captured<TimeInterval>(-1)
        let done = DispatchSemaphore(value: 0)

        var seams = makeSeams()
        seams.wallMillis = {
            // Off the main thread ⇒ this is the writer queue, mid-`ensureActiveFile`.
            if !Thread.isMainThread {
                let started = DispatchTime.now()
                let stats = box.kit?.stats()
                captured.set(stats)
                elapsed.set(Double(DispatchTime.now().uptimeNanoseconds &- started.uptimeNanoseconds) / 1_000_000_000)
                done.signal()
            }
            return 1_700_000_000_000
        }
        let kit = LogKit(seams: seams)
        box.kit = kit
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig()))
        kit.info("trigger the writer", tag: "reentrancy")

        XCTAssertEqual(
            done.wait(timeout: .now() + 5),
            .success,
            "stats() called from the writer queue itself deadlocked"
        )
        let stats = try XCTUnwrap(captured.value, "stats() returned nothing")
        XCTAssertEqual(stats.formatVersion, LogFormat.formatVersion)
        XCTAssertGreaterThanOrEqual(elapsed.value, 0)
        XCTAssertLessThan(elapsed.value, 5)
    }

    /// Same re-entrancy, but for the durability call. Timing out *from the writer queue* would report
    /// "your logs are not durable" to a crash handler that is in fact the only writer alive.
    func testFlushBlockingOnTheWriterQueueReturnsTrueInsteadOfTimingOut() throws {
        let box = LogKitBox()
        let captured = Captured<Bool?>(nil)
        let elapsed = Captured<TimeInterval>(-1)
        let done = DispatchSemaphore(value: 0)

        var seams = makeSeams()
        seams.elapsedNanos = {
            if !Thread.isMainThread {
                let started = DispatchTime.now()
                let flushed = box.kit?.flushBlocking(timeout: 0.5)
                captured.set(flushed)
                elapsed.set(Double(DispatchTime.now().uptimeNanoseconds &- started.uptimeNanoseconds) / 1_000_000_000)
                done.signal()
            }
            return 1_000_000_000
        }
        let kit = LogKit(seams: seams)
        box.kit = kit
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig()))
        kit.error("re-entrant flush", tag: "reentrancy")

        XCTAssertEqual(
            done.wait(timeout: .now() + 5),
            .success,
            "flushBlocking() called from the writer queue itself deadlocked"
        )
        XCTAssertEqual(captured.value, true, "a flush made from the writer queue must not report a timeout")
        XCTAssertLessThan(elapsed.value, 5)

        // Whatever the re-entrant call decided, the record itself must still reach the file.
        XCTAssertTrue(kit.flushBlocking(timeout: 10))
        XCTAssertEqual(try readAll(kit).map(\.message), ["re-entrant flush"])
    }

    /// A write that failed must never be reported as durable — that is exactly the "logs silently
    /// stopped existing" failure a `fatal()` caller cannot recover from.
    func testAPersistenceFailureFlushesAsFailure() throws {
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig { $0.maxFileBytes = 4 * 1024; $0.totalBudgetBytes = 16 * 1024 }))
        kit.info("before", tag: "io")
        XCTAssertTrue(kit.flushBlocking(timeout: 5))
        XCTAssertTrue(kit.isHealthy)

        // Every later write has to fail, deterministically: `purge()` closes the active handle (an
        // open handle keeps writing into an unlinked inode and would never report a failure), then the
        // archive directory becomes a regular file so no new archive can be created inside it.
        XCTAssertEqual(kit.purge(), 1)
        try FileManager.default.removeItem(at: directory)
        XCTAssertTrue(FileManager.default.createFile(atPath: directory.path, contents: Data("blocker".utf8)))

        kit.error("never durable", tag: "io")
        XCTAssertFalse(kit.flushBlocking(timeout: 2), "a failed write must not flush as success")
        XCTAssertFalse(kit.isHealthy, "isHealthy must reflect the failed write")
        XCTAssertFalse(kit.stats().persistenceHealthy)
        XCTAssertFalse(kit.fatal(tag: "crash", message: "boom"), "fatal() reports its flush")
        XCTAssertTrue(try readAll(kit).isEmpty, "nothing can have been persisted into a blocked directory")
    }

    /// The async variant of the same contract, plus the pre-install no-op.
    func testAsyncFlushAgreesWithTheBlockingOne() async throws {
        let kit = LogKit(seams: makeSeams())
        let beforeInstall = await kit.flush()
        XCTAssertTrue(beforeInstall, "a flush before install is vacuously true")

        XCTAssertTrue(kit.install(directory: directory, config: makeConfig()))
        kit.info("async", tag: "flush")
        let flushed = await kit.flush()
        XCTAssertTrue(flushed)
        XCTAssertEqual(try readAll(kit).map(\.message), ["async"])
    }

    /// Before `install()` every write entry point is a silent no-op: no throw, no crash, no file.
    func testEveryWriteEntryPointIsSilentBeforeInstall() throws {
        let kit = LogKit(seams: makeSeams())
        XCTAssertFalse(kit.isInstalled)

        kit.verbose("v", tag: "t")
        kit.debug("d", tag: "t")
        kit.info("i", tag: "t")
        kit.warning("w", tag: "t")
        kit.error("e", tag: "t")
        kit.log(.error, tag: "t", message: "explicit")
        XCTAssertTrue(kit.fatal(tag: "crash", message: "boom"), "the flush under fatal is vacuously true")

        XCTAssertTrue(kit.flushBlocking(timeout: 1))
        XCTAssertTrue(kit.archiveURLs().isEmpty)
        XCTAssertEqual(kit.purge(), 0)
        XCTAssertEqual(kit.droppedRecordCount(), 0)
        XCTAssertFalse(kit.isHealthy, "an uninstalled pipeline is not persisting anything")

        let stats = kit.stats()
        XCTAssertTrue(stats.files.isEmpty)
        XCTAssertEqual(stats.totalBytes, 0)
        XCTAssertEqual(stats.queuedRecords, 0)
        XCTAssertEqual(stats.nextSequence, 0)
        XCTAssertFalse(stats.persistenceHealthy)

        let destination = directory.appendingPathComponent("nothing.zip")
        XCTAssertFalse(kit.export(to: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }
}

/// A one-shot box so a seam closure can call back into the `LogKit` that owns it, which cannot be
/// captured before it exists.
final class LogKitBox: @unchecked Sendable {
    var kit: LogKit?
}

/// Lock-protected capture for values produced on another thread. Written as a class rather than a
/// captured `var` so the read in the assertion is unambiguously after the write.
final class Captured<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ newValue: Value) {
        lock.lock()
        storage = newValue
        lock.unlock()
    }
}
