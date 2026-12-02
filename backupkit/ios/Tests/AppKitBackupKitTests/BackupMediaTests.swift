import XCTest
@testable import AppKitBackupKit

enum FakeTransportError: Error {
    case boom
}

/// A resumable, in-memory media transport. Deliberately models a *real* ranged upload: bytes
/// written so far stay readable through `uploadedBytes`, so a failure halfway through a file is
/// observable as a resume point rather than as "start over".
final class FakeMediaTransport: BackupMediaTransport {
    private(set) var objects: [String: Data] = [:]
    private(set) var putOffsets: [Int64] = []
    private(set) var finishCount = 0

    /// Fails the first `putChunk` at this offset, then behaves.
    var failOnceAtOffset: Int64?
    /// Fails every `putChunk` at this offset.
    var alwaysFailAtOffset: Int64?
    private var alreadyFailedOnce = false

    func listMedia() async throws -> [RemoteObject] {
        objects.map { RemoteObject(name: $0.key, sizeBytes: $0.value.count) }
    }

    func uploadedBytes(name: String) async throws -> Int64 {
        Int64(objects[name]?.count ?? 0)
    }

    func putChunk(name: String, offset: Int64, data: Data) async throws {
        putOffsets.append(offset)
        if alwaysFailAtOffset == offset { throw FakeTransportError.boom }
        if failOnceAtOffset == offset, !alreadyFailedOnce {
            alreadyFailedOnce = true
            throw FakeTransportError.boom
        }
        var stored = objects[name] ?? Data()
        let start = Int(offset)
        if stored.count < start {
            stored.append(Data(repeating: 0, count: start - stored.count))
        }
        let end = start + data.count
        if stored.count < end {
            stored.append(Data(repeating: 0, count: end - stored.count))
        }
        stored.replaceSubrange(start..<end, with: data)
        objects[name] = stored
    }

    func finishUpload(name: String, totalBytes: Int64) async throws {
        finishCount += 1
    }

    func readChunk(name: String, offset: Int64, length: Int) async throws -> Data {
        guard let data = objects[name] else { throw BackupMediaError.objectNotFound(name: name) }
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

    /// Test-only shortcut: seed a complete object.
    func seed(name: String, bytes: Data) {
        objects[name] = bytes
    }

    /// Test-only shortcut: forget the recorded chunk offsets, so the next phase can assert on
    /// exactly what it re-sent.
    func resetPutLog() {
        putOffsets.removeAll()
    }
}

/// Sealer that is trivially reversible but not a no-op, so a test can tell "sealed" from "raw".
final class ReversingMediaBytesSealer: BackupMediaBytesSealer {
    func sealChunk(_ plaintext: Data, name: String, offset: Int64, isLast: Bool) throws -> Data {
        Data(plaintext.reversed())
    }

    func openChunk(_ sealed: Data, name: String, offset: Int64, isLast: Bool) throws -> Data {
        Data(sealed.reversed())
    }
}

final class BackupMediaTests: XCTestCase {
    private var directory: URL!
    private var chunkFile: URL!
    private let payload = Data((0..<10).map { UInt8($0) })

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        chunkFile = directory.appendingPathComponent("clip.m4a")
        try payload.write(to: chunkFile)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func request(name: String = "clip.m4a", size: Int64 = 10) -> MediaUploadRequest {
        MediaUploadRequest(
            name: name,
            fileURL: chunkFile,
            fingerprint: EntryFingerprint(key: name, sizeBytes: size, modifiedAtMillis: 42)
        )
    }

    /// What `ReversingMediaBytesSealer` produces for `data` when it is chunked at `chunkSize`:
    /// the sealer works per chunk, so the expected object is per-chunk reversed, not reversed as
    /// one blob.
    private func chunkReversed(_ data: Data, chunkSize: Int) -> Data {
        var out = Data()
        var offset = 0
        let bytes = Array(data)
        while offset < bytes.count {
            let end = min(offset + chunkSize, bytes.count)
            out.append(contentsOf: bytes[offset..<end].reversed())
            offset = end
        }
        return out
    }

    private func channel(
        transport: FakeMediaTransport,
        fingerprints: any BackupFingerprintStore = InMemoryBackupFingerprintStore(),
        chunkSize: Int = 4,
        maxAttempts: Int = 2
    ) -> BackupMediaChannel {
        BackupMediaChannel(
            transport: transport,
            sealer: ReversingMediaBytesSealer(),
            fingerprints: fingerprints,
            chunkSize: chunkSize,
            maxAttemptsPerChunk: maxAttempts,
            backoff: { _ in }
        )
    }

