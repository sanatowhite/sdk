import Darwin
import Foundation
import XCTest
@testable import AppKitFiles

/// The store's contract: what is written comes back, replacement is all-or-nothing, and nothing a
/// failed call touches can be observed by a reader.
final class FileStoreTests: FileStoreTestCase {
    // MARK: - Round trip

    func testWriteThenReadRoundTrip() async throws {
        let store = makeStore()
        let payload = Data("hello, files".utf8)
        try unwrap(await store.write(payload, forKey: "nested/dir/greeting.txt"))

        let readBack = try unwrap(await store.read(key: "nested/dir/greeting.txt"))
        XCTAssertEqual(readBack, payload)
        let exists = await store.exists(key: "nested/dir/greeting.txt")
        XCTAssertTrue(exists)
    }

    func testOverwriteReplacesContentAndSize() async throws {
        let store = makeStore()
        try unwrap(await store.write(Data(repeating: 0x41, count: 9000), forKey: "blob.bin"))
        try unwrap(await store.write(Data(repeating: 0x42, count: 17), forKey: "blob.bin"))

        let readBack = try unwrap(await store.read(key: "blob.bin"))
        XCTAssertEqual(readBack, Data(repeating: 0x42, count: 17), "the shorter value must fully replace the longer one, not overwrite in place")
        let listed = try unwrap(await store.list())
        XCTAssertEqual(listed.map(\.sizeBytes), [17])
    }

    func testExistsIsFalseForMissingKeysAndIllegalKeys() async throws {
        let store = makeStore()
        try unwrap(await store.write(Data("x".utf8), forKey: "a/b"))
        let missing = await store.exists(key: "a/c")
        XCTAssertFalse(missing)
        let illegal = await store.exists(key: "../a/b")
        XCTAssertFalse(illegal)
    }

    // MARK: - Atomicity

    /// Structural precondition for atomicity: the temp file has to be in the *same* directory as the
    /// destination. A temp in NSTemporaryDirectory() can live on another volume, and `rename(2)`
    /// across volumes degrades into copy+delete — i.e. a reader can see half a file.
    func testTemporaryFileLivesNextToItsDestination() throws {
        let store = makeStore()
        let destination = try store.fileURL(forKey: "deep/nested/object.bin")
        let temporary = store.temporaryURL(for: destination)

        XCTAssertEqual(
            temporary.deletingLastPathComponent().standardizedFileURL,
            destination.deletingLastPathComponent().standardizedFileURL
        )
        XCTAssertTrue(temporary.lastPathComponent.hasSuffix(store.config.temporarySuffix))
        XCTAssertTrue(temporary.lastPathComponent.hasPrefix("object.bin."))
    }

    /// The decisive atomicity test: a file handle opened on the destination *before* the rewrite keeps
    /// showing the old bytes afterwards. That is only possible if the destination was replaced by a
    /// rename — an in-place truncate+write would show the new bytes (or a torn mixture) through the
    /// same handle.
    func testRewriteReplacesTheFileInsteadOfWritingIntoIt() async throws {
        let store = makeStore()
        let original = Data(repeating: 0x11, count: 64 * 1024)
        let replacement = Data(repeating: 0x22, count: 128 * 1024)
        try unwrap(await store.write(original, forKey: "object.bin"))

        let handle = try FileHandle(forReadingFrom: try store.fileURL(forKey: "object.bin"))
        defer { try? handle.close() }

        try unwrap(await store.write(replacement, forKey: "object.bin"))

        let throughOldHandle = try handle.readToEnd() ?? Data()
        XCTAssertEqual(throughOldHandle, original, "the pre-existing writer's view must still be the old file")
        await assertValue(await store.read(key: "object.bin"), equals: replacement)
        try assertNoTemporaryFilesLeft()
    }

