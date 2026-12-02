import Foundation

public enum BackupMediaError: Error, LocalizedError {
    /// A media transport was configured without a byte sealer. Refused rather than shipping
    /// plaintext media to a remote store.
    case sealerRequired
    /// The upload finished from the channel's point of view but the library does not show the
    /// object at its full size.
    case uploadIncomplete(name: String, expectedBytes: Int64, actualBytes: Int64)
    /// A chunk read returned fewer bytes than the plan asked for (file truncated mid-upload).
    case chunkOutOfRange(name: String, offset: Int64, expected: Int, actual: Int)
    case objectNotFound(name: String)

    public var errorDescription: String? {
        switch self {
        case .sealerRequired:
            return "A media transport needs a byte sealer; refusing to upload unsealed media."
        case let .uploadIncomplete(name, expected, actual):
            return "Media '\(name)' uploaded \(actual) of \(expected) bytes."
        case let .chunkOutOfRange(name, offset, expected, actual):
            return "Media '\(name)' chunk at \(offset) returned \(actual) of \(expected) bytes."
        case let .objectNotFound(name):
            return "Media '\(name)' is not in the media library."
        }
    }
}

/// Names of the media library objects.
///
/// Media is a **separate channel** from the container: nothing about a picture ever enters a
/// manifest's inline payload, only its name does (`BackupRecord.mediaNames`). This is Android's
/// `media/<name>.sdb` folder, flattened — iOS stores are flat name→bytes, so the folder becomes a
/// name prefix and the `.sdb` suffix becomes `.sbki` (the format identity of this module is
/// `SBKI`, see `BackupContainer`).
public enum BackupMediaLibrary {
    public static let namePrefix = "media-"
    public static let nameSuffix = ".sbki"

    public static func objectName(for name: String) -> String {
        "\(namePrefix)\(BackupNameCodec.encode(name))\(nameSuffix)"
    }

    public static func logicalName(fromObjectName objectName: String) -> String? {
        guard objectName.hasPrefix(namePrefix), objectName.hasSuffix(nameSuffix) else { return nil }
        let start = objectName.index(objectName.startIndex, offsetBy: namePrefix.count)
        let end = objectName.index(objectName.endIndex, offsetBy: -nameSuffix.count)
        guard start <= end else { return nil }
        return BackupNameCodec.decode(String(objectName[start..<end]))
    }

    public static func isMediaName(_ name: String) -> Bool {
        logicalName(fromObjectName: name) != nil
    }
}

/// One contiguous byte range of a media object.
///
/// `offset` — not `index` — is what gets bound into the sealer's authenticated data, so a file
/// uploaded with one chunk size can be downloaded with another and still verify.
public struct MediaChunk: Equatable, Sendable {
    public let index: Int
    public let offset: Int64
    public let length: Int

    public init(index: Int, offset: Int64, length: Int) {
        self.index = index
        self.offset = offset
        self.length = length
    }

    public var range: Range<Int64> { offset..<(offset + Int64(length)) }
}

/// What is left to send for one media object, given how much of it the remote already holds.
public struct MediaUploadPlan: Equatable, Sendable {
    public let name: String
    public let totalBytes: Int64
    public let chunkSize: Int
    /// Byte offset the first pending chunk starts at. Always chunk-aligned (or `totalBytes` when
    /// there is nothing left to send): a half-written chunk cannot be verified, so that chunk is
    /// re-sent whole instead of resumed mid-way.
    public let resumeOffset: Int64
    public let chunks: [MediaChunk]

    public init(
        name: String,
        totalBytes: Int64,
        chunkSize: Int,
        resumeOffset: Int64,
        chunks: [MediaChunk]
    ) {
        self.name = name
        self.totalBytes = totalBytes
        self.chunkSize = chunkSize
        self.resumeOffset = resumeOffset
        self.chunks = chunks
    }

    public var isComplete: Bool { chunks.isEmpty }
}

