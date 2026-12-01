import XCTest
@testable import AppKitBackupKit

private final class InMemoryRemoteStore: RemoteBackupStore {
    private(set) var objects: [String: Data] = [:]
    private(set) var deletedNames: [String] = []

    func list() async throws -> [RemoteObject] {
        objects.map { RemoteObject(name: $0.key, sizeBytes: $0.value.count) }
    }

    func uploadIfAbsent(name: String, data: Data, contentType: String) async throws {
        guard objects[name] == nil else { return }
        objects[name] = data
    }

    func upload(name: String, data: Data, contentType: String) async throws {
        objects[name] = data
    }

    func download(name: String) async throws -> Data {
        guard let data = objects[name] else {
            throw CocoaError(.fileNoSuchFile)
        }
        return data
    }

    func delete(name: String) async throws {
        deletedNames.append(name)
        objects.removeValue(forKey: name)
    }

    var containerNames: [String] {
        objects.keys.filter { BackupOrchestrator.isContainerName($0) }.sorted()
    }

    var entryNames: [String] {
        objects.keys.filter { BackupEntryLibrary.isEntryName($0) }.sorted()
    }
}

private final class JournalDataSource: BackupDataSource {
    var payloadSchema = "io.example.journal"
    var payloadSchemaVersion = 1
    var records: [BackupRecord] = []
    var mediaFiles: [String: URL] = [:]

    func listRecordSummaries() async throws -> [RecordSummary] {
        records.map {
            RecordSummary(
                id: $0.id,
                createdAtMillis: $0.createdAtMillis,
                modifiedAtMillis: $0.modifiedAtMillis
            )
        }
    }

    func loadRecord(id: String) async throws -> BackupRecord? {
        records.first { $0.id == id }
    }

    func resolveLocalMedia(name: String) async throws -> URL? {
        mediaFiles[name]
    }

    func upsert(_ record: BackupRecord) {
        records.removeAll { $0.id == record.id }
        records.append(record)
    }
}

private final class CollectingRestoreTarget: BackupRestoreTarget {
    let directory: URL
    private(set) var accepted: [BackupRecord] = []
    private(set) var headers: [ManifestHeader] = []
    private(set) var resolvedMedia: [String: [String: URL]] = [:]
    /// Records this device already has that the backup may not know about. A restore must never
    /// touch them.
    var localOnlyRecords: [String] = []

    init(directory: URL) {
        self.directory = directory
    }

    func mediaDirectory() -> URL { directory }

    func onRestoreStart(header: ManifestHeader) async {
        headers.append(header)
    }

    func accept(record: BackupRecord, resolvedMedia media: [String: URL]) async throws -> Bool {
        accepted.append(record)
        resolvedMedia[record.id] = media
        return true
    }
}

/// End-to-end incremental behaviour across the three transfer units (entry / snapshot / media),
/// using an in-memory store and an injected clock. No network, no real time.
final class BackupOrchestratorIncrementTests: XCTestCase {
    private var directory: URL!
    private var mediaDirectory: URL!
    private var store: InMemoryRemoteStore!
    private var dataSource: JournalDataSource!
    private var target: CollectingRestoreTarget!
    private var clock: Int64 = 1_000

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-orch-inc-\(UUID().uuidString)", isDirectory: true)
        mediaDirectory = directory.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        store = InMemoryRemoteStore()
        dataSource = JournalDataSource()
        target = CollectingRestoreTarget(directory: mediaDirectory)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func record(_ id: String, modified: Int64, media: [String] = []) -> BackupRecord {
        BackupRecord(
            id: id,
            createdAtMillis: 1,
            modifiedAtMillis: modified,
            body: #"{"id":"\#(id)"}"#,
            mediaNames: media
        )
    }

    private func orchestrator(
        passphrase: String = "current",
        unsealHistory: [any PassphraseProvider] = [],
        mediaTransport: (any BackupMediaTransport)? = nil,
        mediaSealer: (any BackupMediaBytesSealer)? = nil,
        fingerprints: any BackupFingerprintStore = InMemoryBackupFingerprintStore(),
        maxMediaAttempts: Int = 2
    ) -> BackupOrchestrator {
        BackupOrchestrator(
            store: store,
            dataSource: dataSource,
            restoreTarget: target,
            passphraseProvider: StaticPassphraseProvider(passphrase),
            unsealPassphraseProviders: unsealHistory,
            mediaTransport: mediaTransport,
            mediaSealer: mediaSealer,
            fingerprintStore: fingerprints,
            maxPassphraseAttempts: 4,
            mediaChunkSize: 4,
            maxMediaAttemptsPerChunk: maxMediaAttempts,
            mediaBackoff: { _ in },
            now: { self.clock }
        )
    }

