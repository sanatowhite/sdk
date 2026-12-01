import Foundation

/// One entry's cheap identity: *which* thing (`key`), how big, when it last moved, and optionally
/// what its bytes hash to.
///
/// Two uses, deliberately the same type so the comparison rule can only be written once:
///
/// - **Records** — `key` is `RecordSummary.id`. A record has no file size or hash, so
///   `sizeBytes == 0` and `contentHash == nil`; comparison therefore degrades to
///   `modifiedAtMillis`, which is exactly the signal Android's `:backupkit` prunes entries on
///   (`modifiedAtMillis <= snapshotTimeMillis`). Loading every record body just to hash it would
///   defeat the whole point of `listRecordSummaries()`.
/// - **Media** — `key` is the host's media name, and the fingerprint comes from the file on disk
///   (`sizeBytes` + mtime, plus a SHA-256 when the host asks for one).
///
/// `contentHash` is authoritative **only when both sides have one**. If either side has no hash
/// there is nothing to compare, so the cheaper size+mtime pair decides — reporting "changed"
/// because one side happens to carry a hash would re-upload unchanged media forever.
public struct EntryFingerprint: Equatable, Sendable, Codable {
    public let key: String
    public let sizeBytes: Int64
    public let modifiedAtMillis: Int64
    /// Lower-case hex SHA-256 of the payload, or `nil` when nobody computed one.
    public let contentHash: String?

    public init(
        key: String,
        sizeBytes: Int64,
        modifiedAtMillis: Int64,
        contentHash: String? = nil
    ) {
        self.key = key
        self.sizeBytes = sizeBytes
        self.modifiedAtMillis = modifiedAtMillis
        self.contentHash = contentHash
    }

    /// Fingerprint of a record summary — metadata only, never the body.
    public static func record(_ summary: RecordSummary) -> EntryFingerprint {
        EntryFingerprint(
            key: summary.id,
            sizeBytes: 0,
            modifiedAtMillis: summary.modifiedAtMillis,
            contentHash: nil
        )
    }

    /// Fingerprint of a media file. Returns `nil` when the file is missing or unreadable, which
    /// callers treat as "nothing to upload" (the record is still backed up without its media).
    public static func media(
        name: String,
        fileURL: URL,
        includeContentHash: Bool = false,
        fileManager: FileManager = .default
    ) -> EntryFingerprint? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path) else {
            return nil
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)
            .map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
        var hash: String? = nil
        if includeContentHash, let data = try? Data(contentsOf: fileURL) {
            hash = LogHash.sha256(data).map { String(format: "%02x", $0) }.joined()
        }
        return EntryFingerprint(
            key: name,
            sizeBytes: size,
            modifiedAtMillis: modified,
            contentHash: hash
        )
    }

    /// Whether the two fingerprints describe the same bytes. Never throws, never mutates.
    public func matches(_ other: EntryFingerprint) -> Bool {
        guard key == other.key else { return false }
        if let mine = contentHash, let theirs = other.contentHash {
            return mine == theirs
        }
        return sizeBytes == other.sizeBytes && modifiedAtMillis == other.modifiedAtMillis
    }
}

/// Where the fingerprints of what is already uploaded live.
///
/// backupkit cannot read them back out of the remote container — a sealed container is opaque
/// until it is decrypted, and decrypting every entry on every backup run would cost more than
/// re-uploading. So the index is host-supplied state; the default is in-memory, which makes the
/// SDK behave exactly like Android (the remote listing's presence check decides, nothing is
/// remembered between runs).
public protocol BackupFingerprintStore: AnyObject {
    func fingerprints() throws -> [String: EntryFingerprint]
    func setFingerprint(_ fingerprint: EntryFingerprint?, forKey key: String) throws
}

public final class InMemoryBackupFingerprintStore: BackupFingerprintStore {
    private var storage: [String: EntryFingerprint] = [:]

    public init(_ initial: [String: EntryFingerprint] = [:]) {
        self.storage = initial
    }

    public func fingerprints() throws -> [String: EntryFingerprint] { storage }

    public func setFingerprint(_ fingerprint: EntryFingerprint?, forKey key: String) throws {
        if let fingerprint {
            storage[key] = fingerprint
        } else {
            storage.removeValue(forKey: key)
        }
    }
}

