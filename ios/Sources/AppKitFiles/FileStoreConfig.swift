import Foundation

/// Configuration for a `FileStore`.
///
/// Every field is `let`: a store is a handle onto one directory, and letting its root change at
/// runtime would mean "the same key reads two different files depending on when you looked".
/// A different layout is a different store.
public struct FileStoreConfig: Sendable {
    /// The suffix that marks a file as an in-flight write rather than a stored object.
    ///
    /// `KeyPolicy` refuses keys ending with it, which is what makes "anything on disk ending with
    /// this suffix is a temporary file" a true statement instead of a heuristic.
    public static let defaultTemporarySuffix = ".tmp"

    /// Directory that is the store's universe. Keys never resolve outside it.
    public let rootDirectory: URL

    /// Suffix appended to an in-flight write's temp file. A blank value falls back to
    /// `defaultTemporarySuffix`, because an empty suffix would make **every** object look like a
    /// temporary file (`list` would return nothing and `purgeStaleTemporaries` would delete
    /// everything).
    public let temporarySuffix: String

    /// `fsync` the temp file before the rename.
    ///
    /// `true` is the default because the interesting property is "a successful `write` survives a
    /// crash". Turning it off trades that for write throughput; it does **not** weaken atomicity —
    /// readers still never observe a half-written value, they may just observe nothing after a
    /// power loss.
    public let fsyncOnWrite: Bool

    /// Hard upper bound on a single object's size. `nil` means "no limit imposed by this module".
    ///
    /// Enforced **before** a byte is written, so an oversized payload never even creates a temp
    /// file — there is nothing to clean up and nothing that can later be mistaken for a resumable
    /// write.
    public let maxObjectBytes: Int64?

    public init(
        rootDirectory: URL,
        temporarySuffix: String = FileStoreConfig.defaultTemporarySuffix,
        fsyncOnWrite: Bool = true,
        maxObjectBytes: Int64? = nil
    ) {
        self.rootDirectory = rootDirectory
        self.temporarySuffix = temporarySuffix.isEmpty ? FileStoreConfig.defaultTemporarySuffix : temporarySuffix
        self.fsyncOnWrite = fsyncOnWrite
        self.maxObjectBytes = maxObjectBytes
    }
}
