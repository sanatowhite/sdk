import CryptoKit
import XCTest
@testable import AppKitLogKit

/// The cross-toolchain golden vector for the `LKF1` on-disk format — the **Swift half**.
///
/// Two directions, both hard requirements:
///  - **A**: a file written by Android `:logkit` (committed as `Fixtures/android-written-lkf1.logkit`)
///    must decode here, field by field.
///  - **B**: a file written *here* (committed as `Fixtures/ios-written-lkf1.logkit`) must decode in
///    `logkit/android/src/test/.../GoldenVectorInteropTest.kt`.
///
/// Both archives are produced by the real writer (`LogStore` → `LogFrameCodec` → `LogRecordCodec`),
/// with the clock, randomness, pid and process/thread identity injected, so the bytes are
/// reproducible. Without the injection neither archive could be re-derived, and "the committed
/// fixture still matches what this writer produces" would be an unchecked claim.
///
/// See `logkit/fixtures/README.md` for the fixture contract and the regeneration procedure.
final class LogFormatGoldenVectorTests: XCTestCase {
    /// The golden vectors live in the `logkit` **module** directory (`logkit/fixtures/`), not
    /// inside any SPM target — they are shared with Android's `:logkit` tests, which is the whole
    /// point of the contract. Resolved by walking up from this file until the directory exists, so
    /// it survives both halves being moved under the module-first layout.
    private static func locateFixturesDirectory() -> URL {
        var candidate = URL(fileURLWithPath: #filePath)
        while candidate.path != "/" {
            candidate.deleteLastPathComponent()
            let fixtures = candidate.appendingPathComponent("logkit/fixtures", isDirectory: true)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: fixtures.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return fixtures
            }
        }
        fatalError("could not locate logkit/fixtures from \(#filePath)")
    }

    private static let fixturesDirectory = locateFixturesDirectory()

    private static let androidFixtureName = "android-written-lkf1.logkit"
    private static let iosFixtureName = "ios-written-lkf1.logkit"

    /// Test-only key material; the production recipient keys' private halves are not in the repo.
    private static let expectedKeyID: UInt32 = 0x4EFF_3DDC

    private var privateKey: P256.KeyAgreement.PrivateKey!
    private var publicKeyBase64: String!
    private var workDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let scalar = try Data(hex: try Self.readFixture("golden-p256-scalar.hex"))
        privateKey = try P256.KeyAgreement.PrivateKey(rawRepresentation: scalar)
        publicKeyBase64 = try Self.readFixture("golden-p256-public-key.b64")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("logkit-golden-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let workDirectory { try? FileManager.default.removeItem(at: workDirectory) }
        try super.tearDownWithError()
    }

    // MARK: - The fixture key pair

    /// The three key files are three encodings of one pair. If they ever drift, every other test
    /// in this class fails for a confusing reason — so pin the relationship explicitly.
    func testFixtureKeyMaterialIsSelfConsistent() throws {
        let spki = try Data(base64Encoded: XCTUnwrap(publicKeyBase64))
        let derived = privateKey.publicKey.derRepresentation
        XCTAssertEqual(derived, spki, "golden-p256-scalar.hex does not match golden-p256-public-key.b64")
        XCTAssertEqual(LogCrypto.keyID(for: privateKey.publicKey), Self.expectedKeyID)
    }

    // MARK: - Direction A: Android wrote it, iOS reads it