/// Names of the incremental entries on the remote store.
///
/// An entry is *one record, manifest only* — the Android `entries/entry_<id>.sdb` unit. Two
/// properties matter:
///
/// 1. It never carries media bytes. Media lives in the media library (see `BackupMedia.swift`)
///    and an entry only references it by name.
/// 2. Its name is derived from the record id and nothing else, so writing the same record twice
///    overwrites one object instead of accumulating versions. That is what makes a retried
///    backup idempotent.
///
/// Record ids are host-owned and may contain `/`, `:`, spaces or non-ASCII. Android pastes the id
/// straight into the file name; here every byte outside `[A-Za-z0-9._-]` is percent-encoded
/// first, so `LocalFileBackupStore` (which resolves names with `appendingPathComponent`) cannot
/// be talked into writing outside its directory.
public enum BackupEntryLibrary {
    public static let namePrefix = "entry-"
    public static let nameSuffix = ".sbki"

    public static func objectName(forRecordId recordId: String) -> String {
        "\(namePrefix)\(BackupNameCodec.encode(recordId))\(nameSuffix)"
    }

    /// Inverse of `objectName(forRecordId:)`; `nil` for any name that isn't an entry.
    public static func recordId(fromObjectName name: String) -> String? {
        guard name.hasPrefix(namePrefix), name.hasSuffix(nameSuffix) else { return nil }
        let start = name.index(name.startIndex, offsetBy: namePrefix.count)
        let end = name.index(name.endIndex, offsetBy: -nameSuffix.count)
        guard start <= end else { return nil }
        return BackupNameCodec.decode(String(name[start..<end]))
    }

    public static func isEntryName(_ name: String) -> Bool {
        recordId(fromObjectName: name) != nil
    }
}

/// What an incremental run decided to do, and why.
public struct BackupEntryPlan: Equatable, Sendable {
    /// Records whose content may have changed (or that have no entry yet). Order follows the
    /// caller's `listRecordSummaries()` order — it is stable and therefore testable.
    /// `writeEntries`: use `entriesToWrite` when a snapshot exists, so records the snapshot
    /// already carries are not re-sent as entries.
    public let toUpload: [RecordSummary]
    /// Records already covered by an entry whose fingerprint still matches.
    public let unchanged: [RecordSummary]
    /// Remote entries with **no local record**. Never pruned: the record was deleted locally and
    /// that entry may well be the only surviving copy of it.
    public let orphanEntryKeys: [String]
    /// Remote entries that are safe to drop once a snapshot covers them: the record still exists
    /// locally *and* the snapshot was taken at or after its last modification.
    public let prunableEntryKeys: [String]
    /// Local records the newest snapshot already carries. They need no entry of their own — the
    /// snapshot *is* their backup. Empty when no snapshot time was supplied.
    public let coveredBySnapshot: [RecordSummary]

    public init(
        toUpload: [RecordSummary],
        unchanged: [RecordSummary],
        orphanEntryKeys: [String],
        prunableEntryKeys: [String],
        coveredBySnapshot: [RecordSummary] = []
    ) {
        self.toUpload = toUpload
        self.unchanged = unchanged
        self.orphanEntryKeys = orphanEntryKeys
        self.prunableEntryKeys = prunableEntryKeys
        self.coveredBySnapshot = coveredBySnapshot
    }

    /// The entries that actually have to be written: everything that changed and that the newest
    /// snapshot does not already carry.
    public var entriesToWrite: [RecordSummary] {
        let covered = Set(coveredBySnapshot.map(\.id))
        return toUpload.filter { !covered.contains($0.id) }
    }
}