    // MARK: - Chunk planning (pure)

    func testChunkPlanSplitsIntoFullChunksWithAShortTail() {
        let plan = BackupMediaPlanner.plan(name: "clip", totalBytes: 10, chunkSize: 4)

        XCTAssertEqual(plan.chunks.map(\.length), [4, 4, 2])
        XCTAssertEqual(plan.chunks.map(\.offset), [0, 4, 8])
        XCTAssertEqual(plan.resumeOffset, 0)
        XCTAssertFalse(plan.isComplete)
    }

    func testEmptyMediaNeedsNoChunks() {
        let plan = BackupMediaPlanner.plan(name: "clip", totalBytes: 0, chunkSize: 4)
        XCTAssertTrue(plan.chunks.isEmpty)
        XCTAssertTrue(plan.isComplete)
    }

    func testResumeRoundsDownToTheLastCompleteChunk() {
        // 10 bytes received, chunk size 4: bytes 8..<10 are a half-written chunk that cannot be
        // verified, so the plan re-sends it whole rather than trusting it.
        let plan = BackupMediaPlanner.plan(name: "clip", totalBytes: 10, chunkSize: 4, uploadedBytes: 10)
        XCTAssertEqual(plan.resumeOffset, 8)
        XCTAssertEqual(plan.chunks.map(\.offset), [8])

        let aligned = BackupMediaPlanner.plan(name: "clip", totalBytes: 10, chunkSize: 4, uploadedBytes: 8)
        XCTAssertEqual(aligned.resumeOffset, 8)
        XCTAssertEqual(aligned.chunks.map(\.length), [2])
    }

    func testAFullyUploadedAlignedObjectHasNothingLeftToSend() {
        let plan = BackupMediaPlanner.plan(name: "clip", totalBytes: 8, chunkSize: 4, uploadedBytes: 8)
        XCTAssertTrue(plan.isComplete)
        XCTAssertEqual(plan.resumeOffset, 8)
    }

    func testAnObjectLargerThanTheLocalFileIsRewrittenFromZero() {
        // The library holds an older, bigger version of this name: there is nothing worth
        // resuming from, so the whole file is sent again.
        let plan = BackupMediaPlanner.plan(name: "clip", totalBytes: 2, chunkSize: 4, uploadedBytes: 99)
        XCTAssertEqual(plan.resumeOffset, 0)
        XCTAssertEqual(plan.chunks.map(\.offset), [0])
        XCTAssertEqual(plan.chunks.map(\.length), [2])
        XCTAssertFalse(plan.isComplete)
    }

    func testUploadDecisionMatrix() {
        let current = EntryFingerprint(key: "a.jpg", sizeBytes: 10, modifiedAtMillis: 5)
        let stale = EntryFingerprint(key: "a.jpg", sizeBytes: 10, modifiedAtMillis: 4)

        XCTAssertTrue(BackupMediaPlanner.needsUpload(fingerprint: current, recorded: nil, remoteSize: nil))
        XCTAssertTrue(BackupMediaPlanner.needsUpload(fingerprint: current, recorded: nil, remoteSize: 0))
        XCTAssertTrue(
            BackupMediaPlanner.needsUpload(fingerprint: current, recorded: nil, remoteSize: 4),
            "a short object is a half-finished upload, not a finished one"
        )
        XCTAssertFalse(
            BackupMediaPlanner.needsUpload(fingerprint: current, recorded: nil, remoteSize: 10),
            "presence at the right size is enough when nothing is remembered — Android's rule"
        )
        XCTAssertFalse(BackupMediaPlanner.needsUpload(fingerprint: current, recorded: current, remoteSize: 10))
        XCTAssertTrue(BackupMediaPlanner.needsUpload(fingerprint: current, recorded: stale, remoteSize: 10))
    }

    // MARK: - Channel

    func testEnsureUploadedSkipsMediaTheLibraryAlreadyHolds() async throws {
        let transport = FakeMediaTransport()
        transport.seed(name: BackupMediaLibrary.objectName(for: "clip.m4a"), bytes: payload)

        let outcome = try await channel(transport: transport).ensureUploaded([request()])

        XCTAssertEqual(outcome.skipped, ["clip.m4a"])
        XCTAssertTrue(outcome.uploaded.isEmpty)
        XCTAssertTrue(transport.putOffsets.isEmpty, "an unchanged media file must cost zero chunks")
    }