    func testReadsAndroidWrittenFixture() throws {
        let data = try Data(contentsOf: Self.fixtureURL(Self.androidFixtureName))
        let header = try LogFileHeader.decode(from: data)

        XCTAssertEqual(header.formatVersion, 1)
        XCTAssertEqual(header.kemID, LogFormat.kemIDECIESP256)
        XCTAssertEqual(header.aeadID, LogFormat.aeadIDAES256GCM)
        XCTAssertEqual(header.compressionID, LogFormat.compressionIDRawDeflate)
        XCTAssertEqual(header.keyID, Self.expectedKeyID)
        XCTAssertEqual(header.fileSeq, 0)
        XCTAssertEqual(header.pid, 4242)
        XCTAssertEqual(header.processTag, "golden")
        XCTAssertEqual(header.createdAtWallMillis, 1_700_000_000_000)
        XCTAssertEqual(header.createdAtElapsedNanos, 1_000_000_000)
        XCTAssertEqual(header.wrappedKey.count, LogFormat.wrappedKeyLength)
        XCTAssertEqual(header.nonceSalt.count, LogFormat.nonceSaltLength)
        XCTAssertEqual(header.headerLength % LogFormat.headerAlignment, 0)
        XCTAssertEqual(
            header.metadata,
            ["app": "logkit-golden", "producer": "android", "spec": "lkf1-v1"]
        )

        let detailed = try LogArchiveReader.readDetailed(
            url: Self.fixtureURL(Self.androidFixtureName),
            privateKey: privateKey
        )
        let records = detailed.records
        XCTAssertEqual(records.count, 3)

        XCTAssertEqual(records[0].seq, 0)
        XCTAssertEqual(records[0].level, .debug)
        XCTAssertEqual(records[0].tag, "golden")
        XCTAssertEqual(records[0].threadName, "main")
        XCTAssertEqual(records[0].threadID, 1)
        XCTAssertEqual(records[0].timestampMillis, 1_700_000_000_001)
        XCTAssertEqual(records[0].elapsedNanos, 1_000)
        XCTAssertEqual(records[0].message, "hello from LKF1")

        XCTAssertEqual(records[1].seq, 1)
        XCTAssertEqual(records[1].level, .warning)
        XCTAssertEqual(records[1].tag, "checkout")
        XCTAssertEqual(records[1].threadName, "worker-1")
        XCTAssertEqual(records[1].threadID, 17)
        XCTAssertEqual(records[1].timestampMillis, 1_700_000_000_002)
        XCTAssertEqual(records[1].elapsedNanos, 2_000)
        XCTAssertEqual(records[1].message, "unicode ✓ 中文 émoji 🚀")

        XCTAssertEqual(records[2].seq, 2)
        XCTAssertEqual(records[2].level, .error)
        XCTAssertEqual(records[2].tag, "")
        XCTAssertEqual(records[2].threadName, "")
        XCTAssertEqual(records[2].threadID, 256)
        XCTAssertEqual(records[2].timestampMillis, 1_700_000_000_003)
        XCTAssertEqual(records[2].elapsedNanos, 3_000)
        XCTAssertEqual(records[2].message, "")

        XCTAssertEqual(detailed.diagnostics.frames, 2, "records 0-1 in frame 0, record 2 in frame 1")
        XCTAssertEqual(detailed.diagnostics.resyncs, 0)
        XCTAssertEqual(detailed.diagnostics.authenticationFailures, 0)
        XCTAssertEqual(detailed.diagnostics.truncatedTailBytes, 0)
    }

    /// The public reader path (`read`) must agree with the detailed one — it is what hosts call.
    func testPublicReaderReturnsTheSameRecordsAsTheDetailedPath() throws {
        let url = Self.fixtureURL(Self.androidFixtureName)
        let records = try LogArchiveReader.read(url: url, privateKey: privateKey)
        XCTAssertEqual(records.map(\.message), ["hello from LKF1", "unicode ✓ 中文 émoji 🚀", ""])
        XCTAssertEqual(records.map(\.level), [.debug, .warning, .error])
        XCTAssertEqual(records.map(\.timestampMillis), [1_700_000_000_001, 1_700_000_000_002, 1_700_000_000_003])
    }

    /// A truncated tail costs the incomplete frame, not the file — Android's reader behaves the
    /// same way, and a crash-truncated archive is the normal case for this SDK.
    func testTruncatedTailKeepsTheCompleteFrames() throws {
        let data = try Data(contentsOf: Self.fixtureURL(Self.androidFixtureName))
        let truncated = data.prefix(data.count - 7)
        let detailed = try LogArchiveReader.readDetailed(data: Data(truncated), privateKey: privateKey)
        XCTAssertEqual(detailed.records.map(\.seq), [0, 1], "frame 0 survives, frame 1 is cut off")
        XCTAssertGreaterThan(detailed.diagnostics.truncatedTailBytes, 0)
    }

