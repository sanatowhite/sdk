import XCTest
@testable import AppKitBackupKit

private final class StubDataSource: BackupDataSource {
    var payloadSchema = "io.example.journal"
    var payloadSchemaVersion = 1
    var records: [BackupRecord]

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

private final class StubRestoreTarget: BackupRestoreTarget {
    private let directory: URL
    private(set) var accepted: [BackupRecord] = []
    private(set) var headers: [ManifestHeader] = []
    var acceptAll = true

    init(directory: URL) {
        self.directory = directory
    }

    func mediaDirectory() -> URL { directory }

    func onRestoreStart(header: ManifestHeader) async {
        headers.append(header)
    }

    func accept(record: BackupRecord, resolvedMedia: [String: URL]) async throws -> Bool {
        guard acceptAll else { return false }
        accepted.append(record)
        return true
    }
}

final class BackupContainerTests: XCTestCase {
    private let header = ManifestHeader(
        manifestVersion: 1,
        payloadSchema: "io.example.journal",
        payloadSchemaVersion: 3,
        recordCount: 1,
        createdAtMillis: 1_700_000_000_000
    )

    private let record = BackupRecord(
        id: "r1",
        createdAtMillis: 1,
        modifiedAtMillis: 2,
        body: #"{"title":"a day"}"#,
        mediaNames: ["a.jpg"]
    )

    func testSealThenUnsealRoundTrip() throws {
        let container = try BackupContainer.seal(
            header: header,
            records: [record],
            passphrase: Data("correct horse".utf8)
        )
        let (restoredHeader, restoredRecords) = try BackupContainer.unseal(
            container,
            passphrase: Data("correct horse".utf8)
        )
        XCTAssertEqual(restoredHeader, header)
        XCTAssertEqual(restoredRecords, [record])
    }

    func testWrongPassphraseIsRejected() throws {
        let container = try BackupContainer.seal(
            header: header,
            records: [record],
            passphrase: Data("right".utf8)
        )
        XCTAssertThrowsError(
            try BackupContainer.unseal(container, passphrase: Data("wrong".utf8))
        ) { error in
            guard case BackupFormatError.wrongPassphrase = error as? BackupFormatError ?? .badMagic else {
                return XCTFail("expected wrongPassphrase, got \(error)")
            }
        }
    }

    func testForeignContainerIsDetectedByMagic() throws {
        // Deliberately a different magic from Android's SBK1: a cross-platform mix-up must fail
        // loudly instead of decrypting into garbage.
        var foreign = Data("SBK1".utf8)
        foreign.append(Data(repeating: 0, count: 64))
        XCTAssertThrowsError(try BackupContainer.unseal(foreign, passphrase: Data())) { error in
            guard case BackupFormatError.badMagic = error as? BackupFormatError ?? .corruptPayload else {
                return XCTFail("expected badMagic, got \(error)")
            }
        }
    }

    func testPayloadIsEncryptedOnDisk() throws {
        let container = try BackupContainer.seal(
            header: header,
            records: [BackupRecord(id: "r", createdAtMillis: 0, modifiedAtMillis: 0, body: "distinctive-marker")],
            passphrase: Data("p".utf8)
        )
        XCTAssertNil(container.range(of: Data("distinctive-marker".utf8)))
    }
}

final class LocalFileBackupStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-backup-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    func testUploadListDownloadDelete() async throws {
        let store = LocalFileBackupStore(directory: directory)
        try await store.upload(name: "a.sbki", data: Data("one".utf8), contentType: "application/octet-stream")

        let names = try await store.list().map(\.name)
        XCTAssertEqual(names, ["a.sbki"])

        let downloaded = try await store.download(name: "a.sbki")
        XCTAssertEqual(downloaded, Data("one".utf8))

        try await store.delete(name: "a.sbki")
        let remaining = try await store.list()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testUploadIfAbsentDoesNotOverwrite() async throws {
        let store = LocalFileBackupStore(directory: directory)
        try await store.uploadIfAbsent(name: "a.sbki", data: Data("original".utf8), contentType: "x")
        try await store.uploadIfAbsent(name: "a.sbki", data: Data("replacement".utf8), contentType: "x")

        let downloaded = try await store.download(name: "a.sbki")
        XCTAssertEqual(downloaded, Data("original".utf8))
    }
}

final class BackupOrchestratorTests: XCTestCase {
    private var directory: URL!
    private var mediaDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-backup-orch-\(UUID().uuidString)", isDirectory: true)
        mediaDirectory = directory.appendingPathComponent("media", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    func testBackupThenRestoreRoundTrip() async throws {
        let records = [
            BackupRecord(id: "1", createdAtMillis: 1, modifiedAtMillis: 1, body: #"{"n":1}"#),
            BackupRecord(id: "2", createdAtMillis: 2, modifiedAtMillis: 2, body: #"{"n":2}"#),
        ]
        let dataSource = StubDataSource(records: records)
        let target = StubRestoreTarget(directory: mediaDirectory)
        let orchestrator = BackupOrchestrator(
            store: LocalFileBackupStore(directory: directory.appendingPathComponent("remote")),
            dataSource: dataSource,
            restoreTarget: target,
            passphraseProvider: StaticPassphraseProvider("passphrase")
        )

        let name = try await orchestrator.writeSnapshot()
        XCTAssertTrue(name.hasPrefix(BackupOrchestrator.fileNamePrefix))

        let restored = try await orchestrator.restore()
        XCTAssertEqual(restored, 2)
        XCTAssertEqual(target.accepted.map(\.id), ["1", "2"])
        XCTAssertEqual(target.headers.first?.payloadSchema, dataSource.payloadSchema)
        XCTAssertEqual(target.headers.first?.payloadSchemaVersion, dataSource.payloadSchemaVersion)
    }

    func testRestoreRejectsAForeignPayloadSchema() async throws {
        let sourceDirectory = directory.appendingPathComponent("remote")
        let writer = BackupOrchestrator(
            store: LocalFileBackupStore(directory: sourceDirectory),
            dataSource: StubDataSource(records: [
                BackupRecord(id: "1", createdAtMillis: 1, modifiedAtMillis: 1, body: "{}"),
            ]),
            restoreTarget: StubRestoreTarget(directory: mediaDirectory),
            passphraseProvider: StaticPassphraseProvider("p")
        )
        _ = try await writer.writeSnapshot()

        let foreignSource = StubDataSource(records: [])
        foreignSource.payloadSchema = "com.somebody.else"
        let reader = BackupOrchestrator(
            store: LocalFileBackupStore(directory: sourceDirectory),
            dataSource: foreignSource,
            restoreTarget: StubRestoreTarget(directory: mediaDirectory),
            passphraseProvider: StaticPassphraseProvider("p")
        )
        do {
            _ = try await reader.restore()
            XCTFail("importing a foreign backup must fail")
        } catch {
            // expected
        }
    }

    func testRestoreWithNothingUploadedIsAZeroCount() async throws {
        let orchestrator = BackupOrchestrator(
            store: LocalFileBackupStore(directory: directory.appendingPathComponent("empty")),
            dataSource: StubDataSource(records: []),
            restoreTarget: StubRestoreTarget(directory: mediaDirectory),
            passphraseProvider: StaticPassphraseProvider("p")
        )
        let restored = try await orchestrator.restore()
        XCTAssertEqual(restored, 0)
    }
}
