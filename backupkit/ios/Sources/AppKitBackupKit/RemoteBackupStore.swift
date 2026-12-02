import Foundation

/// A remote object as listed by a `RemoteBackupStore`.
public struct RemoteObject: Equatable, Sendable {
    public let name: String
    public let sizeBytes: Int
    public let createdAtMillis: Int64?

    public init(name: String, sizeBytes: Int, createdAtMillis: Int64? = nil) {
        self.name = name
        self.sizeBytes = sizeBytes
        self.createdAtMillis = createdAtMillis
    }
}

/// A cloud/blob store for containers.
///
/// Five methods, deliberately: this protocol is the entire contract a new backend has to
/// satisfy. The Android module ships a SAF implementation and a Drive one as a separate
/// vendor-backed module; on iOS the equivalent split is documented rather than implemented —
/// see "留白" in `docs/ios-architecture.md`:
///
/// - iCloud Drive would be a `RemoteBackupStore` over `FileManager`'s ubiquitous container
///   (no vendor SDK needed, so it could live in this module);
/// - Google Drive / Dropbox / S3 all need a vendor SDK and would each have to satisfy ADR
///   0011's four conditions in a module of their own (**`AppKitBackupDrive`**, not created
///   here — no dependency is added until a consumer needs it).
public protocol RemoteBackupStore: AnyObject {
    func list() async throws -> [RemoteObject]
    /// Uploads only if an object of that name doesn't exist. This is what makes a retried
    /// backup idempotent instead of creating duplicates.
    func uploadIfAbsent(name: String, data: Data, contentType: String) async throws
    /// Uploads unconditionally (overwrites).
    func upload(name: String, data: Data, contentType: String) async throws
    func download(name: String) async throws -> Data
    func delete(name: String) async throws
}

/// `FileManager`-backed store — a directory on disk, an app group container, or a
/// user-picked folder via a security-scoped bookmark.
///
/// This is the iOS counterpart of Android's `SafBackupStore`: a real, zero-dependency backend
/// that covers "backup to a folder" without any cloud account.
public final class LocalFileBackupStore: RemoteBackupStore {
    private let directory: URL
    private let fileManager: FileManager

    public init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    public func list() async throws -> [RemoteObject] {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let contents = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        )
        return contents.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
                return nil
            }
            return RemoteObject(
                name: url.lastPathComponent,
                sizeBytes: values.fileSize ?? 0,
                createdAtMillis: values.contentModificationDate.map {
                    Int64($0.timeIntervalSince1970 * 1000)
                }
            )
        }
        .sorted { $0.name < $1.name }
    }

    public func uploadIfAbsent(name: String, data: Data, contentType: String) async throws {
        let url = try fileURL(for: name)
        guard !fileManager.fileExists(atPath: url.path) else { return }
        try write(data, to: url)
    }

    public func upload(name: String, data: Data, contentType: String) async throws {
        try write(data, to: try fileURL(for: name))
    }

    public func download(name: String) async throws -> Data {
        try Data(contentsOf: try fileURL(for: name))
    }

    public func delete(name: String) async throws {
        let url = try fileURL(for: name)
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.removeItem(at: url)
    }

    /// The single validation point: every method above resolves its name through here, so an
    /// object name can never be a path that leaves `directory` (`../../x`, an absolute path, a
    /// symlinked subdirectory). Names come from the caller — including names decoded out of a
    /// container — so they are not trusted.
    private func fileURL(for name: String) throws -> URL {
        guard let url = LocalFileBackupStore.resolveName(name, in: directory) else {
            throw BackupNameError.rejected(
                name: name,
                reason: BackupNamePolicy.rejectionReason(for: name) ?? "it resolves outside the store directory"
            )
        }
        return url
    }

    static func resolveName(_ name: String, in directory: URL) -> URL? {
        BackupNamePolicy.resolveWithin(directory, name)
    }

    private func write(_ data: Data, to url: URL) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        // Atomic write: a half-written container that later "exists" would be skipped by
        // `uploadIfAbsent` forever.
        try data.write(to: url, options: .atomic)
    }
}
