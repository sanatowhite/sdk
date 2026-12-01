import XCTest
@testable import AppKitLogKit

/// Invariant: the directory never grows without bound, and "oldest" always means "smallest
/// `fileSeq`" — never `mtime`, which a device clock change, an NTP correction or `adb pull` inverts.
///
/// These are the rules that decide *which* file a support engineer still has when the device is out
/// of space. Getting them wrong loses the newest lines (the crash context) while keeping the oldest.
final class LogStoreRotationTests: LogKitTestCase {
    private static let fileNamePattern = try! NSRegularExpression(
        pattern: #"^logkit-(\d{12})-(\d{13})-([A-Za-z0-9_]{1,23})\.logkit$"#
    )

    /// `logkit-<seq:012d>-<millis:013d>-<tag>.logkit`, first file `fileSeq = 0`, and the zero padding
    /// means lexical order == write order (a reader or a plain `ls` must not need to parse the name).
    func testFileNamesStartAtZeroAndSortInWriteOrder() throws {
        let seams = makeSeams(wallMillis: { 1_700_000_000_000 })
        let kit = LogKit(seams: seams)
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig {
            $0.maxFileBytes = 4 * 1024
            $0.totalBudgetBytes = 512 * 1024
            $0.maxFileCount = 48
        }))
        for index in 0..<400 {
            kit.info("line-\(index)-\(String(repeating: "x", count: 60))", tag: "names")
        }
        XCTAssertTrue(kit.flushBlocking(timeout: 20))

        let names = kit.archiveURLs().map(\.lastPathComponent)
        XCTAssertGreaterThan(names.count, 1, "a 4 KiB budget must produce several files")
        XCTAssertEqual(names, names.sorted(), "zero-padded names must already be in write order")

        for (index, name) in names.enumerated() {
            let match = try XCTUnwrap(
                Self.fileNamePattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
                "unexpected file name \(name)"
            )
            func group(_ number: Int) throws -> String {
                let range = try XCTUnwrap(Range(match.range(at: number), in: name))
                return String(name[range])
            }
            XCTAssertEqual(try group(1), String(format: "%012d", index), "fileSeq must be contiguous and start at 0")
            XCTAssertEqual(try group(2), "1700000000000", "the injected wall clock must appear verbatim")
            XCTAssertEqual(try group(3), "logtest")

            let header = try LogFileHeader.decode(from: Data(contentsOf: directory.appendingPathComponent(name)))
            XCTAssertEqual(Int(header.fileSeq), index, "the header's fileSeq must agree with the name")
            XCTAssertEqual(header.createdAtWallMillis, 1_700_000_000_000)
            XCTAssertEqual(header.processTag, "logtest")
            XCTAssertEqual(header.headerLength % LogFormat.headerAlignment, 0)
        }
    }

    /// `maxFileBytes` really rotates, and no file overshoots it by more than the one frame the writer
    /// had already committed to when it decided (rotation is decided *before* sealing).
    func testMaxFileBytesBoundsEveryFile() throws {
        let budget = 8 * 1024
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig {
            $0.maxFileBytes = budget
            $0.totalBudgetBytes = 512 * 1024
            $0.maxFileCount = 48
        }))
        for index in 0..<600 {
            kit.info("rotation-\(index)-\(String(repeating: "y", count: 40))", tag: "rotate")
        }
        XCTAssertTrue(kit.flushBlocking(timeout: 20))

        let stats = kit.stats()
        XCTAssertGreaterThan(stats.files.count, 2)
        XCTAssertEqual(stats.evictedFiles, 0, "the file count and byte budget are both generous here")
        for file in stats.files {
            let data = try Data(contentsOf: directory.appendingPathComponent(file.name))
            let header = try LogFileHeader.decode(from: data)
            // A brand-new file starts with a fresh header *and* its first frame, so the only
            // tolerated overshoot is that header plus one frame's own overhead.
            XCTAssertLessThanOrEqual(
                data.count,
                budget + header.headerLength + LogFormat.frameHeaderLength + LogFormat.tagLength,
                "\(file.name) overshot maxFileBytes"
            )
            XCTAssertEqual(file.sizeBytes, data.count)
        }
        // Nothing was lost to rotation: every record is still readable, in order.
        let records = try readAll(kit)
        XCTAssertEqual(records.map { Int($0.seq) }, Array(0..<600))
    }

    /// `maxFileCount` drops the **oldest** file — the newest lines are the crash context that matters.
    func testMaxFileCountEvictsTheOldestFiles() throws {
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig {
            $0.maxFileBytes = 2 * 1024
            $0.totalBudgetBytes = 256 * 1024 // the count, not the budget, is the binding constraint
            $0.maxFileCount = 3
        }))
        for index in 0..<300 {
            kit.info("evict-\(index)-\(String(repeating: "z", count: 40))", tag: "evict")
        }
        XCTAssertTrue(kit.flushBlocking(timeout: 20))

        let stats = kit.stats()
        XCTAssertEqual(stats.files.count, 3, "maxFileCount must bound the file count")
        XCTAssertGreaterThan(stats.evictedFiles, 0, "the test has to actually rotate past the limit")

        let surviving = stats.files.map(\.fileSeq)
        let newest = try XCTUnwrap(surviving.max())
        XCTAssertGreaterThan(newest, 2, "rotation must have gone past three files")
        XCTAssertEqual(surviving, Array((newest - 2)...newest), "the newest three files survive, oldest-first")
        XCTAssertEqual(
            LogDirectory.existingFiles(in: directory).map(\.sequence),
            surviving,
            "stats and the directory must agree"
        )

        // The evicted files took the oldest records with them; the newest ones are intact.
        let records = try readAll(kit)
        XCTAssertFalse(records.isEmpty)
        XCTAssertGreaterThan(records.first.map { Int($0.seq) } ?? -1, 0, "the first records were the ones that had to go")
        XCTAssertEqual(records.last.map { Int($0.seq) }, 299)
    }

    /// `totalBudgetBytes` bounds the directory even when the file count alone would allow more.
    func testTotalBudgetBoundsTheDirectory() throws {
        let budget = 12 * 1024
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig {
            $0.maxFileBytes = 2 * 1024
            $0.totalBudgetBytes = budget
            $0.maxFileCount = 64 // deliberately not the binding constraint
        }))
        for index in 0..<500 {
            kit.info(incompressibleMessage(index), tag: "budget")
        }
        XCTAssertTrue(kit.flushBlocking(timeout: 20))

        let stats = kit.stats()
        XCTAssertGreaterThan(stats.files.count, 2)
        XCTAssertGreaterThan(stats.evictedFiles, 0)
        XCTAssertLessThanOrEqual(stats.totalBytes, budget, "the directory must stay inside totalBudgetBytes")
        XCTAssertEqual(stats.totalBytes, stats.files.reduce(0) { $0 + $1.sizeBytes })
        XCTAssertEqual(stats.budgetBytes, budget)
        XCTAssertEqual(stats.totalBytes, LogDirectory.existingFiles(in: directory).reduce(0) { $0 + $1.size })
    }

    /// The `O_CREAT|O_EXCL` rule: a name that already exists is *skipped*, never reopened.
    ///
    /// Reopening it would append frames sealed with a brand-new content key and nonce salt into a file
    /// whose header advertises the old ones — GCM nonce reuse, the one mistake the format cannot
    /// survive, and the resulting file would not be recoverable at all.
    func testAnExistingFileNameIsSkippedInsteadOfTruncated() throws {
        let seams = makeSeams(wallMillis: { 1_700_000_000_000 })
        let store = try LogStore(
            directory: directory,
            config: makeConfig { $0.totalBudgetBytes = 256 * 1024 },
            seams: seams
        )

        // The file appears *after* the store scanned the directory — another process, or a clock that
        // went backwards. Its name is exactly the one the store is about to pick.
        let collidingName = LogDirectory.fileName(sequence: 0, createdAtMillis: 1_700_000_000_000, processTag: "logtest")
        let collidingURL = directory.appendingPathComponent(collidingName)
        let sentinel = Data("do-not-touch-this-file".utf8)
        try sentinel.write(to: collidingURL)

        store.append([record(0, message: "first")])
        store.flush()
        store.closeCurrentFile()

        XCTAssertEqual(
            try Data(contentsOf: collidingURL),
            sentinel,
            "the writer truncated a file it did not create — content key and nonce salt would be reused"
        )
        let files = LogDirectory.existingFiles(in: directory)
        XCTAssertEqual(files.map(\.sequence), [0, 1], "the collision must move the writer to the next fileSeq")
        let written = try XCTUnwrap(files.first { $0.sequence == 1 })
        XCTAssertEqual(
            written.url.lastPathComponent,
            LogDirectory.fileName(sequence: 1, createdAtMillis: 1_700_000_000_000, processTag: "logtest")
        )

        let detailed = try LogArchiveReader.readDetailed(url: written.url, privateKey: generated.privateKey)
        XCTAssertEqual(detailed.records.map(\.message), ["first"])
        XCTAssertEqual(detailed.header.fileSeq, 1)
    }

    /// The same rule on the *rotation* path: the retry has to happen every time a file is opened, not
    /// just for the first file of the process.
    func testARotationCollisionAlsoMovesToTheNextSequence() throws {
        let seams = makeSeams(wallMillis: { 1_700_000_000_000 })
        let config = makeConfig {
            $0.maxFileBytes = 1024
            $0.totalBudgetBytes = 256 * 1024
            $0.maxFileCount = 64
        }
        let store = try LogStore(directory: directory, config: config, seams: seams)

        // 900 characters of message: one frame is already bigger than `maxFileBytes` minus the frame
        // overhead, so every subsequent append rotates into a fresh file.
        store.append([record(0, message: String(repeating: "a", count: 900))])

        let squattedName = LogDirectory.fileName(sequence: 1, createdAtMillis: 1_700_000_000_000, processTag: "logtest")
        let squattedURL = directory.appendingPathComponent(squattedName)
        let sentinel = Data("squatted".utf8)
        try sentinel.write(to: squattedURL)

        for index in 1...3 {
            store.append([record(Int64(index), message: String(repeating: "a", count: 900))])
        }
        store.flush()
        store.closeCurrentFile()

        XCTAssertEqual(try Data(contentsOf: squattedURL), sentinel, "a rotation reused an existing name")
        let ours = LogDirectory.existingFiles(in: directory)
            .filter { $0.url.lastPathComponent != squattedName }
        XCTAssertEqual(ours.map(\.sequence), [0, 2, 3, 4], "the squatted sequence must be skipped, not reused")
        var decodedSeqs: [Int64] = []
        for file in ours {
            let detailed = try LogArchiveReader.readDetailed(url: file.url, privateKey: generated.privateKey)
            decodedSeqs.append(contentsOf: detailed.records.map(\.seq))
        }
        XCTAssertEqual(decodedSeqs, [0, 1, 2, 3], "every record must survive the skipped name")
    }

    /// File names are the only thing the writer trusts when it scans the directory, so the parser must
    /// be strict: a foreign file must never be mistaken for an archive (it would be evicted first, and
    /// a wrong `fileSeq` would let eviction delete the newest file instead of the oldest).
    func testTheNameParserRejectsForeignFiles() throws {
        XCTAssertNil(LogDirectory.parse("notes.txt"))
        XCTAssertNil(LogDirectory.parse("logkit--1700000000000-ios.logkit"), "the sequence field may not be empty")
        XCTAssertNil(LogDirectory.parse("logkit-000000000001-1700000000000-tag.txt"))
        XCTAssertNil(LogDirectory.parse("logkit-000000000001-1700000000000.logkit"), "the process tag is required")
        XCTAssertNil(LogDirectory.parse("logkit-000000000001-1700000000000-a-b.logkit"), "a tag may not contain '-'")

        let parsed = try XCTUnwrap(LogDirectory.parse("logkit-000000000042-1700000000123-ios.logkit"))
        XCTAssertEqual(parsed.sequence, 42)
        XCTAssertEqual(parsed.createdAtMillis, 1_700_000_000_123)
        XCTAssertEqual(parsed.processTag, "ios")
    }

    /// Process tags are sanitised into the name's `[A-Za-z0-9_]` field: `-` and `.` are separators, so
    /// a tag containing one would make the name ambiguous and unparseable.
    func testProcessTagsAreSanitisedIntoTheNameField() throws {
        XCTAssertEqual(LogDirectory.sanitizeProcessTag("My App 2.0"), "My_App_2_0")
        XCTAssertEqual(LogDirectory.sanitizeProcessTag(""), "ios")
        XCTAssertEqual(LogDirectory.sanitizeProcessTag("___"), "ios")
        XCTAssertEqual(
            LogDirectory.sanitizeProcessTag(String(repeating: "a", count: 40)),
            String(repeating: "a", count: LogDirectory.maxProcessTagLength)
        )

        let name = LogDirectory.fileName(sequence: 7, createdAtMillis: 1, processTag: "My App 2.0")
        let parsed = try XCTUnwrap(LogDirectory.parse(name))
        XCTAssertEqual(parsed.sequence, 7)
        XCTAssertEqual(parsed.processTag, "My_App_2_0")
    }

    /// `purge()` empties the directory and restarts the file sequence at 0 — a support engineer who
    /// purges must not end up with a directory whose first file is `fileSeq 9`.
    func testPurgeEmptiesTheDirectoryAndRestartsTheSequence() throws {
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig {
            $0.maxFileBytes = 2 * 1024
            $0.totalBudgetBytes = 64 * 1024
            $0.maxFileCount = 32
        }))
        for index in 0..<120 {
            kit.info("purge-\(index)-\(String(repeating: "p", count: 40))", tag: "purge")
        }
        XCTAssertTrue(kit.flushBlocking(timeout: 20))
        let before = kit.archiveURLs()
        XCTAssertGreaterThan(before.count, 1)

        XCTAssertEqual(kit.purge(), before.count)
        XCTAssertTrue(kit.archiveURLs().isEmpty)

        kit.info("after purge", tag: "purge")
        XCTAssertTrue(kit.flushBlocking(timeout: 10))
        let after = kit.archiveURLs()
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(
            LogDirectory.parse(after[0].lastPathComponent)?.sequence,
            0,
            "purge must restart the fileSeq at 0"
        )
        XCTAssertEqual(try readAll(kit).map(\.message), ["after purge"])
    }
}
