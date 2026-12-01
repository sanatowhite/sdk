import AppKitCommon
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One stored object as `list` reports it.
public struct StoredObject: Hashable, Sendable {
    /// The key the object was written under (segments joined with `/`).
    public let key: String
    /// File size in bytes.
    public let sizeBytes: Int64
    /// Filesystem modification time, epoch milliseconds.
    public let modifiedAtMillis: Int64

    public init(key: String, sizeBytes: Int64, modifiedAtMillis: Int64) {
        self.key = key
        self.sizeBytes = sizeBytes
        self.modifiedAtMillis = modifiedAtMillis
    }
}

/// A directory holding opaque byte blobs addressed by string keys.
///
/// This is the store hosts keep writing by hand: "put this payload somewhere under my container,
/// give it a name, and don't let a crash leave a half-written file behind".
///
/// **Not an `actor`, on purpose.** The class holds nothing but its immutable `config`, so it has no
/// state to protect and every method is safe from any thread. Serialising all IO through one actor
/// would only add a global lock between unrelated keys — a 40 MB write for key `a` would block a
/// 200-byte write for key `b` — while buying no atomicity that the filesystem does not already give
/// us: each write is `rename(2)` over its own destination, which POSIX guarantees is atomic. The
/// per-key race (two writers, same key) resolves to "last rename wins", which is the same answer an
/// actor's queue would eventually produce.
///
/// The key space is a plain directory tree: `write(_, forKey: "a/b/c")` creates `a/b/` under the
/// root. `KeyPolicy` is the only validation point; every method funnels through `fileURL(forKey:)` so no
/// entry point can skip it.
public final class FileStore: Sendable {
    /// Name of the migration marker file, reserved at the root of a store.
    ///
    /// It lives here rather than in `DirectoryMigrator` because `KeyPolicy` (a legal key may not
    /// collide with it), `FileStore` (it must not appear in `list`) and the migrator (it owns the
    /// content) all need the same spelling.
    static let versionFileName = ".version"

    public let config: FileStoreConfig

    public init(config: FileStoreConfig) {
        self.config = config
        // Best-effort: every operation re-checks, so a root that cannot be created now surfaces as
        // a typed `.io` from the call that actually needed it, not from a non-throwing initialiser.
        try? FileManager.default.createDirectory(
            at: config.rootDirectory,
            withIntermediateDirectories: true
        )
    }

    /// Convenience for the common case: a store rooted at `rootDirectory` with default settings.
    public convenience init(rootDirectory: URL) {
        self.init(config: FileStoreConfig(rootDirectory: rootDirectory))
    }

    // MARK: - Public API

