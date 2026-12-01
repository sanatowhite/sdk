import CryptoKit
import XCTest
@testable import AppKitLogKit

final class LogKitTests: XCTestCase {
    private var directory: URL!
    private var privateKey: P256.KeyAgreement.PrivateKey!
    private var config: LogKitConfig!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-logkit-\(UUID().uuidString)", isDirectory: true)
        // A fresh keypair per test: the built-in template key's private half is deliberately not in
        // the repository, so a default-configured archive cannot be read back. That is the point.
        let generated = LogKeyPair.generate()
        privateKey = generated.privateKey
        config = LogKitConfig(
            recipientPublicKeyBase64: generated.publicKeyBase64SPKI,
            recipientKeyID: generated.keyID
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    /// The module's core promise: what is written is encrypted on disk and readable back only with
    /// the private key.
    func testEncryptedWriteThenDecryptRoundTrip() throws {
        let kit = LogKit()
        XCTAssertTrue(kit.install(directory: directory, config: config))
        XCTAssertFalse(kit.install(directory: directory, config: config), "install must be idempotent")
        XCTAssertTrue(kit.isInstalled)

        kit.debug("first", tag: "roundtrip")
        kit.info("second", tag: "roundtrip")
        kit.error("third", tag: "roundtrip")
        XCTAssertTrue(kit.flushBlocking(timeout: 5))

        let files = kit.archiveURLs()
        XCTAssertEqual(files.count, 1)

        let records = try LogArchiveReader.read(url: files[0], privateKey: privateKey)
        XCTAssertEqual(records.map(\.message), ["first", "second", "third"])
        XCTAssertEqual(records.map(\.level), [.debug, .info, .error])
        XCTAssertEqual(Set(records.map(\.tag)), ["roundtrip"])
    }

    func testArchiveIsActuallyEncryptedOnDisk() throws {
        let kit = LogKit()
        XCTAssertTrue(kit.install(directory: directory, config: config))
        kit.info("super-secret-marker", tag: "secret")
        XCTAssertTrue(kit.flushBlocking(timeout: 5))

        let url = try XCTUnwrap(kit.archiveURLs().first)
        let raw = try Data(contentsOf: url)
        XCTAssertNil(
            raw.range(of: Data("super-secret-marker".utf8)),
            "plaintext must never appear in the archive"
        )
    }

    func testWrongPrivateKeyIsRejected() throws {
        let kit = LogKit()
        XCTAssertTrue(kit.install(directory: directory, config: config))
        kit.info("hello", tag: "t")
        XCTAssertTrue(kit.flushBlocking(timeout: 5))

        let otherKey = P256.KeyAgreement.PrivateKey()
        let url = try XCTUnwrap(kit.archiveURLs().first)
        XCTAssertThrowsError(try LogArchiveReader.read(url: url, privateKey: otherKey)) { error in
            guard case LogFormatError.keyIDMismatch = error as? LogFormatError ?? .badMagic else {
                return XCTFail("expected keyIDMismatch, got \(error)")
            }
        }
    }

    func testHeaderIsReadableWithoutThePrivateKey() throws {
        let kit = LogKit()
        var configured = config!
        configured.metadata = ["app": "tests", "build": "7"]
        XCTAssertTrue(kit.install(directory: directory, config: configured))
        kit.info("x", tag: "t")
        XCTAssertTrue(kit.flushBlocking(timeout: 5))

        let url = try XCTUnwrap(kit.archiveURLs().first)
        let header = try LogArchiveReader.header(url: url)
        XCTAssertEqual(header.metadata["app"], "tests")
        XCTAssertEqual(header.keyID, config.recipientKeyID)
        XCTAssertEqual(header.formatVersion, 1)
    }

    /// Ordering under concurrency: one writer's records must never be reordered relative to each
    /// other, and no record may be lost.
    func testConcurrentWritersKeepPerWriterOrder() throws {
        let kit = LogKit()
        XCTAssertTrue(kit.install(directory: directory, config: config))

        let writers = 8
        let perWriter = 40
        DispatchQueue.concurrentPerform(iterations: writers) { writer in
            for index in 0..<perWriter {
                kit.info("\(index)", tag: "w\(writer)")
            }
        }
        XCTAssertTrue(kit.flushBlocking(timeout: 10))

        var collected: [String: [Int]] = [:]
        for url in kit.archiveURLs().sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            for record in try LogArchiveReader.read(url: url, privateKey: privateKey) {
                collected[record.tag, default: []].append(Int(record.message) ?? -1)
            }
        }

        XCTAssertEqual(collected.count, writers)
        for writer in 0..<writers {
            let messages = try XCTUnwrap(collected["w\(writer)"])
            XCTAssertEqual(messages.count, perWriter, "writer \(writer) lost records")
            XCTAssertEqual(messages, Array(0..<perWriter), "writer \(writer) records were reordered")
        }
    }