    func testTransientChunkFailureIsRetriedWithoutRestartingTheFile() async throws {
        let transport = FakeMediaTransport()
        transport.failOnceAtOffset = 4

        let outcome = try await channel(transport: transport).ensureUploaded([request()])

        XCTAssertEqual(outcome.uploaded, ["clip.m4a"])
        XCTAssertEqual(transport.putOffsets, [0, 4, 4, 8], "only the failed chunk is repeated")
        XCTAssertEqual(
            transport.objects[BackupMediaLibrary.objectName(for: "clip.m4a")],
            chunkReversed(payload, chunkSize: 4)
        )
        XCTAssertEqual(transport.finishCount, 1)
    }

    func testExhaustedChunkRetriesThrowInsteadOfCommitting() async throws {
        let transport = FakeMediaTransport()
        transport.alwaysFailAtOffset = 4
        let fingerprints = InMemoryBackupFingerprintStore()

        do {
            _ = try await channel(transport: transport, fingerprints: fingerprints, maxAttempts: 2)
                .ensureUploaded([request()])
            XCTFail("a media file that never lands must fail the run")
        } catch {
            // expected
        }
        XCTAssertEqual(transport.putOffsets, [0, 4, 4], "bounded: 2 attempts for the failing chunk")
        XCTAssertEqual(transport.finishCount, 0)
        XCTAssertTrue(try fingerprints.fingerprints().isEmpty, "no fingerprint for a partial object")
    }

    func testASecondRunResumesFromTheByteTheFailedOneStoppedAt() async throws {
        let transport = FakeMediaTransport()
        transport.alwaysFailAtOffset = 4
        let fingerprints = InMemoryBackupFingerprintStore()
        _ = try? await channel(transport: transport, fingerprints: fingerprints).ensureUploaded([request()])

        // The network comes back.
        transport.alwaysFailAtOffset = nil
        transport.resetPutLog()
        let outcome = try await channel(transport: transport, fingerprints: fingerprints)
            .ensureUploaded([request()])

        XCTAssertEqual(outcome.uploaded, ["clip.m4a"])
        XCTAssertEqual(transport.putOffsets, [4, 8], "chunk 0 is not re-sent")
        XCTAssertEqual(
            transport.objects[BackupMediaLibrary.objectName(for: "clip.m4a")],
            chunkReversed(payload, chunkSize: 4)
        )
    }

    func testEmptyMediaIsNeverSent() async throws {
        let empty = directory.appendingPathComponent("empty.jpg")
        try Data().write(to: empty)
        let transport = FakeMediaTransport()

        let outcome = try await channel(transport: transport).ensureUploaded([
            MediaUploadRequest(
                name: "empty.jpg",
                fileURL: empty,
                fingerprint: EntryFingerprint(key: "empty.jpg", sizeBytes: 0, modifiedAtMillis: 1)
            ),
        ])

        XCTAssertTrue(outcome.uploaded.isEmpty)
        XCTAssertEqual(outcome.skipped, ["empty.jpg"])
        XCTAssertTrue(transport.putOffsets.isEmpty)
    }

    func testDownloadReassemblesChunksOfAnySize() async throws {
        let transport = FakeMediaTransport()
        transport.seed(name: BackupMediaLibrary.objectName(for: "clip.m4a"), bytes: payload)
        let destination = directory.appendingPathComponent("restored/clip.m4a")

        // Downloaded at 3 bytes per chunk although the object was written at 4: chunk boundaries
        // are the reader's business, only the offsets are authenticated.
        let channel = BackupMediaChannel(
            transport: transport,
            sealer: PassthroughMediaBytesSealer(),
            chunkSize: 3,
            backoff: { _ in }
        )
        try await channel.download(name: "clip.m4a", to: destination)

        XCTAssertEqual(try Data(contentsOf: destination), payload)
    }

    func testDownloadOfAMissingObjectFails() async {
        do {
            try await channel(transport: FakeMediaTransport())
                .download(name: "nope.jpg", to: directory.appendingPathComponent("nope.jpg"))
            XCTFail("missing media must throw")
        } catch {
            // expected
        }
    }

    func testMediaObjectNamesRoundTripHostileNames() {
        for name in ["photo.jpg", "a/b.png", "声音 2026:01.m4a"] {
            let objectName = BackupMediaLibrary.objectName(for: name)
            XCTAssertFalse(objectName.contains("/"))
            XCTAssertEqual(BackupMediaLibrary.logicalName(fromObjectName: objectName), name)
            XCTAssertTrue(BackupMediaLibrary.isMediaName(objectName))
        }
        XCTAssertFalse(BackupMediaLibrary.isMediaName("entry-1.sbki"))
    }
}