    /// Writes `bytes` under `key`, atomically.
    ///
    /// The bytes go to a temp file in the **same directory** (same filesystem, so the following
    /// rename cannot degrade into a copy), optionally `fsync`ed, then `rename(2)`d over the
    /// destination. A reader sees either the previous value or the new one, never a prefix, and a
    /// write that fails at any point leaves the previous value untouched and no temp file behind.
    public func write(_ bytes: Data, forKey key: String) async -> AppResult<Void> {
        let destination: URL
        do {
            destination = try fileURL(forKey: key)
        } catch {
            return .failure(error)
        }
        // Checked before any IO: an oversized payload must not leave a temp file that a later
        // `purgeStaleTemporaries` would have to clean up, or that could look like a resumable write.
        if let limit = config.maxObjectBytes, Int64(bytes.count) > limit {
            return .failure(FileStoreError.tooLarge(key: key, limit: limit, actual: Int64(bytes.count)))
        }
        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try atomicWrite(bytes, to: destination)
            return .success(())
        } catch {
            return .failure(FileStoreError.io(underlying: error))
        }
    }

    public func read(key: String) async -> AppResult<Data> {
        let url: URL
        do {
            url = try fileURL(forKey: key)
        } catch {
            return .failure(error)
        }
        guard isStoredFile(at: url) else {
            return .failure(FileStoreError.notFound(key: key))
        }
        do {
            return .success(try Data(contentsOf: url))
        } catch {
            // Vanished between the existence check and the read: "not there" is the honest answer,
            // and it is the same answer `notFound` gives. Anything else is a real IO failure.
            if (error as NSError).code == NSFileReadNoSuchFileError {
                return .failure(FileStoreError.notFound(key: key))
            }
            return .failure(FileStoreError.io(underlying: error))
        }
    }

    /// `false` for an illegal key, a missing key, a directory, or a temp file — there is no fourth
    /// state worth reporting, which is why this does not return an `AppResult`.
    public func exists(key: String) async -> Bool {
        guard let url = try? fileURL(forKey: key) else { return false }
        return isStoredFile(at: url)
    }

    /// Deletes the object under `key`. Idempotent: a missing key is success.
    ///
    /// Only a stored object is removed. A key that happens to name a *directory* (because other
    /// objects live under it) is not an object — `exists` and `read` already say "nothing is stored
    /// under this key" for it, so `delete` reports success and leaves the subtree alone. A silent
    /// recursive delete of everything below a key would be the easiest way for a caller typo to
    /// destroy unrelated objects.
    public func delete(key: String) async -> AppResult<Void> {
        let url: URL
        do {
            url = try fileURL(forKey: key)
        } catch {
            return .failure(error)
        }
        guard isStoredFile(at: url) else { return .success(()) }
        do {
            try FileManager.default.removeItem(at: url)
            return .success(())
        } catch {
            if (error as NSError).code == NSFileNoSuchFileError { return .success(()) }
            return .failure(FileStoreError.io(underlying: error))
        }
    }

    /// Lists stored objects whose key starts with `prefix`, sorted by key.
    ///
    /// In-flight temp files and the migration marker are **not** objects and never appear. `prefix`
    /// is a plain string prefix (`"a/"` selects the subtree, `"a"` also matches `"ab"`), matching
    /// how keys are compared everywhere else in this module.
    public func list(prefix: String = "") async -> AppResult<[StoredObject]> {
        let fileManager = FileManager.default
        let root = config.rootDirectory
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory) else {
            return .success([])
        }
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: [],
            errorHandler: nil
        ) else {
            return .failure(FileStoreError.io(underlying: CocoaError(.fileReadUnknown)))
        }
        let rootComponents = root.standardizedFileURL.pathComponents
        var objects: [StoredObject] = []
        while let url = enumerator.nextObject() as? URL {
            let values = try? url.resourceValues(
                forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
            )
            if values?.isDirectory == true { continue }
            let name = url.lastPathComponent
            if !config.temporarySuffix.isEmpty, name.hasSuffix(config.temporarySuffix) { continue }
            let components = url.standardizedFileURL.pathComponents
            guard components.count > rootComponents.count else { continue }
            let key = components.dropFirst(rootComponents.count).joined(separator: "/")
            // Reserved by `KeyPolicy`, so no legal key can reach this file — but a store whose
            // marker was written by a root-level migration would otherwise show up as an object.
            if key == Self.versionFileName { continue }
            if !prefix.isEmpty, !key.hasPrefix(prefix) { continue }
            let modified = values?.contentModificationDate.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
            objects.append(
                StoredObject(
                    key: key,
                    sizeBytes: Int64(values?.fileSize ?? 0),
                    modifiedAtMillis: modified
                )
            )
        }
        return .success(objects.sorted { $0.key < $1.key })
    }

    /// Moves the object at `from` to `to` (overwriting whatever is at `to`), atomically.
    public func move(from: String, to: String) async -> AppResult<Void> {
        let source: URL
        let destination: URL
        do {
            source = try fileURL(forKey: from)
            destination = try fileURL(forKey: to)
        } catch {
            return .failure(error)
        }
        guard isStoredFile(at: source) else {
            return .failure(FileStoreError.notFound(key: from))
        }
        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try renameOrThrow(from: source, to: destination)
            return .success(())
        } catch {
            return .failure(FileStoreError.io(underlying: error))
        }
    }

    /// Deletes every leftover temp file under the root and returns how many were removed.
    ///
    /// Safe to run when no write is in flight; if one is, its temp file is deleted and that write
    /// fails with an `.io` error rather than producing a corrupt object — pick a moment (startup) at
    /// which the host knows nothing is writing. The SDK calls this on its own exactly never.
    public func purgeStaleTemporaries() async -> AppResult<Int> {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: config.rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [],
            errorHandler: nil
        ) else {
            return .success(0)
        }
        var removed = 0
        while let url = enumerator.nextObject() as? URL {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { continue }
            guard
                !config.temporarySuffix.isEmpty,
                url.lastPathComponent.hasSuffix(config.temporarySuffix)
            else { continue }
            do {
                try fileManager.removeItem(at: url)
                removed += 1
            } catch {
                return .failure(FileStoreError.io(underlying: error))
            }
        }
        return .success(removed)
    }

    // MARK: - Internals shared with `DirectoryMigrator`

    /// Resolves `key` to a path, or throws `.invalidKey`.
    ///
    /// The single validation point: `KeyPolicy` decides legality, and the segment join happens on
    /// validated segments only, so no caller can assemble a path that leaves the root.
    func fileURL(forKey key: String) throws -> URL {
        if let reason = KeyPolicy.rejectionReason(for: key, temporarySuffix: config.temporarySuffix) {
            throw FileStoreError.invalidKey(key: key, reason: reason)
        }
        var url = config.rootDirectory
        for segment in key.split(separator: "/") {
            url.appendPathComponent(String(segment))
        }
        return url
    }

    /// Temp URL for `destination`: same directory, unique per write, ending with the temp suffix.
    ///
    /// The uniqueness is what allows two concurrent writers of the same key to coexist without
    /// trampling each other's temp file; the suffix is what makes the leftover sweepable.
    func temporaryURL(for destination: URL) -> URL {
        destination
            .deletingLastPathComponent()
            .appendingPathComponent(
                "\(destination.lastPathComponent).\(UUID().uuidString)\(config.temporarySuffix)"
            )
    }

    /// Writes `data` to `destination` through a temp file and a rename. Throws the raw error; callers
    /// wrap it in `.io`.
    func atomicWrite(_ data: Data, to destination: URL) throws {
        let temporaryURL = temporaryURL(for: destination)
        guard FileManager.default.createFile(atPath: temporaryURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let handle = try FileHandle(forWritingTo: temporaryURL)
            do {
                try handle.write(contentsOf: data)
                if config.fsyncOnWrite {
                    try handle.synchronize()
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            try renameOrThrow(from: temporaryURL, to: destination)
        } catch {
            // The destination is untouched at this point (the rename is the only thing that touches
            // it), so cleanup is purely about not leaving debris behind.
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    // MARK: - Private

    private func isStoredFile(at url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return !isDirectory.boolValue
    }

    /// `rename(2)` rather than `FileManager.replaceItemAt`: the latter requires the original to
    /// exist (so it cannot create a new key) and stages a backup copy that a crash can leave as a
    /// dot-file next to the object. POSIX rename replaces the destination atomically whether or not
    /// it already exists, and both paths are in one directory, so it never falls back to a copy.
    private func renameOrThrow(from source: URL, to destination: URL) throws {
        guard rename(source.path, destination.path) == 0 else {
            let code = errno
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