    /// A reader polling during a large write must only ever observe the complete old value or the
    /// complete new one — never a prefix of either.
    func testConcurrentReadsNeverObserveAPartialWrite() async throws {
        let store = makeStore()
        let old = Data(repeating: 0x11, count: 2 * 1024 * 1024)
        let new = Data(repeating: 0x22, count: 3 * 1024 * 1024)
        try unwrap(await store.write(old, forKey: "big.bin"))

        let writer = Task { await store.write(new, forKey: "big.bin") }
        var observations = 0
        for _ in 0..<400 {
            if case let .success(bytes) = await store.read(key: "big.bin") {
                XCTAssertTrue(bytes == old || bytes == new, "observed a torn read of \(bytes.count) bytes")
                observations += 1
            }
            if writer.isCancelled { break }
        }
        let finalWrite = await writer.value
        XCTAssertTrue(finalWrite.isSuccess)
        XCTAssertGreaterThan(observations, 0)
        await assertValue(await store.read(key: "big.bin"), equals: new)
        try assertNoTemporaryFilesLeft()
    }

    /// A write that fails after the destination already holds a value must leave that value readable
    /// and report a failure — the "old data survives a failed save" promise.
    ///
    /// The failure is provoked the only way that needs no injection seam: deny write permission on the
    /// object's directory, so creating the temp file fails with EACCES while the existing file stays
    /// readable (r-x on the directory is enough to read through it).
    func testFailedWriteKeepsThePreviousValueAndLeavesNoTempFile() async throws {
        try XCTSkipIf(getuid() == 0, "permission bits do not stop root")

        let store = makeStore()
        let key = "dir/value.bin"
        let original = Data(repeating: 0x11, count: 4096)
        try unwrap(await store.write(original, forKey: key))

        let directory = root.appendingPathComponent("dir")
        let originalPermissions = (try FileManager.default
            .attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber) ?? NSNumber(value: 0o755)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o555)],
            ofItemAtPath: directory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: originalPermissions],
                ofItemAtPath: directory.path
            )
        }

        let result = await store.write(Data(repeating: 0x22, count: 4096), forKey: key)
        guard case let .failure(error) = result else {
            return XCTFail("a write into a read-only directory must fail")
        }
        guard let typed = error as? FileStoreError, case .io = typed else {
            return XCTFail("expected .io, got \(error)")
        }

        await assertValue(await store.read(key: key), equals: original, "the previous value must still be readable")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["value.bin"],
            "a failed write must not leave a temp file behind"
        )
    }

    // MARK: - Size limit

    func testOversizedObjectIsRejectedBeforeAnythingIsWritten() async throws {
        let store = makeStore(maxObjectBytes: 8)

        let result = await store.write(Data(repeating: 0x41, count: 9), forKey: "too-big.bin")
        guard case let .tooLarge(key, limit, actual) = try expectFailure(result) else {
            return XCTFail("expected .tooLarge")
        }
        XCTAssertEqual(key, "too-big.bin")
        XCTAssertEqual(limit, 8)
        XCTAssertEqual(actual, 9)

        await assertBool(await store.exists(key: "too-big.bin"), false)
        XCTAssertEqual(try rootContents(), [], "nothing at all may be created, not even a temp file")

        // The boundary itself is inclusive: the limit is a maximum, not a "less than".
        try unwrap(await store.write(Data(repeating: 0x41, count: 8), forKey: "exact.bin"))
        let exact = try unwrap(await store.read(key: "exact.bin"))
        XCTAssertEqual(exact.count, 8)
    }

    // MARK: - Delete

    func testDeleteIsIdempotentAndReadOfMissingKeyIsNotFound() async throws {
        let store = makeStore()
        try unwrap(await store.write(Data("x".utf8), forKey: "a/object"))

        try unwrap(await store.delete(key: "a/object"))
        try unwrap(await store.delete(key: "a/object"))
        await assertBool(await store.exists(key: "a/object"), false)

        guard case let .notFound(key) = try expectFailure(await store.read(key: "a/object")) else {
            return XCTFail("expected .notFound")
        }
        XCTAssertEqual(key, "a/object")
    }

    func testDeleteOfAnIllegalKeyIsRejected() async throws {
        let store = makeStore()
        guard case .invalidKey = try expectFailure(await store.delete(key: "../outside")) else {
            return XCTFail("expected .invalidKey")
        }
    }

    /// A key that names a *directory* is not an object: `exists`/`read` already say so, and `delete`
    /// must agree — silently removing the whole subtree under it would let a typo destroy unrelated
    /// objects.
    func testDeleteOfADirectoryKeyIsANoOpThatKeepsTheSubtree() async throws {
        let store = makeStore()
        try unwrap(await store.write(Data("keep".utf8), forKey: "dir/inner/object"))
        await assertBool(await store.exists(key: "dir/inner"), false)

        try unwrap(await store.delete(key: "dir/inner"))
        try unwrap(await store.delete(key: "dir"))

        await assertValue(await store.read(key: "dir/inner/object"), equals: Data("keep".utf8))
    }

    // MARK: - Path traversal

    /// Every rejected key must fail with `.invalidKey` **and** create nothing — not inside the store,
    /// not anywhere next to it. This is the test that turns "we validate keys" into "we cannot write
    /// outside the root".
    func testTraversalKeysAreRejectedAndCreateNothingOutsideTheRoot() async throws {
        let store = makeStore()
        let traversalKeys = [
            "../escape.txt",
            "/abs",
            "a/../../b",
            "a\\b",
            "",
        ]

        let sandboxBefore = recursiveEntries(of: sandbox)
        for key in traversalKeys {
            let write = await store.write(Data("hostile".utf8), forKey: key)
            guard case .invalidKey = try expectFailure(write) else {
                return XCTFail("write accepted the key \"\(key)\"")
            }
            guard case .invalidKey = try expectFailure(await store.read(key: key)) else {
                return XCTFail("read accepted the key \"\(key)\"")
            }
            guard case .invalidKey = try expectFailure(await store.delete(key: key)) else {
                return XCTFail("delete accepted the key \"\(key)\"")
            }
            guard case .invalidKey = try expectFailure(await store.move(from: key, to: "safe")) else {
                return XCTFail("move accepted the key \"\(key)\"")
            }
        }

        XCTAssertEqual(recursiveEntries(of: sandbox), sandboxBefore, "nothing may be created outside the store root")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.appendingPathComponent("escape.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.appendingPathComponent("b").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.appendingPathComponent("abs").path))
        XCTAssertEqual(try rootContents(), [], "nothing may be created inside the store either")
    }

    // MARK: - list

    func testListFiltersPrefixesSortsAndSkipsTemporariesAndMarker() async throws {
        let store = makeStore()
        try unwrap(await store.write(Data(repeating: 0x01, count: 11), forKey: "b/2"))
        try unwrap(await store.write(Data(repeating: 0x02, count: 22), forKey: "a/10"))
        try unwrap(await store.write(Data(repeating: 0x03, count: 33), forKey: "a/2"))
        try unwrap(await store.write(Data(repeating: 0x04, count: 44), forKey: "c"))
        // A crashed writer and the migration marker: neither is an object.
        try seedStaleTemporary(forKey: "a/2", store: store)
        try writeVersionMarker("1")

        let all = try unwrap(await store.list())
        XCTAssertEqual(all.map(\.key), ["a/10", "a/2", "b/2", "c"], "sorted by key, no temps, no .version")
        XCTAssertEqual(all.map(\.sizeBytes), [22, 33, 11, 44])
        XCTAssertTrue(all.allSatisfy { $0.modifiedAtMillis > 0 })

        let subtree = try unwrap(await store.list(prefix: "a/"))
        XCTAssertEqual(subtree.map(\.key), ["a/10", "a/2"])

        await assertKeys(await store.list(prefix: "b"), equals: ["b/2"])
        let unmatched = try unwrap(await store.list(prefix: "zzz"))
        XCTAssertEqual(unmatched.count, 0)
    }

    func testListOfAFreshStoreIsEmpty() async throws {
        let store = makeStore()
        let listed = try unwrap(await store.list())
        XCTAssertEqual(listed, [])
    }

    // MARK: - move

    func testMoveRenamesOverwritesAndReportsMissingSource() async throws {
        let store = makeStore()
        try unwrap(await store.write(Data("payload".utf8), forKey: "incoming/item"))
        try unwrap(await store.move(from: "incoming/item", to: "final/2026/item"))

        await assertBool(await store.exists(key: "incoming/item"), false)
        await assertValue(await store.read(key: "final/2026/item"), equals: Data("payload".utf8))

        // Moving onto an existing key replaces it, exactly like `write`.
        try unwrap(await store.write(Data("newer".utf8), forKey: "other"))
        try unwrap(await store.move(from: "other", to: "final/2026/item"))
        await assertValue(await store.read(key: "final/2026/item"), equals: Data("newer".utf8))

        guard case .notFound = try expectFailure(await store.move(from: "ghost", to: "somewhere")) else {
            return XCTFail("expected .notFound for a missing source")
        }
    }

    // MARK: - purgeStaleTemporaries

    func testPurgeRemovesTemporariesAndKeepsRealObjects() async throws {
        let store = makeStore()
        try unwrap(await store.write(Data("keep".utf8), forKey: "a/keep"))
        try unwrap(await store.write(Data("keep".utf8), forKey: "b/keep"))
        let first = try seedStaleTemporary(forKey: "a/keep", store: store)
        let second = try seedStaleTemporary(forKey: "b/keep", store: store)
        try writeVersionMarker("2")

        let removed = try unwrap(await store.purgeStaleTemporaries())
        XCTAssertEqual(removed, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))

        await assertKeys(await store.list(), equals: ["a/keep", "b/keep"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".version").path), "the marker is not a temp file")

        // Nothing left to sweep: the call is idempotent, not just "usually succeeds".
        await assertValue(await store.purgeStaleTemporaries(), equals: 0)
    }

    // MARK: - Unicode

    func testUnicodeKeysRoundTrip() async throws {
        let store = makeStore()
        let keys = ["笔记/2026-12-01.md", "🎙️/转录.json", "Ünïcödé/ß.txt"]
        for key in keys {
            try unwrap(await store.write(Data(key.utf8), forKey: key))
        }
        for key in keys {
            await assertValue(await store.read(key: key), equals: Data(key.utf8), "failed to round trip \(key)")
        }
        await assertKeys(await store.list(), equals: keys.sorted())

        try unwrap(await store.delete(key: "🎙️/转录.json"))
        await assertBool(await store.exists(key: "🎙️/转录.json"), false)
    }

    /// An over-long key must be refused by the policy, i.e. as `.invalidKey` — not as an opaque
    /// `POSIXError` from the filesystem. This is the case where "valid key by policy" and "valid
    /// filename" could drift apart.
    func testOverlongKeyIsRejectedByPolicyNotByTheFilesystem() async throws {
        let store = makeStore()
        let tooLong = String(repeating: "a", count: 300)
        guard case let .invalidKey(key, reason) = try expectFailure(await store.write(Data("x".utf8), forKey: tooLong)) else {
            return XCTFail("expected .invalidKey for an over-long key")
        }
        XCTAssertEqual(key, tooLong)
        XCTAssertTrue(reason.contains("255"), "the reason should name the limit, got: \(reason)")
        XCTAssertEqual(try rootContents(), [])

        // Multi-byte segments are limited in bytes, which is stricter than characters — and the
        // rejection still has to be `.invalidKey`.
        guard case .invalidKey = try expectFailure(
            await store.write(Data("x".utf8), forKey: String(repeating: "字", count: 86))
        ) else {
            return XCTFail("expected .invalidKey for a segment over 255 bytes")
        }
        try unwrap(await store.write(Data("x".utf8), forKey: String(repeating: "字", count: 85)))
    }

    // MARK: - Helpers

    private func assertNoTemporaryFilesLeft(file: StaticString = #filePath, line: UInt = #line) throws {
        let leftovers = recursiveEntries(of: root).filter { $0.hasSuffix(FileStoreConfig.defaultTemporarySuffix) }
        XCTAssertEqual(leftovers, [], "temp file(s) left behind", file: file, line: line)
    }
}
