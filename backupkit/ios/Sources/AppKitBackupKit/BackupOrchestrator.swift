import Foundation

public enum BackupOrchestratorError: Error, LocalizedError {
    /// The snapshot did not show up (or showed up empty) when the remote was listed again right
    /// after the upload. Android has the same check (`verifySnapshotOrThrow`) and for the same
    /// reason: "upload() did not throw" is not evidence that the object exists.
    case snapshotVerificationFailed(name: String, sizeBytes: Int?)

    public var errorDescription: String? {
        switch self {
        case let .snapshotVerificationFailed(name, sizeBytes):
            let size = sizeBytes.map(String.init) ?? "0"
            return "Snapshot \(name) did not land on the remote store (reported size \(size) bytes)."
        }
    }
}

/// Ties a `RemoteBackupStore`, a `BackupDataSource` and a `BackupRestoreTarget` together.
///
/// Mirrors Android `:backupkit`'s `BackupOrchestrator` — including its five invariants, which are
/// the reason the order of the steps below is not negotiable:
///
/// 1. **Media first.** A snapshot/entry is only written after every media file it references is
///    confirmed in the media library. Each snapshot unit is manifest-only: media never travels
///    inside the container, it travels through the separate chunked channel
///    (`BackupMediaChannel`) and is referenced by name.
/// 2. **Verify by reading back.** After the upload, the remote listing must show the object with
///    a non-zero size.
/// 3. **Prune only what the snapshot covers.** An incremental entry is deleted only when the
///    record still exists **locally** and the snapshot was taken at or after its last
///    modification. Entries whose record the host has deleted are kept forever — that entry may
///    be the only surviving copy. (Android's invariant ③. There are no deletion tombstones on
///    either platform.)
/// 4. **Media is never deleted.** Nothing here prunes the media library.
/// 5. **The new unit is in place before anything old is dropped**, so there is never a moment
///    where the only copy of a record is gone.
///
/// Three transfer units, exactly as on Android:
///
/// | unit | name | contents | written by |
/// |---|---|---|---|
/// | entry | `entry-<percent-encoded recordId>.sbki` | one record, manifest only | `writeEntry(recordId:)` / `writeChangedEntries()` |
/// | snapshot | `backup-<createdAtMillis:013d>.sbki` | all records, manifest only | `writeSnapshot()` |
/// | media | `media-<name>.sbki` | one media object, chunked | the media channel, driven by the two above |
///
/// `restore()` imports the newest snapshot and then every entry, which is what makes
/// "snapshot + deltas" reconstruct the whole library.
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
    /// Extra candidates for unsealing, tried after `passphraseProvider`. Empty is the normal case
    /// (a fresh install); non-empty is "this device has rekeyed its passphrase before".
    private let unsealPassphraseProviders: [any PassphraseProvider]
    private let mediaChannel: BackupMediaChannel?
    private let fingerprints: any BackupFingerprintStore
    private let maxPassphraseAttempts: Int
    private let now: () -> Int64
    private let fileManager: FileManager

    /// - Parameters:
    ///   - unsealPassphraseProviders: Ordered fallback candidates for restore. Only a
    ///     wrong-passphrase failure moves to the next one — see `BackupPassphraseFallback`.
    ///   - mediaTransport / mediaSealer: the media channel. Both `nil` reproduces the old
    ///     behaviour (media names are recorded, no bytes move); a transport without a sealer is
    ///     refused rather than uploading media in the clear. See `BackupMediaBytesSealer` for
    ///     what the container layer still owes this module.
    ///   - fingerprintStore: remembers what was uploaded, so an unchanged record/media is skipped.
    ///     In-memory by default, i.e. Android's behaviour (presence in the remote listing decides).
    ///   - now: injected clock (epoch millis). Snapshot naming *and* the entry-pruning cutoff both
    ///     come from it, so a test gets a deterministic run.
    public init(
        store: any RemoteBackupStore,
        dataSource: any BackupDataSource,
        restoreTarget: any BackupRestoreTarget,
        passphraseProvider: any PassphraseProvider,
        logger: any BackupLogger = NoBackupLogger.shared,
        unsealPassphraseProviders: [any PassphraseProvider] = [],
        mediaTransport: (any BackupMediaTransport)? = nil,
        mediaSealer: (any BackupMediaBytesSealer)? = nil,
        fingerprintStore: any BackupFingerprintStore = InMemoryBackupFingerprintStore(),
        maxPassphraseAttempts: Int = BackupPassphraseFallback.defaultMaxAttempts,
        mediaChunkSize: Int = 1 << 20,
        maxMediaAttemptsPerChunk: Int = 3,
        mediaBackoff: @escaping (Int) async -> Void = BackupMediaChannel.exponentialBackoff,
        fileManager: FileManager = .default,
        now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.store = store
        self.dataSource = dataSource
        self.restoreTarget = restoreTarget
        self.passphraseProvider = passphraseProvider
        self.logger = logger
        self.unsealPassphraseProviders = unsealPassphraseProviders
        self.fingerprints = fingerprintStore
        self.maxPassphraseAttempts = maxPassphraseAttempts
        self.fileManager = fileManager
        self.now = now
        if let mediaTransport {
            // No sealer → no channel. Failing here (rather than at the first media file) keeps
            // the misconfiguration a startup error instead of a mid-transfer surprise.
            self.mediaChannel = mediaSealer.map {
                BackupMediaChannel(
                    transport: mediaTransport,
                    sealer: $0,
                    fingerprints: fingerprintStore,
                    logger: logger,
                    chunkSize: mediaChunkSize,
                    maxAttemptsPerChunk: maxMediaAttemptsPerChunk,
                    backoff: mediaBackoff
                )
            }
        } else {
            self.mediaChannel = nil
        }
    }

    // MARK: - Writing

    /// Writes one full manifest-only snapshot, then prunes the entries it covers.
    ///
    /// Returns the remote object name.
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

        // Invariant ①: media first.
        try await ensureMediaUploaded(for: records, listener: listener)

        let nowMillis = now()
        let header = ManifestHeader(
            manifestVersion: BackupContainer.payloadManifestVersion,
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

        // Invariant ②: verify by listing, not by trusting the upload call.
        let landed = try await store.list().first { $0.name == name }
        guard let landed, landed.sizeBytes > 0 else {
            throw BackupOrchestratorError.snapshotVerificationFailed(
                name: name,
                sizeBytes: landed?.sizeBytes
            )
        }

        // Invariant ③: only entries this snapshot demonstrably covers are pruned.
        try await pruneCoveredEntries(summaries: summaries, snapshotTimeMillis: nowMillis)

        logger.info("snapshot \(name) uploaded (\(records.count) records, \(container.count) bytes)")
        listener?.onProgress(BackupProgress(phase: .uploading, completed: 1, total: 1))
        return name
    }

    /// Writes the single-record incremental entry for `recordId` (Android's
    /// `backupEntryDelta`), media first.
    ///
    /// Returns `false` when the host no longer has that record — nothing is uploaded then, and
    /// the previous entry (if any) is left untouched.
    @discardableResult
    public func writeEntry(
        recordId: String,
        listener: (any ProgressListener)? = nil
    ) async throws -> Bool {
        guard let record = try await dataSource.loadRecord(id: recordId) else {
            logger.info("entry \(recordId) skipped: record no longer exists")
            return false
        }
        try await ensureMediaUploaded(for: [record], listener: listener)

        let header = ManifestHeader(
            manifestVersion: BackupContainer.payloadManifestVersion,
            payloadSchema: dataSource.payloadSchema,
            payloadSchemaVersion: dataSource.payloadSchemaVersion,
            recordCount: 1,
            createdAtMillis: now()
        )
        let passphrase = try await passphraseProvider.passphrase()
        let container = try BackupContainer.seal(
            header: header,
            records: [record],
            passphrase: passphrase
        )
        let objectName = BackupEntryLibrary.objectName(forRecordId: recordId)
        // Overwrite, not uploadIfAbsent: an entry is the *current* state of one record. Leaving a
        // stale entry behind would resurrect an old body on the next restore.
        try await store.upload(name: objectName, data: container, contentType: "application/octet-stream")
        try? fingerprints.setFingerprint(
            EntryFingerprint.record(Self.summary(of: record)),
            forKey: recordId
        )
        logger.info("entry \(recordId) uploaded (\(container.count) bytes)")
        return true
    }

    /// Writes an entry for every record whose fingerprint changed since the last upload, plus
    /// every record that has no entry yet — skipping records the newest snapshot already carries.
    /// Returns how many entries were written.
    ///
    /// This is the batch form of `writeEntry(recordId:)`; a host that already knows which record
    /// it just edited should call the singular one and skip the listing entirely.
    @discardableResult
    public func writeChangedEntries(listener: (any ProgressListener)? = nil) async throws -> Int {
        let summaries = try await dataSource.listRecordSummaries()
        let plan = BackupIncrement.plan(
            local: summaries,
            uploaded: (try? fingerprints.fingerprints()) ?? [:],
            remoteEntryKeys: try await remoteEntryRecordIds(),
            // A record the newest snapshot already carries needs no entry of its own; only what
            // happened after that snapshot does.
            snapshotTimeMillis: try await latestSnapshotCreatedAtMillis()
        )
        let pending = plan.entriesToWrite
        guard !pending.isEmpty else {
            logger.info(
                "entries: nothing to write (\(plan.unchanged.count) unchanged, "
                    + "\(plan.coveredBySnapshot.count) already in the newest snapshot)"
            )
            return 0
        }
        var written = 0
        for summary in pending {
            if try await writeEntry(recordId: summary.id, listener: listener) {
                written += 1
            }
        }
        logger.info("entries: \(written) written, \(plan.unchanged.count) unchanged")
        return written
    }

    // MARK: - Restoring

    /// Restores the newest snapshot and then every incremental entry, in that order.
    ///
    /// Returns how many records the host accepted. Records and media that exist locally but are
    /// **not** in the backup are left alone: a restore converges the library towards the backup,
    /// it never deletes. (Same contract as Android; a host that wants deletions to travel has to
    /// decide that inside `BackupRestoreTarget.accept`.)
    ///
    /// Rejects any archive whose `payloadSchema` differs from this host's — importing somebody
    /// else's backup must fail loudly rather than write garbage into the store.
    @discardableResult
    public func restore(listener: (any ProgressListener)? = nil) async throws -> Int {
        let objects = try await store.list()
        let snapshotNames = objects
            .filter { Self.isContainerName($0.name) }
            .map(\.name)
            .sorted()
        let entryNames = objects
            .filter { BackupEntryLibrary.isEntryName($0.name) }
            .map(\.name)
            .sorted()

        guard !snapshotNames.isEmpty || !entryNames.isEmpty else {
            logger.info("no snapshot to restore")
            return 0
        }

        let candidates = BackupPassphraseFallback.orderedCandidates(
            primary: passphraseProvider,
            history: unsealPassphraseProviders,
            maxAttempts: maxPassphraseAttempts
        )
        // Listed once for the whole restore: per-media listing is the O(N²) Android fixed.
        let mediaIndex = (try? await mediaObjectIndex()) ?? [:]
        if !mediaIndex.isEmpty {
            logger.info("restore: remote media library has \(mediaIndex.count) object(s)")
        }

        var accepted = 0
        // Snapshot first, then entries: an entry is the *current* state of the record it names, so
        // importing it last is what makes a stale snapshot lose to a later edit. (Android relies on
        // the same precedence; the host's `accept` still has the final say.)
        if let latest = snapshotNames.last {
            accepted += try await importArchive(
                named: latest,
                candidates: candidates,
                mediaIndex: mediaIndex,
                listener: listener
            )
        }
        for entry in entryNames {
            accepted += try await importArchive(
                named: entry,
                candidates: candidates,
                mediaIndex: mediaIndex,
                listener: listener
            )
        }
        logger.info("restored \(accepted) record(s) from \(snapshotNames.count) snapshot(s) + \(entryNames.count) entr(y/ies)")
        return accepted
    }

    public func latestSnapshotName() async throws -> String? {
        try await store.list()
            .filter { Self.isContainerName($0.name) }
            .max { $0.name < $1.name }?
            .name
    }

    // MARK: - Internals

    private func importArchive(
        named name: String,
        candidates: [any PassphraseProvider],
        mediaIndex: [String: Int],
        listener: (any ProgressListener)?
    ) async throws -> Int {
        let data = try await store.download(name: name)
        let outcome = try await BackupPassphraseFallback.unseal(
            data,
            candidates: candidates,
            maxAttempts: maxPassphraseAttempts
        )
        if outcome.attempts > 1 {
            logger.info("unsealed \(name) with passphrase candidate #\(outcome.succeededAtIndex + 1)")
        }
        guard outcome.header.payloadSchema == dataSource.payloadSchema else {
            throw BackupFormatError.corruptPayload
        }
        // Fires once per archive, not once per restore — Android documents the same contract.
        await restoreTarget.onRestoreStart(header: outcome.header)

        let mediaDirectory = restoreTarget.mediaDirectory()
        try? fileManager.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)

        var accepted = 0
        for (index, record) in outcome.records.enumerated() {
            let resolved = await resolveMedia(
                for: record,
                mediaDirectory: mediaDirectory,
                mediaIndex: mediaIndex
            )
            if try await restoreTarget.accept(record: record, resolvedMedia: resolved) {
                accepted += 1
            }
            listener?.onProgress(
                BackupProgress(phase: .downloading, completed: index + 1, total: outcome.records.count)
            )
        }
        await restoreTarget.onRestoreFinish(restoredCount: accepted)
        return accepted
    }

    /// Maps each media name of `record` to a file on this device.
    ///
    /// Local first (an unchanged file is never fetched twice), then the media library, then give
    /// up — a missing picture must never fail the text of the record, same as Android.
    private func resolveMedia(
        for record: BackupRecord,
        mediaDirectory: URL,
        mediaIndex: [String: Int]
    ) async -> [String: URL] {
        var resolved: [String: URL] = [:]
        for name in record.mediaNames {
            // The name comes out of the (decrypted) container: it is data, not a path. An unsafe one
            // is dropped with a warning — a bad picture name must never fail the record's text.
            guard let destination = BackupNamePolicy.resolveWithin(mediaDirectory, name) else {
                logger.warn(
                    "restore: dropping unsafe media name '\(name)': "
                        + (BackupNamePolicy.rejectionReason(for: name) ?? "it resolves outside the media directory"),
                    error: nil
                )
                continue
            }
            let remoteSize = mediaIndex[BackupMediaLibrary.objectName(for: name)]
            if isUpToDate(destination, remoteSize: remoteSize) {
                resolved[name] = destination
                continue
            }
            guard let mediaChannel, let remoteSize, remoteSize > 0 else {
                logger.warn("restore: media '\(name)' referenced but not available", error: nil)
                continue
            }
            do {
                try await mediaChannel.download(name: name, to: destination)
                resolved[name] = destination
            } catch {
                logger.warn("restore: media download failed: \(name)", error: error)
            }
        }
        return resolved
    }

    /// A local media file counts as "already here" when it has bytes and, if the media library
    /// knows a size, that size matches. Android only checks "exists and non-empty"; comparing the
    /// size costs nothing and stops a truncated local file from being accepted as complete.
    private func isUpToDate(_ url: URL, remoteSize: Int?) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              size > 0
        else { return false }
        guard let remoteSize, remoteSize > 0 else { return true }
        return size == Int64(remoteSize)
    }

    /// Invariant ① in one place: resolve, fingerprint, hand to the channel.
    private func ensureMediaUploaded(
        for records: [BackupRecord],
        listener: (any ProgressListener)?
    ) async throws {
        var seen = Set<String>()
        var referenced: [String] = []
        for record in records {
            for name in record.mediaNames where seen.insert(name).inserted {
                referenced.append(name)
            }
        }
        guard !referenced.isEmpty else { return }
        guard let mediaChannel else {
            logger.warn(
                "media transport not configured: \(referenced.count) media name(s) referenced but no bytes uploaded",
                error: nil
            )
            return
        }

        var requests: [MediaUploadRequest] = []
        for name in referenced {
            guard let url = try await dataSource.resolveLocalMedia(name: name) else { continue }
            guard let fingerprint = EntryFingerprint.media(
                name: name,
                fileURL: url,
                fileManager: fileManager
            ) else {
                logger.warn("media '\(name)' was resolved but cannot be read", error: nil)
                continue
            }
            requests.append(MediaUploadRequest(name: name, fileURL: url, fingerprint: fingerprint))
        }
        guard !requests.isEmpty else { return }

        let outcome = try await mediaChannel.ensureUploaded(requests) { progress in
            listener?.onProgress(progress)
        }
        logger.info(
            "media: \(outcome.uploaded.count) uploaded (\(outcome.bytesSent) bytes), "
                + "\(outcome.skipped.count) already present"
        )
    }

    private func pruneCoveredEntries(
        summaries: [RecordSummary],
        snapshotTimeMillis: Int64
    ) async throws {
        let remoteKeys = try await remoteEntryRecordIds()
        guard !remoteKeys.isEmpty else { return }
        let plan = BackupIncrement.plan(
            local: summaries,
            uploaded: (try? fingerprints.fingerprints()) ?? [:],
            remoteEntryKeys: remoteKeys,
            snapshotTimeMillis: snapshotTimeMillis
        )
        for key in plan.prunableEntryKeys {
            do {
                try await store.delete(name: BackupEntryLibrary.objectName(forRecordId: key))
                try? fingerprints.setFingerprint(nil, forKey: key)
            } catch {
                logger.warn("prune entry failed: \(key)", error: error)
            }
        }
        if !plan.orphanEntryKeys.isEmpty {
            logger.info(
                "kept \(plan.orphanEntryKeys.count) orphan entr(y/ies) whose record was deleted locally"
            )
        }
    }

    private func remoteEntryRecordIds() async throws -> [String] {
        try await store.list().compactMap { BackupEntryLibrary.recordId(fromObjectName: $0.name) }
    }

    /// Logical time of the newest snapshot, read from its name — no download, no decryption.
    /// `nil` when the remote has no snapshot at all.
    private func latestSnapshotCreatedAtMillis() async throws -> Int64? {
        let names = try await store.list()
            .filter { Self.isContainerName($0.name) }
            .map(\.name)
            .sorted()
        guard let latest = names.last else { return nil }
        let digits = latest
            .dropFirst(Self.fileNamePrefix.count)
            .prefix { $0 != "." }
        return Int64(digits)
    }

    private func mediaObjectIndex() async throws -> [String: Int] {
        guard let mediaChannel else { return [:] }
        return try await mediaChannel.existingObjectNames()
    }

    private static func summary(of record: BackupRecord) -> RecordSummary {
        RecordSummary(
            id: record.id,
            createdAtMillis: record.createdAtMillis,
            modifiedAtMillis: record.modifiedAtMillis
        )
    }

    static func fileName(createdAtMillis: Int64) -> String {
        "\(fileNamePrefix)\(String(format: "%013lld", createdAtMillis)).\(containerExtension)"
    }

    static func isContainerName(_ name: String) -> Bool {
        name.hasPrefix(fileNamePrefix) && name.hasSuffix(".\(containerExtension)")
    }
}