/// Pure chunk maths. No IO, no clock — every branch is unit-testable.
public enum BackupMediaPlanner {
    /// Splits `totalBytes` into chunks, skipping everything the remote already has.
    ///
    /// - Parameter uploadedBytes: How many bytes of the object the remote already holds. Values
    ///   below zero are clamped to zero; a value at or above `totalBytes` means "done". A value
    ///   that is not chunk-aligned is rounded **down**, because the partial tail can only be
    ///   verified by re-sending it.
    public static func plan(
        name: String,
        totalBytes: Int64,
        chunkSize: Int,
        uploadedBytes: Int64 = 0
    ) -> MediaUploadPlan {
        let size = max(1, chunkSize)
        let total = max(0, totalBytes)
        let uploaded = min(max(0, uploadedBytes), total)
        let alignedStart = (uploaded / Int64(size)) * Int64(size)

        var chunks: [MediaChunk] = []
        var offset = alignedStart
        var index = Int(alignedStart / Int64(size))
        while offset < total {
            let length = Int(min(Int64(size), total - offset))
            chunks.append(MediaChunk(index: index, offset: offset, length: length))
            offset += Int64(length)
            index += 1
        }
        return MediaUploadPlan(
            name: name,
            totalBytes: total,
            chunkSize: size,
            resumeOffset: alignedStart,
            chunks: chunks
        )
    }

    /// Whether a media object has to be (re)uploaded.
    ///
    /// - `remoteSize` of `nil`/`0` means the library has nothing usable — Android treats
    ///   `size <= 0` as absent for the same reason (a zero-byte object is a failed upload).
    /// - A size mismatch means the object is either partial (an interrupted chunked upload) or
    ///   belongs to an older version of the file. Both must be finished/overwritten, which is
    ///   also the only way a resumed upload can ever complete.
    /// - When the library has the exact object and nothing remembers its fingerprint, presence
    ///   wins. That is Android's behaviour and the only safe reading of "another client wrote
    ///   this": re-uploading every media file on every run is what we are trying to avoid.
    /// - When a fingerprint *is* remembered and it differs, the file changed locally.
    public static func needsUpload(
        fingerprint: EntryFingerprint,
        recorded: EntryFingerprint?,
        remoteSize: Int?
    ) -> Bool {
        guard let remoteSize, remoteSize > 0 else { return true }
        guard Int64(remoteSize) == fingerprint.sizeBytes else { return true }
        guard let recorded else { return false }
        return !recorded.matches(fingerprint)
    }
}

/// Seals one chunk of media bytes.
///
/// The seam exists because media must not go to the cloud in the clear: Android seals each media
/// file with the same container codec as the records (`PROFILE_MEDIA`,
/// `CONTENT_OPAQUE_BLOB`). The iOS container layer does not expose opaque-blob sealing yet
/// (`BackupContainer` only seals `{ManifestHeader, [BackupRecord]}`), so the channel takes a
/// sealer instead of assuming one. Until `BackupContainer` grows a `sealBlob/openBlob` pair,
/// hosts have exactly two options: supply their own AEAD sealer, or use
/// `PassthroughMediaBytesSealer` **only** when the transport already encrypts at rest.
///
/// `name`, `offset` and `isLast` must be authenticated (bound as AAD): without them an attacker
/// can silently swap chunks between objects or truncate a file to a prefix.
public protocol BackupMediaBytesSealer: AnyObject {
    func sealChunk(_ plaintext: Data, name: String, offset: Int64, isLast: Bool) throws -> Data
    func openChunk(_ sealed: Data, name: String, offset: Int64, isLast: Bool) throws -> Data

    /// How many bytes `sealChunk` will produce for `count` plaintext bytes.
    ///
    /// The channel needs this because the object on the server is a sequence of **sealed** chunks,
    /// while `offset`/`isLast` (the AAD) are expressed in **plaintext** offsets. A real AEAD adds
    /// a tag per chunk, so ciphertext offsets and plaintext offsets drift apart — without this
    /// method the second chunk onward would be written/read at the wrong place and the AAD would
    /// not match on restore. The default implementation returns `count`, i.e. "my sealing is
    /// length-preserving" (true for `PassthroughMediaBytesSealer`; **not** true for AEAD, which
    /// must override it).
    func sealedLength(ofPlaintextCount count: Int) throws -> Int

    /// The inverse: how many **plaintext** bytes `count` sealed bytes hold.
    ///
    /// Needed on the resume path, where the store reports how many *sealed* bytes it already
    /// holds and the planner thinks in plaintext offsets. Same default as above: identity means
    /// "sealing is length-preserving". An AEAD sealer with a fixed per-chunk tag must override
    /// both and keep them consistent — `plaintextLength(ofSealedCount: sealedLength(ofPlaintextCount: n))`
    /// has to be `>= n` and never negative.
    func plaintextLength(ofSealedCount count: Int) throws -> Int
}

