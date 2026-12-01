import Foundation

/// Ties a `RemoteBackupStore`, a `BackupDataSource` and a `BackupRestoreTarget` together.
///
/// Mirrors Android `:backupkit`'s `BackupOrchestrator` in shape: the SDK owns packaging,
/// transport and ordering; the host owns record content, dedupe and preference rules. The
/// reduced surface here is deliberate — the Android version also does incremental *entry*
/// units and multi-pass passphrase fallback, both of which are TODO on iOS (see
/// `ios/README.md`).
public final class BackupOrchestrator {
    /// Name shape: `backup-<createdAtMillis:013d>.sbki`. Zero-padded so lexical order is
    /// creation order, which is how `latestSnapshotName()` finds the newest one without trusting
    /// the remote store's ordering.
    public static let fileNamePrefix = "backup-"
    public static let containerExtension = "sbki"

    private let store: any RemoteBackupStore
    private let dataSource: any BackupDataSource
    private let restoreTarget: any BackupRestoreTarget
    private let passphraseProvider: any PassphraseProvider
    private let logger: any BackupLogger

    public init(
        store: any RemoteBackupStore,
        dataSource: any BackupDataSource,
        restoreTarget: any BackupRestoreTarget,
        passphraseProvider: any PassphraseProvider,
        logger: any BackupLogger = NoBackupLogger.shared
    ) {
        self.store = store
        self.dataSource = dataSource
        self.restoreTarget = restoreTarget
        self.passphraseProvider = passphraseProvider
        self.logger = logger
    }

    /// Writes one full snapshot and uploads it. Returns the remote object name.
    @discardableResult
    public func writeSnapshot(listener: (any ProgressListener)? = nil) async throws -> String {
        let summaries = try await dataSource.listRecordSummaries()
        var records: [BackupRecord] = []
        records.reserveCapacity(summaries.count)
        for (index, summary) in summaries.enumerated() {
            if let record = try await dataSource.loadRecord(id: summary.id) {
                records.append(record)
            } else {
                logger.warn("record \(summary.id) disappeared between list and load", error: nil)
            }
            listener?.onProgress(
                BackupProgress(phase: .compressing, completed: index + 1, total: summaries.count)
            )
        }

        let nowMillis = Int64(Date().timeIntervalSince1970 * 1000)
        let header = ManifestHeader(
            manifestVersion: BackupContainer.formatVersion,
            payloadSchema: dataSource.payloadSchema,
            payloadSchemaVersion: dataSource.payloadSchemaVersion,
            recordCount: records.count,
            createdAtMillis: nowMillis
        )
        let passphrase = try await passphraseProvider.passphrase()
        let container = try BackupContainer.seal(
            header: header,
            records: records,
            passphrase: passphrase
        )
        let name = Self.fileName(createdAtMillis: nowMillis)
        try await store.uploadIfAbsent(name: name, data: container, contentType: "application/octet-stream")
        logger.info("snapshot \(name) uploaded (\(records.count) records, \(container.count) bytes)")
        listener?.onProgress(BackupProgress(phase: .uploading, completed: 1, total: 1))
        return name
    }

    /// Restores the newest snapshot. Returns how many records the host accepted.
    ///
    /// Rejects a container whose `payloadSchema` differs from this host's — importing somebody
    /// else's backup must fail loudly rather than write garbage into the store.
    @discardableResult
    public func restore(listener: (any ProgressListener)? = nil) async throws -> Int {
        let objects = try await store.list()
        guard let latest = objects
            .filter({ Self.isContainerName($0.name) })
            .max(by: { $0.name < $1.name })
        else {
            logger.info("no snapshot to restore")
            return 0
        }

        let data = try await store.download(name: latest.name)
        let passphrase = try await passphraseProvider.passphrase()
        let (header, records) = try BackupContainer.unseal(data, passphrase: passphrase)

        guard header.payloadSchema == dataSource.payloadSchema else {
            throw BackupFormatError.corruptPayload
        }
        await restoreTarget.onRestoreStart(header: header)

        let mediaDirectory = restoreTarget.mediaDirectory()
        try? FileManager.default.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)

        var accepted = 0
        for (index, record) in records.enumerated() {
            // Media is resolved lazily *per record*: an archive that carries media names but no
            // media transport (the reduced iOS orchestrator) must still restore the text.
            var resolved: [String: URL] = [:]
            for name in record.mediaNames {
                let candidate = mediaDirectory.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    resolved[name] = candidate
                }
            }
            if try await restoreTarget.accept(record: record, resolvedMedia: resolved) {
                accepted += 1
            }
            listener?.onProgress(
                BackupProgress(phase: .downloading, completed: index + 1, total: records.count)
            )
        }
        await restoreTarget.onRestoreFinish(restoredCount: accepted)
        logger.info("restored \(accepted)/\(records.count) from \(latest.name)")
        return accepted
    }

    public func latestSnapshotName() async throws -> String? {
        try await store.list()
            .filter { Self.isContainerName($0.name) }
            .max { $0.name < $1.name }?
            .name
    }

    static func fileName(createdAtMillis: Int64) -> String {
        "\(fileNamePrefix)\(String(format: "%013lld", createdAtMillis)).\(containerExtension)"
    }

    static func isContainerName(_ name: String) -> Bool {
        name.hasPrefix(fileNamePrefix) && name.hasSuffix(".\(containerExtension)")
    }
}