    // MARK: - Incremental entries

    func testRestoreIsTheUnionOfTheSnapshotAndTheEntries() async throws {
        dataSource.upsert(record("1", modified: 100))
        dataSource.upsert(record("2", modified: 200))
        let orchestrator = orchestrator()
        _ = try await orchestrator.writeSnapshot()

        // A record written after the snapshot only ever travels as an entry.
        dataSource.upsert(record("3", modified: 1_200))
        let wrote = try await orchestrator.writeEntry(recordId: "3")
        XCTAssertTrue(wrote)
        XCTAssertEqual(store.entryNames, [BackupEntryLibrary.objectName(forRecordId: "3")])

        let restored = try await orchestrator.restore()

        XCTAssertEqual(restored, 3)
        XCTAssertEqual(target.accepted.map(\.id).sorted(), ["1", "2", "3"])
    }

    func testWriteEntrySkipsARecordTheHostNoLongerHas() async throws {
        let wrote = try await orchestrator().writeEntry(recordId: "missing")
        XCTAssertFalse(wrote)
        XCTAssertTrue(store.objects.isEmpty)
    }

    func testSecondSnapshotPrunesCoveredEntriesButKeepsOrphans() async throws {
        let orchestrator = orchestrator()
        dataSource.upsert(record("1", modified: 100))
        dataSource.upsert(record("2", modified: 200))
        clock = 1_000
        _ = try await orchestrator.writeSnapshot()

        // Two entries after the snapshot: one for a record that stays, one for a record that the
        // host then deletes.
        dataSource.upsert(record("1", modified: 300))
        _ = try await orchestrator.writeEntry(recordId: "1")
        dataSource.upsert(record("9", modified: 400))
        _ = try await orchestrator.writeEntry(recordId: "9")
        dataSource.records.removeAll { $0.id == "9" }

        clock = 2_000
        _ = try await orchestrator.writeSnapshot()

        let remaining = store.entryNames.map { BackupEntryLibrary.recordId(fromObjectName: $0) }
        XCTAssertEqual(
            remaining,
            ["9"],
            "the covered entry is pruned; the entry of a locally deleted record is the only copy left"
        )
        XCTAssertEqual(store.containerNames.count, 2)
    }

    func testWriteChangedEntriesOnlyRewritesWhatMoved() async throws {
        let fingerprints = InMemoryBackupFingerprintStore()
        let orchestrator = orchestrator(fingerprints: fingerprints)
        dataSource.upsert(record("1", modified: 100))

        let first = try await orchestrator.writeChangedEntries()
        XCTAssertEqual(first, 1)

        let second = try await orchestrator.writeChangedEntries()
        XCTAssertEqual(second, 0, "an unchanged record costs no upload")

        dataSource.upsert(record("1", modified: 150))
        let third = try await orchestrator.writeChangedEntries()
        XCTAssertEqual(third, 1)
    }

    func testChangedEntriesSkipWhatTheNewestSnapshotAlreadyCarries() async throws {
        dataSource.upsert(record("1", modified: 100))
        clock = 1_000
        _ = try await orchestrator().writeSnapshot()

        let orchestrator = orchestrator()
        let nothingToWrite = try await orchestrator.writeChangedEntries()
        XCTAssertEqual(
            nothingToWrite,
            0,
            "record 1 predates the snapshot, so the snapshot already is its backup"
        )

        dataSource.upsert(record("2", modified: 2_000))
        let written = try await orchestrator.writeChangedEntries()
        XCTAssertEqual(written, 1)
        XCTAssertEqual(
            store.entryNames.compactMap { BackupEntryLibrary.recordId(fromObjectName: $0) },
            ["2"]
        )
    }

    // MARK: - Passphrase fallback

    func testRestoreFallsBackToAnOlderPassphrase() async throws {
        dataSource.upsert(record("1", modified: 100))
        _ = try await orchestrator(passphrase: "new-passphrase").writeSnapshot()

        let reader = orchestrator(
            passphrase: "forgotten",
            unsealHistory: [StaticPassphraseProvider("older"), StaticPassphraseProvider("new-passphrase")]
        )
        let restored = try await reader.restore()
        XCTAssertEqual(restored, 1)
        XCTAssertEqual(target.accepted.map(\.id), ["1"])
    }