extension BackupMediaBytesSealer {
    public func sealedLength(ofPlaintextCount count: Int) throws -> Int { count }
    public func plaintextLength(ofSealedCount count: Int) throws -> Int { count }
}

/// **No encryption.** Only correct when the transport itself provides confidentiality (a blob
/// store with end-to-end encryption, an encrypted volume). Never pair this with a plain cloud
/// folder — that stores the user's photos in the clear.
public final class PassthroughMediaBytesSealer: BackupMediaBytesSealer {
    public init() {}
    public func sealChunk(_ plaintext: Data, name: String, offset: Int64, isLast: Bool) throws -> Data {
        plaintext
    }

    public func openChunk(_ sealed: Data, name: String, offset: Int64, isLast: Bool) throws -> Data {
        sealed
    }
}

/// The independent, resumable channel for media bytes.
///
/// Five methods, and the split is deliberate: the channel decides *what* to send, the transport
/// decides *how* bytes reach the store. A store with a real resumable/ranged upload implements
/// `uploadedBytes` finely and resumes mid-file; a plain whole-object store reports `0` or the
/// full size and resumes per object (see `RemoteBackupStoreMediaTransport`).
public protocol BackupMediaTransport: AnyObject {
    /// Current contents of the media library (object names, sizes).
    func listMedia() async throws -> [RemoteObject]
    /// How many leading bytes of `name` the store already holds. `0` when absent.
    func uploadedBytes(name: String) async throws -> Int64
    /// Writes `data` at `offset`. Overwriting an already-written range must be a no-op-ish
    /// success — retries rely on that.
    func putChunk(name: String, offset: Int64, data: Data) async throws
    /// Tells the transport every byte up to `totalBytes` has been written, so it can commit
    /// (a whole-object store uploads here).
    func finishUpload(name: String, totalBytes: Int64) async throws
    /// Reads `length` bytes at `offset` for a restore.
    func readChunk(name: String, offset: Int64, length: Int) async throws -> Data
}

/// One media file to consider for upload.
public struct MediaUploadRequest: Equatable, Sendable {
    public let name: String
    public let fileURL: URL
    public let fingerprint: EntryFingerprint

    public init(name: String, fileURL: URL, fingerprint: EntryFingerprint) {
        self.name = name
        self.fileURL = fileURL
        self.fingerprint = fingerprint
    }
}

public struct MediaUploadOutcome: Equatable, Sendable {
    public let uploaded: [String]
    public let skipped: [String]
    public let bytesSent: Int64

    public init(uploaded: [String], skipped: [String], bytesSent: Int64) {
        self.uploaded = uploaded
        self.skipped = skipped
        self.bytesSent = bytesSent
    }
}

/// Drives the media channel: dedupe → chunk → seal → put with per-chunk retry → verify.
///
/// Invariants (they are the reason a snapshot is written only after this returns):
///
/// 1. **No media bytes in the manifest.** Only object names cross into the container.
/// 2. **Nothing is re-sent that the library already holds**, unless a remembered fingerprint says
///    the local file changed.
/// 3. **A failed chunk is retried, not restarted**: the plan is recomputed from
///    `uploadedBytes`, so a retry after a partial upload continues from the last full chunk.
/// 4. **Exhaustion surfaces as an error** — the caller must not write a snapshot referencing
///    media that never landed.
public final class BackupMediaChannel {
    private let transport: any BackupMediaTransport
    private let sealer: any BackupMediaBytesSealer
    private let fingerprints: any BackupFingerprintStore
    private let logger: any BackupLogger
    private let chunkSize: Int
    private let maxAttemptsPerChunk: Int
    private let backoff: (Int) async -> Void

    public init(
        transport: any BackupMediaTransport,
        sealer: any BackupMediaBytesSealer,
        fingerprints: any BackupFingerprintStore = InMemoryBackupFingerprintStore(),
        logger: any BackupLogger = NoBackupLogger.shared,
        chunkSize: Int = 1 << 20,
        maxAttemptsPerChunk: Int = 3,
        backoff: @escaping (Int) async -> Void = BackupMediaChannel.exponentialBackoff
    ) {
        self.transport = transport
        self.sealer = sealer
        self.fingerprints = fingerprints
        self.logger = logger
        self.chunkSize = max(1, chunkSize)
        self.maxAttemptsPerChunk = max(1, maxAttemptsPerChunk)
        self.backoff = backoff
    }