    /// One tampered frame is skipped; the rest of the file still decodes.
    func testSingleTamperedFrameIsSkippedAndTheRestSurvives() throws {
        var data = try Data(contentsOf: Self.fixtureURL(Self.androidFixtureName))
        data[data.count - 1] ^= 0xFF
        let detailed = try LogArchiveReader.readDetailed(data: data, privateKey: privateKey)
        XCTAssertEqual(detailed.diagnostics.authenticationFailures, 1)
        XCTAssertEqual(detailed.records.map(\.seq), [0, 1], "frame 0 is untouched")
    }

    /// A wrong private key is reported as such, not as corruption.
    func testWrongPrivateKeyIsReportedAsAKeyMismatch() throws {
        let data = try Data(contentsOf: Self.fixtureURL(Self.androidFixtureName))
        let other = P256.KeyAgreement.PrivateKey()
        XCTAssertThrowsError(try LogArchiveReader.read(data: data, privateKey: other)) { error in
            guard case LogFormatError.keyIDMismatch = error else {
                return XCTFail("expected keyIDMismatch, got \(error)")
            }
        }
    }

    // MARK: - Direction B: iOS writes it, Android reads it

    /// The committed iOS archive must still be exactly what this writer produces. `LOGKIT_GOLDEN_WRITE=1`
    /// rewrites it instead — the only supported way to move the golden vector.
    func testIosWriterReproducesCommittedFixture() throws {
        let produced = try writeGoldenArchive()
        let url = Self.fixtureURL(Self.iosFixtureName)

        if Self.shouldWriteFixture || !FileManager.default.fileExists(atPath: url.path) {
            try produced.write(to: url)
            return
        }
        XCTAssertEqual(
            produced,
            try Data(contentsOf: url),
            "the writer changed but \(Self.iosFixtureName) was not regenerated — run " +
                "LOGKIT_GOLDEN_WRITE=1 swift test --filter LogFormatGoldenVectorTests"
        )
    }

    /// Whatever the fixture contains, this module must be able to read its own output.
    func testIosWrittenFixtureDecodesBack() throws {
        let data = try Data(contentsOf: Self.fixtureURL(Self.iosFixtureName))
        let detailed = try LogArchiveReader.readDetailed(data: data, privateKey: privateKey)
        XCTAssertEqual(detailed.records.map(\.seq), [0, 1, 2])
        XCTAssertEqual(detailed.diagnostics.frames, 2)
        XCTAssertEqual(detailed.header.processTag, "golden")
        XCTAssertEqual(detailed.header.metadata["producer"], "ios")
    }

    /// The public pipeline (queue → single writer → rotate) must produce `LKF1` too, not just the
    /// `LogStore` path the fixture uses.
    func testPublicPipelineProducesReadableLkf1() throws {
        let generated = LogKeyPair.generate()
        let kit = LogKit()
        XCTAssertTrue(kit.install(
            directory: workDirectory,
            config: LogKitConfig(
                recipientPublicKeyBase64: generated.publicKeyBase64SPKI,
                recipientKeyID: generated.keyID,
                metadata: ["app": "pipeline"]
            )
        ))
        kit.info("through the queue", tag: "pipe")
        kit.error("and the writer", tag: "pipe")
        XCTAssertTrue(kit.flushBlocking(timeout: 5))

        let urls = kit.archiveURLs()
        XCTAssertEqual(urls.count, 1)
        let name = urls[0].lastPathComponent
        XCTAssertTrue(name.hasPrefix("logkit-000000000000-"), "unexpected file name \(name)")
        XCTAssertTrue(name.hasSuffix(".logkit"))
        XCTAssertNotNil(LogDirectory.parse(name))
        XCTAssertEqual(LogDirectory.parse(name)?.sequence, 0)

        let header = try LogArchiveReader.header(url: urls[0])
        XCTAssertEqual(header.keyID, generated.keyID)
        XCTAssertEqual(header.metadata["app"], "pipeline")
        XCTAssertEqual(header.formatVersion, LogFormat.formatVersion)

        let records = try LogArchiveReader.read(url: urls[0], privateKey: generated.privateKey)
        XCTAssertEqual(records.map(\.message), ["through the queue", "and the writer"])
        XCTAssertEqual(records.map(\.level), [.info, .error])

        // `seq` is the format's total order: strictly increasing, no gaps.
        let detailed = try LogArchiveReader.readDetailed(url: urls[0], privateKey: generated.privateKey)
        XCTAssertEqual(detailed.records.map(\.seq), [0, 1])
    }