/// Pure incremental logic: which entries to (re)write, and which the SDK may prune afterwards.
///
/// Mirrors Android `:backupkit`'s three transfer units one-to-one:
///
/// | Android | here |
/// |---|---|
/// | `backupEntryDelta(id)` → `entries/entry_<id>.sdb`, manifest only | `writeEntry(recordId:)` |
/// | `writeSnapshot` → full manifest, then prune covered entries | `writeSnapshot()` + `pruneCoveredEntries` |
/// | restore = snapshot ∪ entries | `restore()` imports every archive, newest snapshot first |
///
/// **There are no tombstones, on purpose.** Android does not record deletions either: deleting a
/// record locally leaves its entry in `entries/` forever (invariant ③ of
/// `BackupOrchestrator`'s KDoc — an orphan entry may be the only backup of that record), and a
/// restore therefore brings it back. Anyone who wants deletions to travel needs a host-side
/// decision (`BackupRestoreTarget.accept` returning `false`), not a second format.
public enum BackupIncrement {
    /// Plans the entry work for one run.
    ///
    /// - Parameters:
    ///   - local: What the host has right now (`listRecordSummaries()`).
    ///   - uploaded: Fingerprints of entries this device has written (`EntryFingerprint.record`
    ///     values keyed by record id). **A record with no remembered fingerprint is treated as
    ///     changed**, even when an entry for it exists remotely: remote presence only proves *some*
    ///     backup exists, not that it is current, and the default store is in-memory (so a relaunch
    ///     legitimately has no fingerprints). Hosts that want "skip what is already remote" must
    ///     supply a persistent fingerprint store — that is the only safe way to answer the question.
    ///   - remoteEntryKeys: Record **ids** decoded from the remote `entry-*.sbki` objects
    ///     (`BackupEntryLibrary.recordId(fromObjectName:)`), *not* object names. Passing names
    ///     silently degrades to "nothing is remote, everything is an orphan".
    ///   - snapshotTimeMillis: Logical time of the snapshot that has just been verified, or `nil`
    ///     when no snapshot was written in this run (then nothing is prunable yet).
    public static func plan(
        local: [RecordSummary],
        uploaded: [String: EntryFingerprint] = [:],
        remoteEntryKeys: [String] = [],
        snapshotTimeMillis: Int64? = nil
    ) -> BackupEntryPlan {
        var localById: [String: RecordSummary] = [:]
        var orderedLocal: [RecordSummary] = []
        for summary in local where localById[summary.id] == nil {
            localById[summary.id] = summary
            orderedLocal.append(summary)
        }
        let remoteKeys = Set(remoteEntryKeys)

        var toUpload: [RecordSummary] = []
        var unchanged: [RecordSummary] = []
        for summary in orderedLocal {
            let isRemote = remoteKeys.contains(summary.id)
            let recorded = uploaded[summary.id]
            let isChanged = recorded.map { !EntryFingerprint.record(summary).matches($0) } ?? true
            if !isRemote || isChanged {
                toUpload.append(summary)
            } else {
                unchanged.append(summary)
            }
        }

        let orphanEntryKeys = remoteKeys
            .filter { localById[$0] == nil }
            .sorted()

        var prunableEntryKeys: [String] = []
        var coveredBySnapshot: [RecordSummary] = []
        if let snapshotTimeMillis {
            prunableEntryKeys = remoteEntryKeys
                .filter { key in
                    guard let summary = localById[key] else { return false }
                    // Android's coverage test: the snapshot was taken at/after the record's last
                    // modification, so the snapshot itself now carries that record.
                    return summary.modifiedAtMillis <= snapshotTimeMillis
                }
                .sorted()
            coveredBySnapshot = orderedLocal.filter { $0.modifiedAtMillis <= snapshotTimeMillis }
        }

        return BackupEntryPlan(
            toUpload: toUpload,
            unchanged: unchanged,
            orphanEntryKeys: orphanEntryKeys,
            prunableEntryKeys: prunableEntryKeys,
            coveredBySnapshot: coveredBySnapshot
        )
    }
}

/// Percent-encoding for object names, so a host-owned id/name can never escape the store's
/// directory. Deliberately not `urlPathAllowed`: this is about *file names*, and `.`/`..` must
/// survive encoding rather than be mistaken for path traversal (they encode to `%2E`, which is
/// still a legal file name and decodes back to the original character).
enum BackupNameCodec {
    private static let unreserved: Set<UInt8> = {
        var set = Set<UInt8>()
        for byte in UInt8(ascii: "a")...UInt8(ascii: "z") { set.insert(byte) }
        for byte in UInt8(ascii: "A")...UInt8(ascii: "Z") { set.insert(byte) }
        for byte in UInt8(ascii: "0")...UInt8(ascii: "9") { set.insert(byte) }
        set.insert(UInt8(ascii: "."))
        set.insert(UInt8(ascii: "_"))
        set.insert(UInt8(ascii: "-"))
        return set
    }()

    static func encode(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.utf8.count)
        for byte in raw.utf8 {
            if unreserved.contains(byte) {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    static func decode(_ encoded: String) -> String? {
        let bytes = Array(encoded.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "%") {
                guard index + 2 < bytes.count,
                      let high = hexValue(bytes[index + 1]),
                      let low = hexValue(bytes[index + 2])
                else { return nil }
                out.append(high << 4 | low)
                index += 3
            } else {
                out.append(byte)
                index += 1
            }
        }
        return String(bytes: out, encoding: .utf8)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}