    /// Android's schedule: 1.5s, 3s, 4.5s… — mobile links drop for a second and come back.
    public static func exponentialBackoff(attempt: Int) async {
        let nanoseconds = UInt64(max(1, attempt)) * 1_500_000_000
        try? await Task.sleep(nanoseconds: nanoseconds)
    }

    /// Uploads whatever the library does not already hold.
    @discardableResult
    public func ensureUploaded(
        _ requests: [MediaUploadRequest],
        onProgress: ((BackupProgress) -> Void)? = nil
    ) async throws -> MediaUploadOutcome {
        var seen = Set<String>()
        let unique = requests.filter { seen.insert($0.name).inserted }
        guard !unique.isEmpty else {
            return MediaUploadOutcome(uploaded: [], skipped: [], bytesSent: 0)
        }

        // Listed once per run: one listing answers "is it there, and how big is it" for every
        // file, instead of one round trip per media name.
        let existing = Dictionary(
            (try await transport.listMedia()).map { ($0.name, $0.sizeBytes) },
            uniquingKeysWith: { first, _ in first }
        )
        let recorded = (try? fingerprints.fingerprints()) ?? [:]

        let pending = unique.filter { request in
            let objectName = BackupMediaLibrary.objectName(for: request.name)
            if request.fingerprint.sizeBytes <= 0 {
                // An empty file is not worth a round trip (Android skips `length == 0` too).
                return false
            }
            return BackupMediaPlanner.needsUpload(
                fingerprint: request.fingerprint,
                recorded: recorded[request.name],
                remoteSize: existing[objectName]
            )
        }
        let skipped = unique.filter { request in !pending.contains(where: { $0.name == request.name }) }
        guard !pending.isEmpty else {
            return MediaUploadOutcome(uploaded: [], skipped: skipped.map(\.name), bytesSent: 0)
        }

        onProgress?(BackupProgress(phase: .uploading, completed: 0, total: pending.count))
        var uploaded: [String] = []
        var bytesSent: Int64 = 0

        for (position, request) in pending.enumerated() {
            let objectName = BackupMediaLibrary.objectName(for: request.name)
            let sent = try await uploadOne(request, objectName: objectName)
            bytesSent += sent

            let size = try await transport.uploadedBytes(name: objectName)
            guard size >= request.fingerprint.sizeBytes else {
                throw BackupMediaError.uploadIncomplete(
                    name: request.name,
                    expectedBytes: request.fingerprint.sizeBytes,
                    actualBytes: size
                )
            }
            try fingerprints.setFingerprint(request.fingerprint, forKey: request.name)
            uploaded.append(request.name)
            logger.info("media \(request.name) uploaded (\(sent) of \(request.fingerprint.sizeBytes) bytes sent)")
            onProgress?(BackupProgress(phase: .uploading, completed: position + 1, total: pending.count))
        }

        return MediaUploadOutcome(uploaded: uploaded, skipped: skipped.map(\.name), bytesSent: bytesSent)
    }

    /// Downloads and unseals one media object into `destination`.
    public func download(name: String, to destination: URL) async throws {
        let objectName = BackupMediaLibrary.objectName(for: name)
        let total = try await transport.uploadedBytes(name: objectName)
        guard total > 0 else { throw BackupMediaError.objectNotFound(name: name) }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        _ = FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        do {
            // `total` is the size of the *sealed* object; chunks were sealed from plaintext
            // chunks of `chunkSize`, so walk the object in sealed units and keep a plaintext
            // offset separately for the AAD.
            let sealedFullChunk = Int64(try sealer.sealedLength(ofPlaintextCount: chunkSize))
            var sealedOffset: Int64 = 0
            var plainOffset: Int64 = 0
            while sealedOffset < total {
                let length = Int(min(sealedFullChunk, total - sealedOffset))
                let isLast = sealedOffset + Int64(length) == total
                let sealed = try await transport.readChunk(name: objectName, offset: sealedOffset, length: length)
                let plain = try sealer.openChunk(sealed, name: name, offset: plainOffset, isLast: isLast)
                try handle.write(contentsOf: plain)
                sealedOffset += Int64(length)
                plainOffset += Int64(plain.count)
            }
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }

        // A half-written media file that later "exists" would be treated as already downloaded
        // forever, so the fingerprint is only recorded for a complete object.
        if let fingerprint = EntryFingerprint.media(name: name, fileURL: destination) {
            try? fingerprints.setFingerprint(fingerprint, forKey: name)
        }
    }

