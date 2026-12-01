import Foundation

/// Everything `AppKitFiles` can fail with.
///
/// One enum for the whole module (store, `ObjectStore`, `DirectoryMigrator`) rather than one error
/// type per type: a host that catches a storage failure should not have to know which of the three
/// raised it. Deliberately **not** `Equatable` — `io` and `migrationFailed` carry an underlying
/// error, and comparing two failures is exactly the assertion that silently passes
/// (`AppResult`'s `==` has the same documented wart). Pattern-match on the case instead.
public enum FileStoreError: Error {
    /// The key is not a legal key. `reason` is a stable, human-readable explanation; it is meant
    /// for logs, not for branching — branch on the case.
    case invalidKey(key: String, reason: String)

    /// The key is legal but nothing is stored under it.
    case notFound(key: String)

    /// `bytes.count` exceeded `FileStoreConfig.maxObjectBytes`. Raised before any IO happened.
    case tooLarge(key: String, limit: Int64, actual: Int64)

    /// The payload's schema version is older than the reader's and there is no way to bring it
    /// forward (no migration hook, or the hook declined).
    case schemaMismatch(found: Int, expected: Int)

    /// A `DirectoryMigrator` step threw. `step` is the `fromVersion` of the step that failed; the
    /// version marker is left at the last successful step so the next launch retries this one.
    case migrationFailed(step: Int, underlying: any Error)

    /// The payload (or the directory) was written by a newer version of the schema than this code
    /// understands. Never decoded silently — new fields would be dropped on the next write.
    case newerSchema(found: Int, supported: Int)

    /// The bytes on disk are not the envelope they claim to be, or they do not decode as the stored
    /// type. Retrying cannot help — the object has to be deleted or re-derived from its source of
    /// truth — which is why this is not folded into `io`: a host's retry policy must be able to tell
    /// "the disk hiccuped" from "this payload is garbage". Mirrors Android's
    /// `FileStoreError.Corrupt`.
    case corruptPayload(key: String, underlying: any Error)

    /// Filesystem or codec failure. `underlying` keeps the original error so callers that care can
    /// inspect `CocoaError`/`POSIXError`/`DecodingError`/`EncodingError`.
    case io(underlying: any Error)
}

extension FileStoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .invalidKey(key, reason):
            return "Invalid key \"\(key)\": \(reason)"
        case let .notFound(key):
            return "No object stored under key \"\(key)\""
        case let .tooLarge(key, limit, actual):
            return "Object \"\(key)\" is \(actual) bytes, over the \(limit)-byte limit"
        case let .schemaMismatch(found, expected):
            return "Payload schema \(found) does not match the expected schema \(expected)"
        case let .migrationFailed(step, underlying):
            return "Migration step starting at version \(step) failed: \(underlying.localizedDescription)"
        case let .newerSchema(found, supported):
            return "Payload schema \(found) is newer than the supported schema \(supported)"
        case let .corruptPayload(key, underlying):
            return "Payload under \"\(key)\" is corrupt: \(underlying.localizedDescription)"
        case let .io(underlying):
            return "Storage IO failed: \(underlying.localizedDescription)"
        }
    }
}
