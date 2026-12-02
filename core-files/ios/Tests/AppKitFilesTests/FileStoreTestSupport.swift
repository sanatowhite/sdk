import AppKitCommon
import Foundation
import XCTest
@testable import AppKitFiles

/// Sentinel thrown by `expectFailure` after it has already reported the real assertion failure.
enum FileStoreTestError: Error {
    case expectedFailure
}

/// Shared setup for the `AppKitFiles` suites.
///
/// Every case gets its own temporary directory with two regions, because half of what this module
/// guarantees is about the boundary between them:
///
/// ```
/// <sandbox>/          ← `sandbox`. Nothing may ever be created here by the store itself.
/// <sandbox>/store/    ← `root`, the store's universe.
/// ```
///
/// Never a fixed `/tmp` path: two test runs in parallel would otherwise share (and delete) each
/// other's objects.
class FileStoreTestCase: XCTestCase {
    var sandbox: URL!
    var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-files-\(UUID().uuidString)", isDirectory: true)
        root = sandbox.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let sandbox {
            try? FileManager.default.removeItem(at: sandbox)
        }
        try super.tearDownWithError()
    }

    func makeStore(
        temporarySuffix: String = FileStoreConfig.defaultTemporarySuffix,
        fsyncOnWrite: Bool = false,
        maxObjectBytes: Int64? = nil
    ) -> FileStore {
        FileStore(
            config: FileStoreConfig(
                rootDirectory: root,
                temporarySuffix: temporarySuffix,
                fsyncOnWrite: fsyncOnWrite,
                maxObjectBytes: maxObjectBytes
            )
        )
    }

    // MARK: - Result helpers

    func unwrap<Success>(
        _ result: AppResult<Success>,
        _ message: @autoclosure () -> String = "expected success",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> Success {
        switch result {
        case let .success(value):
            return value
        case let .failure(error):
            XCTFail("\(message()): \(error)", file: file, line: line)
            throw error
        }
    }

    @discardableResult
    func failure<Success>(
        _ result: AppResult<Success>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> FileStoreError? {
        guard case let .failure(error) = result else {
            XCTFail("expected a failure, got success", file: file, line: line)
            return nil
        }
        guard let typed = error as? FileStoreError else {
            XCTFail("expected a FileStoreError, got \(type(of: error)): \(error)", file: file, line: line)
            return nil
        }
        return typed
    }

    /// Same as `failure`, but non-optional and throwing, so it can wrap an `await`ed call:
    /// `XCTUnwrap`'s argument is an autoclosure and cannot contain `await`.
    func expectFailure<Success>(
        _ result: AppResult<Success>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> FileStoreError {
        guard let typed = failure(result, file: file, line: line) else {
            throw FileStoreTestError.expectedFailure
        }
        return typed
    }

    /// `XCTAssertEqual` for a value that has to be `await`ed first.
    ///
    /// The `XCTAssert*` family takes its arguments as autoclosures, which cannot contain `await`, so
    /// `XCTAssertEqual(unwrap(await store.read(...)), x)` does not compile. This helper exists so the
    /// call sites read the same way without hoisting a temporary in every test.
    func assertValue<Success: Equatable>(
        _ result: AppResult<Success>,
        equals expected: Success,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        switch result {
        case let .success(value):
            XCTAssertEqual(value, expected, message(), file: file, line: line)
        case let .failure(error):
            XCTFail("expected \(expected) but got a failure: \(error) \(message())", file: file, line: line)
        }
    }

    /// Same reason as `assertValue`, for a bare `Bool` produced by an `await`ed call.
    func assertBool(
        _ value: Bool,
        _ expected: Bool,
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        XCTAssertEqual(value, expected, message(), file: file, line: line)
    }

    /// Key list of a `list()` result. Exists because `AppResult<[StoredObject]>.map(\.key)` is not a
    /// thing — `map` transforms the *result*, not each row.
    func assertKeys(
        _ result: AppResult<[StoredObject]>,
        equals expected: [String],
        _ message: @autoclosure () -> String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        switch result {
        case let .success(rows):
            XCTAssertEqual(rows.map(\.key), expected, message(), file: file, line: line)
        case let .failure(error):
            XCTFail("expected \(expected) but got a failure: \(error) \(message())", file: file, line: line)
        }
    }

    // MARK: - Filesystem helpers

    /// Every path under `url`, as paths relative to it, sorted. Used to prove "nothing was created
    /// outside the store root" without guessing which path a broken implementation would pick.
    func recursiveEntries(of url: URL) -> [String] {
        let rootComponents = url.standardizedFileURL.pathComponents
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else {
            return []
        }
        var entries: [String] = []
        while let child = enumerator.nextObject() as? URL {
            let components = child.standardizedFileURL.pathComponents
            guard components.count > rootComponents.count else { continue }
            entries.append(components.dropFirst(rootComponents.count).joined(separator: "/"))
        }
        return entries.sorted()
    }

    /// Directory contents of the store root (non-recursive), sorted.
    func rootContents() throws -> [String] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
    }

    /// Simulates a crashed writer: a temp file with the store's suffix that nothing is writing.
    @discardableResult
    func seedStaleTemporary(forKey key: String, store: FileStore) throws -> URL {
        let destination = try store.fileURL(forKey: key)
        let temporary = destination
            .deletingLastPathComponent()
            .appendingPathComponent("\(destination.lastPathComponent).\(UUID().uuidString)\(store.config.temporarySuffix)")
        try FileManager.default.createDirectory(
            at: temporary.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("half-written".utf8).write(to: temporary)
        return temporary
    }

    /// Writes the migration marker by hand (it is a plain integer file, not a stored object).
    func writeVersionMarker(_ version: String) throws {
        try Data(version.utf8).write(to: root.appendingPathComponent(".version"))
    }
}