    /// The media library's object names that actually have bytes in them.
    public func existingObjectNames() async throws -> [String: Int] {
        let listing = try await transport.listMedia()
        var result: [String: Int] = [:]
        for object in listing where object.sizeBytes > 0 {
            result[object.name] = object.sizeBytes
        }
        return result
    }

    private func uploadOne(_ request: MediaUploadRequest, objectName: String) async throws -> Int64 {
        let total = request.fingerprint.sizeBytes
        // Resume point for *this* run: whatever an earlier run left behind. The store counts
        // **sealed** bytes; the planner and the AAD offsets speak plaintext, so translate first —
        // with an AEAD sealer the two differ by one tag per chunk, and feeding the sealed number
        // straight in makes the planner believe a partial upload is complete.
        let alreadyThereSealed = try await transport.uploadedBytes(name: objectName)
        let alreadyThere = try plaintextBytes(forSealedCount: alreadyThereSealed)
        let plan = BackupMediaPlanner.plan(
            name: request.name,
            totalBytes: total,
            chunkSize: chunkSize,
            uploadedBytes: alreadyThere
        )
        guard !plan.isComplete else { return 0 }

        var sent: Int64 = 0
        // Ciphertext write position. It equals the plaintext offset only when the sealer is
        // length-preserving; with AEAD every chunk adds a tag and the two drift apart.
        var sealedOffset = try sealedBytes(beforePlaintextOffset: plan.chunks.first?.offset ?? 0)
        for chunk in plan.chunks {
            let plain = try readChunk(at: request.fileURL, chunk: chunk, name: request.name)
            let isLast = chunk.offset + Int64(chunk.length) == total
            let sealed = try sealer.sealChunk(
                plain,
                name: request.name,
                offset: chunk.offset,
                isLast: isLast
            )
            try await putWithRetry(objectName: objectName, offset: sealedOffset, data: sealed)
            sealedOffset += Int64(sealed.count)
            sent += Int64(chunk.length)
        }
        try await transport.finishUpload(name: objectName, totalBytes: sealedOffset)
        return sent
    }

    /// Maps a plaintext offset to the ciphertext offset it corresponds to, by replaying the
    /// chunk layout the planner produced. Chunks are uniform except the last, so this is
    /// `fullChunks * sealedLength(chunkSize)` plus the sealed length of the partial tail.
    private func sealedBytes(beforePlaintextOffset offset: Int64) throws -> Int64 {
        guard offset > 0 else { return 0 }
        let fullChunks = offset / Int64(chunkSize)
        let remainder = offset % Int64(chunkSize)
        let sealedFull = Int64(try sealer.sealedLength(ofPlaintextCount: chunkSize))
        guard remainder > 0 else { return fullChunks * sealedFull }
        return fullChunks * sealedFull + Int64(try sealer.sealedLength(ofPlaintextCount: Int(remainder)))
    }

    /// The inverse of `sealedBytes(beforePlaintextOffset:)`: turn "bytes the store already holds"
    /// into the plaintext offset the planner expects.
    private func plaintextBytes(forSealedCount sealed: Int64) throws -> Int64 {
        guard sealed > 0 else { return 0 }
        let sealedFull = Int64(try sealer.sealedLength(ofPlaintextCount: chunkSize))
        guard sealedFull > 0 else { return 0 }
        let fullChunks = sealed / sealedFull
        let remainder = sealed % sealedFull
        guard remainder > 0 else { return fullChunks * Int64(chunkSize) }
        let tail = Int64(try sealer.plaintextLength(ofSealedCount: Int(remainder)))
        return fullChunks * Int64(chunkSize) + max(0, tail)
    }