    // MARK: - Fixture writing

    private static var shouldWriteFixture: Bool {
        ProcessInfo.processInfo.environment["LOGKIT_GOLDEN_WRITE"] == "1"
    }

    private static func readFixture(_ name: String) throws -> String {
        try String(contentsOf: fixtureURL(name), encoding: .utf8)
    }

    private static func fixtureURL(_ name: String) -> URL {
        fixturesDirectory.appendingPathComponent(name)
    }

    /// Runs the real write path over the golden records with every nondeterministic input injected.
    private func writeGoldenArchive() throws -> Data {
        let random = DeterministicRandom()
        let seams = LogWriterSeams(
            random: random.source,
            wallMillis: { 1_700_000_000_000 },
            elapsedNanos: { 1_000_000_000 },
            threadID: { 0 },
            threadName: { "main" },
            pid: 4242,
            processTag: "golden"
        )
        let config = LogKitConfig(
            recipientPublicKeyBase64: publicKeyBase64,
            recipientKeyID: Self.expectedKeyID,
            metadata: ["app": "logkit-golden", "producer": "ios", "spec": "lkf1-v1"]
        )
        let store = try LogStore(directory: workDirectory, config: config, seams: seams)
        store.append([
            LogRecord(
                seq: 0,
                level: .debug,
                tag: "golden",
                message: "hello from LKF1",
                threadID: 1,
                threadName: "main",
                timestampMillis: 1_700_000_000_001,
                elapsedNanos: 1_000
            ),
            LogRecord(
                seq: 1,
                level: .warning,
                tag: "checkout",
                message: "unicode ✓ 中文 émoji 🚀",
                threadID: 17,
                threadName: "worker-1",
                timestampMillis: 1_700_000_000_002,
                elapsedNanos: 2_000
            ),
        ])
        // A second append is a second frame — `frameIndex`/nonce sequencing is part of the format.
        store.append([
            LogRecord(
                seq: 2,
                level: .error,
                tag: "",
                message: "",
                threadID: 256,
                threadName: "",
                timestampMillis: 1_700_000_000_003,
                elapsedNanos: 3_000
            ),
        ])
        store.flush()
        store.closeCurrentFile()

        let files = LogDirectory.existingFiles(in: workDirectory)
        guard files.count == 1 else {
            throw LogFormatError.truncated
        }
        return try Data(contentsOf: files[0].url)
    }
}

/// A fixed LCG: the same archive bytes on every run, on every machine.
/// Same shape as `LogKitTestSupport.FixedRandom`: the `LogRandom` source is `@Sendable` and the
/// writer may call it from more than one thread, so the shared LCG gets a real lock rather than
/// only a conformance.
private final class DeterministicRandom: @unchecked Sendable {
    private let lock = NSLock()
    private var state: UInt64 = 0x4C4B_465F_31

    private func nextByte() -> UInt8 {
        lock.lock()
        defer { lock.unlock() }
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return UInt8(truncatingIfNeeded: state >> 33)
    }

    var source: LogRandom {
        LogRandom { count in
            Data((0..<max(0, count)).map { _ in self.nextByte() })
        }
    }
}

private extension Data {
    init(hex: String) throws {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count % 2 == 0 else { throw LogFormatError.corruptRecord }
        var bytes = [UInt8]()
        bytes.reserveCapacity(cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { throw LogFormatError.corruptRecord }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }
}