    func testRotationAndOldestFirstEviction() throws {
        var rotated = config!
        rotated.maxFileBytes = 1_024
        rotated.maxFileCount = 3
        rotated.totalBudgetBytes = 1_024 * 3

        let kit = LogKit()
        XCTAssertTrue(kit.install(directory: directory, config: rotated))
        for index in 0..<400 {
            kit.info("padding-\(index)-\(String(repeating: "x", count: 60))", tag: "rotate")
        }
        XCTAssertTrue(kit.flushBlocking(timeout: 10))

        let stats = kit.stats()
        XCTAssertGreaterThan(stats.files.count, 1, "small maxFileBytes must produce several files")
        XCTAssertLessThanOrEqual(stats.files.count, 3, "maxFileCount must bound the file count")
        XCTAssertGreaterThan(stats.evictedFiles, 0)
        XCTAssertLessThanOrEqual(stats.totalBytes, rotated.totalBudgetBytes)
        XCTAssertTrue(stats.persistenceHealthy)
    }

    func testLoggingBeforeInstallIsSilentNoOp() {
        let kit = LogKit()
        XCTAssertFalse(kit.isInstalled)
        kit.error("dropped", tag: "t")
        XCTAssertTrue(kit.flushBlocking(timeout: 1), "flush before install is vacuously true")
        XCTAssertTrue(kit.archiveURLs().isEmpty)
    }

    func testMinimumLevelFiltersBelowThreshold() throws {
        var filtered = config!
        filtered.minLevel = .warning
        let kit = LogKit()
        XCTAssertTrue(kit.install(directory: directory, config: filtered))
        kit.debug("dropped", tag: "t")
        kit.warning("kept", tag: "t")
        XCTAssertTrue(kit.flushBlocking(timeout: 5))

        let url = try XCTUnwrap(kit.archiveURLs().first)
        let records = try LogArchiveReader.read(url: url, privateKey: privateKey)
        XCTAssertEqual(records.map(\.message), ["kept"])
    }

    func testFatalFlushesImmediately() throws {
        let kit = LogKit()
        XCTAssertTrue(kit.install(directory: directory, config: config))
        XCTAssertTrue(kit.fatal(tag: "crash", message: "boom", error: TestCrash()))

        let url = try XCTUnwrap(kit.archiveURLs().first)
        let records = try LogArchiveReader.read(url: url, privateKey: privateKey)
        XCTAssertEqual(records.count, 1)
        XCTAssertTrue(records[0].message.contains("boom"))
        XCTAssertTrue(records[0].message.contains("TestCrash"))
    }

    func testLongMessageIsTruncatedNotDropped() throws {
        var small = config!
        small.maxMessageBytes = 200
        let kit = LogKit()
        XCTAssertTrue(kit.install(directory: directory, config: small))
        kit.info(String(repeating: "é", count: 400), tag: "t")
        XCTAssertTrue(kit.flushBlocking(timeout: 5))

        let url = try XCTUnwrap(kit.archiveURLs().first)
        let records = try LogArchiveReader.read(url: url, privateKey: privateKey)
        XCTAssertEqual(records.count, 1)
        XCTAssertLessThanOrEqual(records[0].message.utf8.count, small.maxMessageBytes + 16)
        XCTAssertTrue(records[0].message.hasSuffix("…[truncated]"))
    }

    func testPurgeRemovesEveryArchive() throws {
        let kit = LogKit()
        XCTAssertTrue(kit.install(directory: directory, config: config))
        kit.info("x", tag: "t")
        XCTAssertTrue(kit.flushBlocking(timeout: 5))
        XCTAssertEqual(kit.archiveURLs().count, 1)

        XCTAssertEqual(kit.purge(), 1)
        XCTAssertTrue(kit.archiveURLs().isEmpty)
    }

    func testInstallFailsGracefullyOnAnUnusableDirectory() {
        let kit = LogKit()
        var bad = config!
        // A file where the directory should be: creating the directory then fails.
        let blockingFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-logkit-blocker-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: blockingFile.path, contents: Data("x".utf8))
        defer { try? FileManager.default.removeItem(at: blockingFile) }
        bad.minLevel = .debug

        XCTAssertFalse(kit.install(directory: blockingFile, config: bad))
        XCTAssertFalse(kit.isInstalled)
        kit.info("ignored", tag: "t")
    }

    private struct TestCrash: Error {}
}