    private func putWithRetry(objectName: String, offset: Int64, data: Data) async throws {
        var attempt = 1
        while true {
            do {
                try await transport.putChunk(name: objectName, offset: offset, data: data)
                return
            } catch {
                if attempt >= maxAttemptsPerChunk {
                    logger.warn(
                        "media chunk at offset \(offset) of \(objectName) gave up after \(attempt) attempts",
                        error: error
                    )
                    throw error
                }
                logger.warn(
                    "media chunk at offset \(offset) of \(objectName) failed (try \(attempt)"
                        + "/\(maxAttemptsPerChunk)) — retrying",
                    error: error
                )
                await backoff(attempt)
                attempt += 1
            }
        }
    }

    private func readChunk(at fileURL: URL, chunk: MediaChunk, name: String) throws -> Data {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(chunk.offset))
        let data = try handle.read(upToCount: chunk.length) ?? Data()
        guard data.count == chunk.length else {
            throw BackupMediaError.chunkOutOfRange(
                name: name,
                offset: chunk.offset,
                expected: chunk.length,
                actual: data.count
            )
        }
        return data
    }
}

/// `BackupMediaTransport` over a plain whole-object `RemoteBackupStore`.
///
/// Resume granularity here is **per object**: chunks are spooled into `workDirectory` and the
/// store is only touched by `uploadIfAbsent` once every byte is in. That is honest about what a
/// four-method store can promise — `uploadIfAbsent` never overwrites, so a re-run skips finished
/// media for free, and an interrupted run restarts that one file instead of the whole account.
/// A host that needs mid-file resume (Drive/S3 multipart) implements `BackupMediaTransport`
/// itself and reports a real `uploadedBytes`.
public final class RemoteBackupStoreMediaTransport: BackupMediaTransport {
    private let store: any RemoteBackupStore
    private let workDirectory: URL
    private let fileManager: FileManager

    public init(
        store: any RemoteBackupStore,
        workDirectory: URL,
        fileManager: FileManager = .default
    ) {
        self.store = store
        self.workDirectory = workDirectory
        self.fileManager = fileManager
    }

    public func listMedia() async throws -> [RemoteObject] {
        try await store.list().filter { BackupMediaLibrary.isMediaName($0.name) }
    }

    public func uploadedBytes(name: String) async throws -> Int64 {
        if let remote = try await store.list().first(where: { $0.name == name }), remote.sizeBytes > 0 {
            return Int64(remote.sizeBytes)
        }
        let spool = spoolURL(for: name)
        let attributes = try? fileManager.attributesOfItem(atPath: spool.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value
        return max(0, size ?? 0)
    }

    public func putChunk(name: String, offset: Int64, data: Data) async throws {
        let spool = try spoolFile(for: name)
        let handle = try FileHandle(forWritingTo: spool)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: data)
    }

    public func finishUpload(name: String, totalBytes: Int64) async throws {
        let spool = spoolURL(for: name)
        let data = try Data(contentsOf: spool)
        guard Int64(data.count) >= totalBytes else {
            throw BackupMediaError.uploadIncomplete(
                name: name,
                expectedBytes: totalBytes,
                actualBytes: Int64(data.count)
            )
        }
        try await store.uploadIfAbsent(name: name, data: data, contentType: "application/octet-stream")
        try? fileManager.removeItem(at: spool)
    }

    public func readChunk(name: String, offset: Int64, length: Int) async throws -> Data {
        let cached = try await cachedObject(name: name)
        let data = try Data(contentsOf: cached)
        let start = Int(offset)
        guard start >= 0, start + length <= data.count else {
            throw BackupMediaError.chunkOutOfRange(
                name: name,
                offset: offset,
                expected: length,
                actual: max(0, data.count - start)
            )
        }
        return data.subdata(in: start..<(start + length))
    }

    private func cachedObject(name: String) async throws -> URL {
        let cached = spoolURL(for: "download-" + name)
        guard !fileManager.fileExists(atPath: cached.path) else { return cached }
        let data = try await store.download(name: name)
        try fileManager.createDirectory(
            at: cached.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: cached, options: .atomic)
        return cached
    }

    private func spoolURL(for name: String) -> URL {
        workDirectory.appendingPathComponent("media-spool", isDirectory: true)
            .appendingPathComponent(BackupNameCodec.encode(name))
    }

    private func spoolFile(for name: String) throws -> URL {
        let url = spoolURL(for: name)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: url.path) {
            _ = fileManager.createFile(atPath: url.path, contents: nil)
        }
        return url
    }
}
