import XCTest
@testable import AppKitBackupKit

private final class SingleRecordDataSource: BackupDataSource {
    var payloadSchema = "io.example.journal"
    var payloadSchemaVersion = 1
    let records: [BackupRecord]

    init(records: [BackupRecord]) {
        self.records = records
    }

    func listRecordSummaries() async throws -> [RecordSummary] {
        records.map {
            RecordSummary(id: $0.id, createdAtMillis: $0.createdAtMillis, modifiedAtMillis: $0.modifiedAtMillis)
        }
    }

    func loadRecord(id: String) async throws -> BackupRecord? {
        records.first { $0.id == id }
    }

    func resolveLocalMedia(name: String) async throws -> URL? { nil }
}

private final class CollectingRestoreTarget: BackupRestoreTarget {
    private let directory: URL
    private(set) var accepted: [BackupRecord] = []
    private(set) var resolvedMedia: [String: [String: URL]] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    func mediaDirectory() -> URL { directory }

    func accept(record: BackupRecord, resolvedMedia: [String: URL]) async throws -> Bool {
        accepted.append(record)
        self.resolvedMedia[record.id] = resolvedMedia
        return true
    }
}

/// Media names travel **inside the container** (i.e. they are decrypted host data, not trusted
/// input) and were used with a bare `appendingPathComponent(name)`:
///
/// - `BackupOrchestrator.resolveMedia` — `mediaDirectory.appendingPathComponent("../../x.jpg")`
///   resolves outside the media directory, and if such a file exists locally it is handed to the
///   host as "this record's media".
/// - `LocalFileBackupStore` — `upload`/`uploadIfAbsent`/`download`/`delete` all take a caller
///   supplied name and join it onto the store directory with no check at all.
///
/// The rules mirror `AppKitFiles.KeyPolicy` (the module's one audited name policy). They are
/// duplicated here instead of importing that module: `AppKitBackupKit` has **zero** internal
/// dependencies by design (ADR 0017), and adding one for 30 lines of validation is the wrong trade.
/// Keep the two in sync.
final class BackupNamePolicyTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-namepolicy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    // MARK: - The policy table

    func testTraversalAndAbsoluteNamesAreRejected() {
        let bad = [
            "..",
            "../escape.jpg",
            "a/../../b.jpg",
            "a/./b.jpg",
            "/etc/passwd",
            "\\windows\\system32",
            "C:\\x.jpg",
            "",
            "a//b.jpg",
            "nul\u{0}byte.jpg",
            "control\u{7}.jpg",
        ]
        for name in bad {
            XCTAssertNotNil(BackupNamePolicy.rejectionReason(for: name), "\(name) must be rejected")
            XCTAssertFalse(BackupNamePolicy.isValid(name), "\(name) must be rejected")
        }
    }

    func testOrdinaryNamesAreAccepted() {
        let good = ["photo.jpg", "IMG_1730.HEIC", "语音-2024.m4a", "a.b.c", "nested/dir/file.jpg"]
        for name in good {
            XCTAssertNil(BackupNamePolicy.rejectionReason(for: name), "\(name) must be accepted")
            XCTAssertTrue(BackupNamePolicy.isValid(name), "\(name) must be accepted")
        }
    }

    /// A symlink inside the media directory must not be a way out of it: the containing directory
    /// is resolved before the containment check, which is what makes this stronger than "the string
    /// has no `..`".
    func testASymlinkedSubdirectoryCannotBeUsedToEscape() throws {
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let media = root.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: media.appendingPathComponent("evil"),
            withDestinationURL: outside
        )

        XCTAssertNil(BackupNamePolicy.resolveWithin(media, "evil/stolen.jpg"))
        XCTAssertNotNil(BackupNamePolicy.resolveWithin(media, "fine.jpg"))
    }

    // MARK: - LocalFileBackupStore

    func testStoreRefusesAnUploadThatEscapesItsDirectory() async throws {
        let store = LocalFileBackupStore(directory: root.appendingPathComponent("store", isDirectory: true))
        let escaped = root.appendingPathComponent("escape.bin")

        do {
            try await store.upload(name: "../escape.bin", data: Data("payload".utf8), contentType: "x")
            XCTFail("a traversing object name must be refused")
        } catch {
            // expected
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: escaped.path))

        // Positive control: a normal name still works.
        try await store.upload(name: "ok.sbki", data: Data("payload".utf8), contentType: "x")
        let roundTripped = try await store.download(name: "ok.sbki")
        XCTAssertEqual(roundTripped, Data("payload".utf8))
    }

    func testStoreRefusesToDownloadOrDeleteSomethingOutsideItsDirectory() async throws {
        let storeDirectory = root.appendingPathComponent("store", isDirectory: true)
        let store = LocalFileBackupStore(directory: storeDirectory)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        let victim = root.appendingPathComponent("victim.txt")
        try Data("do not touch".utf8).write(to: victim)

        do {
            _ = try await store.download(name: "../victim.txt")
            XCTFail("download of a traversing name must be refused")
        } catch {
            // expected
        }
        do {
            try await store.delete(name: "../victim.txt")
            XCTFail("delete of a traversing name must be refused")
        } catch {
            // expected
        }
        XCTAssertEqual(try Data(contentsOf: victim), Data("do not touch".utf8))
    }

    // MARK: - Restore path

    func testRestoreDropsUnsafeMediaNamesAndWarnsButKeepsTheRecord() async throws {
        let mediaDirectory = root.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        // A file one level up the media directory — exactly what `..` would reach.
        let outside = root.appendingPathComponent("escape.jpg")
        try Data("outside".utf8).write(to: outside)
        try Data("inside".utf8).write(to: mediaDirectory.appendingPathComponent("ok.jpg"))

        let record = BackupRecord(
            id: "r1",
            createdAtMillis: 1,
            modifiedAtMillis: 1,
            body: "{}",
            mediaNames: ["../escape.jpg", "ok.jpg"]
        )
        let store = LocalFileBackupStore(directory: root.appendingPathComponent("remote", isDirectory: true))
        let writer = BackupOrchestrator(
            store: store,
            dataSource: SingleRecordDataSource(records: [record]),
            restoreTarget: CollectingRestoreTarget(directory: mediaDirectory),
            passphraseProvider: StaticPassphraseProvider("p")
        )
        _ = try await writer.writeSnapshot()

        let logger = RecordingBackupLogger()
        let target = CollectingRestoreTarget(directory: mediaDirectory)
        let reader = BackupOrchestrator(
            store: store,
            dataSource: SingleRecordDataSource(records: []),
            restoreTarget: target,
            passphraseProvider: StaticPassphraseProvider("p"),
            logger: logger
        )

        let restored = try await reader.restore()

        XCTAssertEqual(restored, 1, "a bad media name must never cost the record itself")
        let resolved = target.resolvedMedia["r1"] ?? [:]
        XCTAssertNil(resolved["../escape.jpg"], "the escaping name must not be resolved")
        XCTAssertEqual(resolved["ok.jpg"]?.lastPathComponent, "ok.jpg", "a good name still resolves")
        XCTAssertTrue(
            logger.recorded.contains { $0.contains("../escape.jpg") },
            "dropping a media name must be logged, not silent: \(logger.recorded)"
        )
    }
}
