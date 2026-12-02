import XCTest

@testable import AppKitBackupKit

/// A sealer whose ciphertext is **longer** than its plaintext, like any real AEAD (a tag per
/// chunk). This is the case the channel used to get wrong: it wrote and read the server object at
/// *plaintext* offsets, which is only correct for a length-preserving sealer. With a +16-byte tag
/// the second chunk landed in the wrong place and the AAD offset no longer matched on restore.
private final class TaggedMediaBytesSealer: BackupMediaBytesSealer {
    static let tagLength = 16

    /// Records the (offset, isLast) AAD pairs it was called with, so the test can assert the
    /// restore path replays exactly the same AAD the upload path used.
    private(set) var sealedAAD: [(offset: Int64, isLast: Bool)] = []
    private(set) var openedAAD: [(offset: Int64, isLast: Bool)] = []

    func sealChunk(_ plaintext: Data, name: String, offset: Int64, isLast: Bool) throws -> Data {
        sealedAAD.append((offset, isLast))
        // A stand-in tag: deterministic, and it lets the test prove the AAD travelled correctly.
        var tag = Data("tag:\(name):\(offset):\(isLast)".utf8)
        tag = Data(tag.prefix(Self.tagLength))
        while tag.count < Self.tagLength { tag.append(0) }
        return tag + plaintext
    }

    func openChunk(_ sealed: Data, name: String, offset: Int64, isLast: Bool) throws -> Data {
        openedAAD.append((offset, isLast))
        guard sealed.count > Self.tagLength else { throw BackupMediaError.objectNotFound(name: name) }
        return sealed.dropFirst(Self.tagLength)
    }

    func sealedLength(ofPlaintextCount count: Int) throws -> Int {
        count + Self.tagLength
    }

    func plaintextLength(ofSealedCount count: Int) throws -> Int {
        max(0, count - Self.tagLength)
    }
}

/// Fake transport that stores chunks by *ciphertext* offset, so an offset mistake corrupts the
/// file instead of silently succeeding.
private final class OffsetWritingMediaTransport: BackupMediaTransport {
    private(set) var object: [Int64: Data] = [:]
    var totalBytes: Int64 = 0

    func listMedia() async throws -> [RemoteObject] { [] }
    func uploadedBytes(name: String) async throws -> Int64 { totalBytes }

    func putChunk(name: String, offset: Int64, data: Data) async throws {
        object[offset] = data
    }

    func finishUpload(name: String, totalBytes: Int64) async throws {
        self.totalBytes = totalBytes
    }

    func readChunk(name: String, offset: Int64, length: Int) async throws -> Data {
        guard let chunk = object[offset] else {
            throw BackupMediaError.objectNotFound(name: "\(name)@\(offset)")
        }
        return chunk
    }
}

final class BackupMediaSealerLayoutTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-media-sealer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private func makeFile(_ name: String, byteCount: Int) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data((0 ..< byteCount).map { UInt8($0 % 251) }).write(to: url)
        return url
    }

    /// The whole point: a sealer that grows the payload must still round-trip, and the AAD the
    /// restore path replays must equal the AAD the upload path used.
    func testAEADStyleSealerRoundTripsAndReplaysTheSameAAD() async throws {
        let source = try makeFile("clip.m4a", byteCount: 10)
        let sealer = TaggedMediaBytesSealer()
        let transport = OffsetWritingMediaTransport()
        let channel = BackupMediaChannel(transport: transport, sealer: sealer, chunkSize: 4)

        let request = MediaUploadRequest(
            name: "clip.m4a",
            fileURL: source,
            fingerprint: EntryFingerprint.media(name: "clip.m4a", fileURL: source)!
        )
        _ = try await channel.ensureUploaded([request])

        // 3 chunks (4, 4, 2) → each gains a tag.
        XCTAssertEqual(transport.totalBytes, Int64(10 + 3 * TaggedMediaBytesSealer.tagLength))
        let sealedOffsets = transport.object.keys.sorted()
        XCTAssertEqual(sealedOffsets, [0, 20, 40], "chunks are written at ciphertext offsets")

        let restored = directory.appendingPathComponent("restored.m4a")
        try await channel.download(name: "clip.m4a", to: restored)

        XCTAssertEqual(try Data(contentsOf: restored), try Data(contentsOf: source))
        XCTAssertEqual(
            sealer.openedAAD.map(\.offset), sealer.sealedAAD.map(\.offset),
            "the restore path must hand the sealer the same plaintext offsets the upload path used"
        )
        XCTAssertEqual(sealer.openedAAD.map(\.isLast), sealer.sealedAAD.map(\.isLast))
    }

    /// A sealer that keeps lengths must keep working unchanged (the pre-existing contract).
    func testLengthPreservingSealerStillUsesPlaintextOffsets() async throws {
        let source = try makeFile("plain.m4a", byteCount: 10)
        let sealer = TaggedMediaBytesSealer()
        // Passthrough is the in-package length-preserving implementation.
        let transport = OffsetWritingMediaTransport()
        let channel = BackupMediaChannel(transport: transport, sealer: PassthroughMediaBytesSealer(), chunkSize: 4)

        let request = MediaUploadRequest(
            name: "plain.m4a",
            fileURL: source,
            fingerprint: EntryFingerprint.media(name: "plain.m4a", fileURL: source)!
        )
        _ = try await channel.ensureUploaded([request])

        XCTAssertEqual(transport.totalBytes, 10)
        let plainOffsets = transport.object.keys.sorted()
        XCTAssertEqual(plainOffsets, [0, 4, 8])

        let restored = directory.appendingPathComponent("plain-restored.m4a")
        try await channel.download(name: "plain.m4a", to: restored)
        XCTAssertEqual(try Data(contentsOf: restored), try Data(contentsOf: source))
        _ = sealer
    }

    /// Resume has to translate "bytes the store already holds" (ciphertext) back into a plaintext
    /// offset before asking the planner what is left to send.
    func testResumeAfterAPartialChunkUploadsOnlyTheMissingPlaintext() async throws {
        let source = try makeFile("resume.m4a", byteCount: 12)
        let sealer = TaggedMediaBytesSealer()
        let transport = OffsetWritingMediaTransport()
        // Pretend the first sealed chunk (4 plaintext + one tag = 20 bytes) already made it to the
        // store. Sealing an *empty* payload would be 16 bytes and would test the wrong layout.
        let firstChunkSealed = try sealer.sealChunk(
            Data(repeating: 0, count: 4),
            name: "resume.m4a",
            offset: 0,
            isLast: false
        )
        XCTAssertEqual(firstChunkSealed.count, 4 + TaggedMediaBytesSealer.tagLength)
        transport.totalBytes = Int64(firstChunkSealed.count)

        let channel = BackupMediaChannel(transport: transport, sealer: sealer, chunkSize: 4)
        let request = MediaUploadRequest(
            name: "resume.m4a",
            fileURL: source,
            fingerprint: EntryFingerprint.media(name: "resume.m4a", fileURL: source)!
        )
        _ = try await channel.ensureUploaded([request])

        // Chunks 2 and 3 were appended after the pre-existing one; nothing was re-sent for chunk 1.
        let resumedOffsets = transport.object.keys.sorted()
        XCTAssertEqual(
            resumedOffsets,
            [Int64(firstChunkSealed.count), Int64(firstChunkSealed.count) * 2],
            "only the missing chunks are appended, at ciphertext offsets"
        )
    }
}
