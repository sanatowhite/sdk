import Foundation

/// One host-owned record.
///
/// `body` is **completely opaque** to this module — the host encodes whatever it likes (JSON,
/// a plist string) into it and gets it back unchanged. That is what keeps backupkit from
/// growing opinions about the host's data model.
///
/// A struct, unlike Android's deliberately-not-`data class`: Swift's synthesized memberwise
/// initializer and `Codable` conformance are additive-safe, whereas Kotlin's `copy()`/
/// `componentN()` freeze into the ABI. The rule being mirrored is "don't freeze a copy
/// constructor into a published API", not "never use a value type".
public struct BackupRecord: Equatable, Sendable, Codable {
    public let id: String
    public let createdAtMillis: Int64
    public let modifiedAtMillis: Int64
    public let body: String
    public let mediaNames: [String]

    public init(
        id: String,
        createdAtMillis: Int64,
        modifiedAtMillis: Int64,
        body: String,
        mediaNames: [String] = []
    ) {
        self.id = id
        self.createdAtMillis = createdAtMillis
        self.modifiedAtMillis = modifiedAtMillis
        self.body = body
        self.mediaNames = mediaNames
    }
}

/// The minimum an incremental comparison needs — so listing summaries never pulls every record
/// body into memory.
public struct RecordSummary: Equatable, Sendable {
    public let id: String
    public let createdAtMillis: Int64
    public let modifiedAtMillis: Int64

    public init(id: String, createdAtMillis: Int64, modifiedAtMillis: Int64) {
        self.id = id
        self.createdAtMillis = createdAtMillis
        self.modifiedAtMillis = modifiedAtMillis
    }
}

/// Export side: what the host wants backed up.
public protocol BackupDataSource: AnyObject {
    /// Host-defined payload schema, written into the manifest so a restore can reject "this is
    /// somebody else's backup".
    var payloadSchema: String { get }
    var payloadSchemaVersion: Int { get }

    func listRecordSummaries() async throws -> [RecordSummary]
    func loadRecord(id: String) async throws -> BackupRecord?
    /// Media name → local file. `nil` means "not found", and the record is still backed up —
    /// a missing image must never fail the whole backup.
    func resolveLocalMedia(name: String) async throws -> URL?
}

/// Manifest header handed to `BackupRestoreTarget.onRestoreStart`.
public struct ManifestHeader: Equatable, Sendable, Codable {
    public let manifestVersion: Int
    public let payloadSchema: String
    public let payloadSchemaVersion: Int
    public let recordCount: Int
    public let createdAtMillis: Int64

    public init(
        manifestVersion: Int,
        payloadSchema: String,
        payloadSchemaVersion: Int,
        recordCount: Int,
        createdAtMillis: Int64
    ) {
        self.manifestVersion = manifestVersion
        self.payloadSchema = payloadSchema
        self.payloadSchemaVersion = payloadSchemaVersion
        self.recordCount = recordCount
        self.createdAtMillis = createdAtMillis
    }
}

/// Restore side: backupkit only decrypts records and materializes media; writing to the host's
/// store, dedupe and preference rules all live here.
///
/// ⚠️ No transaction or rollback guarantee: if `accept` throws, records already accepted stay
/// accepted. This matches common backup implementations (converge via idempotency, not
/// atomicity) — a host that needs stronger guarantees implements them inside `accept`.
public protocol BackupRestoreTarget: AnyObject {
    /// Where media lands. Must be stable for a given target — backupkit uses it to skip
    /// re-downloading media the device already has.
    func mediaDirectory() -> URL

    func onRestoreStart(header: ManifestHeader) async
    func accept(record: BackupRecord, resolvedMedia: [String: URL]) async throws -> Bool
    func onRestoreFinish(restoredCount: Int) async
}

extension BackupRestoreTarget {
    public func onRestoreStart(header: ManifestHeader) async {}
    public func onRestoreFinish(restoredCount: Int) async {}
}