    func testRestoreWithoutTheRightCandidateFails() async throws {
        dataSource.upsert(record("1", modified: 100))
        _ = try await orchestrator(passphrase: "new-passphrase").writeSnapshot()

        let reader = orchestrator(passphrase: "forgotten", unsealHistory: [StaticPassphraseProvider("older")])
        do {
            _ = try await reader.restore()
            XCTFail("nobody can open this backup")
        } catch {
            guard case BackupFormatError.wrongPassphrase = error as? BackupFormatError ?? .badMagic else {
                return XCTFail("expected wrongPassphrase, got \(error)")
            }
        }
        XCTAssertTrue(target.accepted.isEmpty)
    }

    // MARK: - Media

    func testMediaTravelsThroughItsOwnChannelAndNeverIntoTheContainer() async throws {
        let mediaFile = directory.appendingPathComponent("voice.m4a")
        let marker = Data("MEDIA-PAYLOAD-MARKER".utf8)
        try marker.write(to: mediaFile)
        dataSource.mediaFiles["voice.m4a"] = mediaFile
        dataSource.upsert(record("1", modified: 100, media: ["voice.m4a"]))

        let transport = FakeMediaTransport()
        let orchestrator = orchestrator(
            mediaTransport: transport,
            mediaSealer: PassthroughMediaBytesSealer()
        )
        _ = try await orchestrator.writeSnapshot()

        // The container references the media by name only.
        let snapshotName = try XCTUnwrap(store.containerNames.last)
        let snapshotBytes = try XCTUnwrap(store.objects[snapshotName])
        let (_, records) = try BackupContainer.unseal(
            snapshotBytes,
            passphrase: Data("current".utf8)
        )
        XCTAssertEqual(records.first?.mediaNames, ["voice.m4a"])
        XCTAssertNil(snapshotBytes.range(of: marker), "media bytes must never be inlined in a snapshot")

        // The bytes are in the media library instead.
        let objectName = BackupMediaLibrary.objectName(for: "voice.m4a")
        XCTAssertEqual(transport.objects[objectName], marker)
        XCTAssertNil(store.objects[objectName], "the media channel owns media, not the container store")
    }

    func testAFailedMediaUploadAbortsTheSnapshot() async throws {
        let mediaFile = directory.appendingPathComponent("voice.m4a")
        try Data(repeating: 7, count: 10).write(to: mediaFile)
        dataSource.mediaFiles["voice.m4a"] = mediaFile
        dataSource.upsert(record("1", modified: 100, media: ["voice.m4a"]))

        let transport = FakeMediaTransport()
        transport.alwaysFailAtOffset = 4
        let orchestrator = orchestrator(
            mediaTransport: transport,
            mediaSealer: PassthroughMediaBytesSealer()
        )

        do {
            _ = try await orchestrator.writeSnapshot()
            XCTFail("a snapshot referencing media that never landed is worse than no snapshot")
        } catch {
            // expected
        }
        XCTAssertTrue(store.containerNames.isEmpty)
    }

    func testRestorePullsMissingMediaTheDeviceNoLongerHas() async throws {
        let mediaFile = directory.appendingPathComponent("voice.m4a")
        let payload = Data((0..<10).map { UInt8($0) })
        try payload.write(to: mediaFile)
        dataSource.mediaFiles["voice.m4a"] = mediaFile
        dataSource.upsert(record("1", modified: 100, media: ["voice.m4a"]))

        let transport = FakeMediaTransport()
        _ = try await orchestrator(
            mediaTransport: transport,
            mediaSealer: PassthroughMediaBytesSealer()
        ).writeSnapshot()

        // The photo is gone locally; only the media library has it.
        try FileManager.default.removeItem(at: mediaFile)
        _ = try await orchestrator(
            mediaTransport: transport,
            mediaSealer: PassthroughMediaBytesSealer()
        ).restore()

        let resolved = try XCTUnwrap(target.resolvedMedia["1"]?["voice.m4a"])
        XCTAssertEqual(try Data(contentsOf: resolved), payload)
    }

    // MARK: - Restore never deletes

    func testRestoreLeavesRecordsTheBackupDoesNotContainAlone() async throws {
        dataSource.upsert(record("1", modified: 100))
        _ = try await orchestrator().writeSnapshot()

        // This device also has a record the backup has never seen (written offline, or deleted
        // from the backup on another device). Restoring must not touch it — there is no
        // tombstone in the format, and deleting is the host's call, not backupkit's.
        target.localOnlyRecords = ["local-only"]
        let restored = try await orchestrator().restore()

        XCTAssertEqual(restored, 1)
        XCTAssertEqual(target.accepted.map(\.id), ["1"])
        XCTAssertEqual(target.localOnlyRecords, ["local-only"])
        XCTAssertTrue(store.deletedNames.isEmpty, "restore never mutates the remote")
    }
}
