import XCTest
@testable import AppKitLogKit

/// Invariant: the queue is a **bounded, order-preserving** buffer, and the only total order is the
/// record `seq` assigned at admission.
///
/// Two ways this silently breaks: the queue drops the newest lines instead of the oldest (so the crash
/// context is exactly what disappears), or two threads write one record's fields across another's.
final class LogQueueAndConcurrencyTests: LogKitTestCase {
    /// A full queue drops the **oldest** record and counts the drop; the newest lines survive.
    func testAFullQueueDropsTheOldestRecord() throws {
        let stall = WriterStall()
        var seams = makeSeams()
        seams.wallMillis = {
            stall.stallWriterOnce()
            return 1_700_000_000_000
        }
        let kit = LogKit(seams: seams)
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig {
            $0.queueCapacity = 4
            $0.maxFileBytes = 64 * 1024
            $0.totalBudgetBytes = 512 * 1024
        }))

        // r0 is taken off the queue by the writer and parked inside the seam, so everything that
        // follows accumulates in the bounded queue while nothing is draining.
        kit.info("r0", tag: "queue")
        XCTAssertEqual(stall.entered.wait(timeout: .now() + 5), .success, "the writer never reached the stall")
        for index in 1...9 {
            kit.info("r\(index)", tag: "queue")
        }
        // 10 accepted, 1 already drained by the writer, capacity 4 ⇒ r1…r5 had to go.
        XCTAssertEqual(kit.droppedRecordCount(), 5, "the drop counter must count exactly the evicted records")

        stall.releaseWriter()
        XCTAssertTrue(kit.flushBlocking(timeout: 10))

        let messages = try readAll(kit).map(\.message)
        XCTAssertEqual(
            messages,
            ["r0", "r6", "r7", "r8", "r9"],
            "a full queue must drop the oldest lines and keep the newest ones"
        )
        let stats = kit.stats()
        XCTAssertEqual(stats.queuedRecords, 0)
        XCTAssertEqual(stats.droppedRecords, 5)
        // The drops still consumed their seq: the surviving seqs are a strictly increasing subset.
        let seqs = try readAll(kit).map(\.seq)
        XCTAssertEqual(seqs, seqs.sorted())
        XCTAssertEqual(Set(seqs).count, seqs.count)
    }

    /// Concurrent writers: every record ends up as the writer that logged it wrote it, `seq` is unique
    /// and strictly increasing, and per-writer order is preserved. "Interleaved" here means one
    /// record's fields landing in another's line.
    func testConcurrentWritersNeverInterleaveAndKeepSeqUnique() throws {
        let writers = 8
        let perWriter = 120
        let kit = LogKit() // production seams: this test is about real threads, not injected ones
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig {
            $0.queueCapacity = 8_192
            $0.maxFileBytes = 64 * 1024
            $0.totalBudgetBytes = 8 * 1024 * 1024
            $0.maxFileCount = 64
        }))

        DispatchQueue.concurrentPerform(iterations: writers) { writer in
            for index in 0..<perWriter {
                kit.info("w\(writer):\(index)", tag: "w\(writer)")
            }
        }
        XCTAssertTrue(kit.flushBlocking(timeout: 30))

        let records = try readAll(kit)
        XCTAssertEqual(records.count, writers * perWriter, "no record may be lost or duplicated")
        XCTAssertEqual(kit.droppedRecordCount(), 0)

        // `seq` is the format's total order: unique, gapless, and strictly increasing file by file.
        XCTAssertEqual(records.map { Int($0.seq) }, Array(0..<(writers * perWriter)))
        for record in records {
            let parts = record.message.split(separator: ":", omittingEmptySubsequences: false)
            XCTAssertEqual(parts.count, 2, "record \(record.message) has a corrupt message field")
            XCTAssertEqual(String(parts[0]), record.tag, "record \(record.message) carries another writer's tag")
        }
        for writer in 0..<writers {
            let messages = records
                .filter { $0.tag == "w\(writer)" }
                .map { record in Int(record.message.split(separator: ":").last ?? "") ?? -1 }
            XCTAssertEqual(messages, Array(0..<perWriter), "writer \(writer) was reordered")
        }

        // Every frame must be a complete, authenticated run of records — a half-written batch would
        // show up as an authentication failure here.
        for url in kit.archiveURLs() {
            let detailed = try LogArchiveReader.readDetailed(url: url, privateKey: generated.privateKey)
            XCTAssertEqual(detailed.diagnostics.authenticationFailures, 0)
            XCTAssertEqual(detailed.diagnostics.resyncs, 0)
            XCTAssertEqual(detailed.diagnostics.truncatedTailBytes, 0)
            let frameSeqs = detailed.records.map(\.seq)
            XCTAssertEqual(frameSeqs, frameSeqs.sorted())
        }
    }

    /// `LogKit` documents "any thread may call any method": logging, flushing, reading stats and listing
    /// archives at the same time must not lose a record or corrupt the pipeline.
    func testEveryEntryPointIsUsableFromManyThreadsAtOnce() throws {
        let kit = LogKit()
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig {
            $0.queueCapacity = 4_096
            $0.maxFileBytes = 16 * 1024
            $0.totalBudgetBytes = 4 * 1024 * 1024
            $0.maxFileCount = 256
        }))
        let loggers = 4
        let perLogger = 150

        DispatchQueue.concurrentPerform(iterations: 8) { slot in
            switch slot {
            case 0..<loggers:
                for index in 0..<perLogger {
                    kit.info("s\(slot):\(index)", tag: "s\(slot)")
                }
            case loggers:
                for _ in 0..<40 { _ = kit.stats() }
            case loggers + 1:
                for _ in 0..<40 { _ = kit.flushBlocking(timeout: 30) }
            default:
                for _ in 0..<40 { _ = kit.archiveURLs() }
            }
        }
        XCTAssertTrue(kit.flushBlocking(timeout: 30))

        let records = try readAll(kit)
        XCTAssertEqual(records.count, loggers * perLogger)
        XCTAssertEqual(records.map { Int($0.seq) }, Array(0..<(loggers * perLogger)))
    }

    /// Truncation happens on a **UTF-8 scalar boundary**: a cut inside a multi-byte character would be
    /// re-decoded as `U+FFFD` by the other platform, and the line's identity would be lost.
    func testTruncationNeverSplitsAMultiByteCharacter() throws {
        var config = config!
        config.maxMessageBytes = 200
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: config))

        kit.info(String(repeating: "中", count: 200), tag: "cut")   // 3 bytes each → 600 bytes
        kit.info(String(repeating: "🚀", count: 200), tag: "cut")   // 4 bytes each → 800 bytes
        kit.info(String(repeating: "a", count: 500), tag: "cut")    // single-byte control case
        XCTAssertTrue(kit.flushBlocking(timeout: 10))

        let messages = try readAll(kit).map(\.message)
        XCTAssertEqual(messages.count, 3)
        for message in messages {
            XCTAssertTrue(message.hasSuffix("…[truncated]"), "an over-long message is truncated, never dropped")
            XCTAssertFalse(
                message.unicodeScalars.contains { $0.value == 0xFFFD },
                "truncation cut through a multi-byte character"
            )
            XCTAssertLessThanOrEqual(message.utf8.count, config.maxMessageBytes)
        }
        XCTAssertEqual(messages[0], String(repeating: "中", count: 62) + "…[truncated]")
        XCTAssertEqual(messages[1], String(repeating: "🚀", count: 46) + "…[truncated]")
        XCTAssertEqual(messages[2], String(repeating: "a", count: 186) + "…[truncated]")
    }

    /// The boundary arithmetic itself, where an off-by-one is invisible in an end-to-end test.
    func testTheTruncationBoundaryIsExact() {
        let marker = "…[truncated]"
        let markerBytes = marker.utf8.count

        // Under the limit: untouched.
        XCTAssertEqual(LogKit.truncate(String(repeating: "中", count: 66), limit: 200), String(repeating: "中", count: 66))
        // Exactly the limit: untouched (the comparison is `>`, not `>=`).
        XCTAssertEqual(LogKit.truncate(String(repeating: "中", count: 64), limit: 192), String(repeating: "中", count: 64))
        // One byte over: the 200-byte budget leaves 200 - 14 (the marker) = 186, which lands inside
        // the 63rd character, so it has to back off to 62 characters (186 bytes).
        let truncated = LogKit.truncate(String(repeating: "中", count: 100), limit: 200)
        XCTAssertEqual(truncated, String(repeating: "中", count: 62) + marker)
        XCTAssertEqual(truncated.utf8.count, 186 + markerBytes)
        // A landing that is already on a boundary must not lose a character.
        XCTAssertEqual(
            LogKit.truncate(String(repeating: "中", count: 100), limit: 195),
            String(repeating: "中", count: 60) + marker
        )
        // Pure ASCII is cut exactly at the budget.
        XCTAssertEqual(LogKit.truncate(String(repeating: "a", count: 500), limit: 100), String(repeating: "a", count: 86) + marker)
        // Short strings and empty input pass straight through.
        XCTAssertEqual(LogKit.truncate("", limit: 128), "")
        XCTAssertEqual(LogKit.truncate("hello", limit: 128), "hello")
    }

    /// Tags are bounded on disk too (`maxTagBytes`), and the same scalar-boundary rule applies.
    func testOverlongTagsAreTruncatedOnAScalarBoundary() throws {
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig()))
        kit.info("tagged", tag: String(repeating: "中", count: 200))
        XCTAssertTrue(kit.flushBlocking(timeout: 10))

        let tag = try XCTUnwrap(try readAll(kit).first?.tag)
        XCTAssertLessThanOrEqual(tag.utf8.count, LogFormat.maxTagBytes)
        XCTAssertFalse(tag.unicodeScalars.contains { $0.value == 0xFFFD })
        XCTAssertEqual(tag, String(repeating: "中", count: 85), "255 bytes fits 85 whole 3-byte characters")
    }
}
