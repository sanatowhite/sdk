import XCTest
@testable import AppKitLogKit

/// Invariant: the zip a support engineer is asked to send back contains **sealed, complete** archives
/// and a manifest whose byte counts are true.
///
/// Two failure modes matter. A file that is still being appended to when it is packed produces a tail
/// that is truncated mid-frame at the reader's side (recoverable, but it makes the export unreliable
/// evidence). A manifest that disagrees with the archive makes every later "this file is how big?"
/// question unanswerable.
final class LogExportTests: LogKitTestCase {
    private func destination(_ name: String = "export") -> URL {
        directory.deletingLastPathComponent()
            .appendingPathComponent("logkit-\(name)-\(UUID().uuidString).zip")
    }

    /// Every `.logkit` plus `manifest.txt`, byte-for-byte, and the manifest adds up.
    func testExportPacksEveryArchivePlusATruthfulManifest() throws {
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig {
            $0.maxFileBytes = 2 * 1024
            $0.totalBudgetBytes = 256 * 1024
            $0.maxFileCount = 32
        }))
        for index in 0..<200 {
            kit.info("export-\(index)-\(String(repeating: "e", count: 40))", tag: "export")
        }
        XCTAssertTrue(kit.flushBlocking(timeout: 20))
        let archives = kit.archiveURLs()
        XCTAssertGreaterThan(archives.count, 1, "the export must be exercised with several files")

        let zipURL = destination()
        defer { try? FileManager.default.removeItem(at: zipURL) }
        XCTAssertTrue(kit.export(to: zipURL))

        let entries = try readZip(Data(contentsOf: zipURL))
        XCTAssertEqual(entries.map(\.name), archives.map(\.lastPathComponent) + ["manifest.txt"])
        XCTAssertTrue(entries.allSatisfy { $0.method == 0 }, "entries are stored, not deflated")

        for (entry, url) in zip(entries, archives) {
            XCTAssertEqual(entry.contents, try Data(contentsOf: url), "\(entry.name) was altered in transit")
        }

        let manifest = String(decoding: try XCTUnwrap(entries.last?.contents), as: UTF8.self)
        XCTAssertTrue(manifest.hasPrefix("logkit export manifest\n"))
        XCTAssertTrue(manifest.contains("fileCount=\(archives.count)\n"))
        for url in archives {
            let size = try Data(contentsOf: url).count
            XCTAssertTrue(
                manifest.contains("file=\(url.lastPathComponent) bytes=\(size)\n"),
                "the manifest must state the real size of \(url.lastPathComponent)"
            )
        }

        // Every exported `.logkit` still decrypts from the zip's own bytes — no filesystem involved.
        for entry in entries where entry.name.hasSuffix(".logkit") {
            XCTAssertNoThrow(try LogArchiveReader.read(data: entry.contents, privateKey: generated.privateKey))
        }
        let allMessages = try entries
            .filter { $0.name.hasSuffix(".logkit") }
            .flatMap { try LogArchiveReader.read(data: $0.contents, privateKey: generated.privateKey) }
            .map(\.message)
        XCTAssertEqual(allMessages.count, 200)
        XCTAssertEqual(allMessages, (0..<200).map { "export-\($0)-\(String(repeating: "e", count: 40))" })
    }

    /// The active file is closed before packing, so nothing in the archive is still growing and the next
    /// log line starts a new file.
    func testExportSealsTheActiveFileBeforePacking() throws {
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig { $0.totalBudgetBytes = 256 * 1024 }))
        kit.info("before export", tag: "seal")
        XCTAssertTrue(kit.flushBlocking(timeout: 10))
        let firstArchive = try XCTUnwrap(kit.archiveURLs().first)
        let sealedBytes = try Data(contentsOf: firstArchive)

        let zipURL = destination("sealed")
        defer { try? FileManager.default.removeItem(at: zipURL) }
        XCTAssertTrue(kit.export(to: zipURL))

        // Logging afterwards must not touch the exported file.
        kit.info("after export", tag: "seal")
        XCTAssertTrue(kit.flushBlocking(timeout: 10))
        XCTAssertEqual(
            try Data(contentsOf: firstArchive),
            sealedBytes,
            "the active file kept growing after being exported"
        )

        let archives = kit.archiveURLs()
        XCTAssertEqual(archives.count, 2, "export closes the active file, so the next write opens a new one")
        let entries = try readZip(Data(contentsOf: zipURL))
        XCTAssertEqual(entries.map(\.name), [firstArchive.lastPathComponent, "manifest.txt"])
        XCTAssertEqual(entries[0].contents, sealedBytes, "the packed copy must be the file as it was sealed")

        // The sealed archive holds exactly the pre-export line; the new one holds the post-export line.
        XCTAssertEqual(
            try LogArchiveReader.read(url: firstArchive, privateKey: generated.privateKey).map(\.message),
            ["before export"]
        )
        let second = try XCTUnwrap(archives.first { $0 != firstArchive })
        XCTAssertEqual(
            try LogArchiveReader.read(url: second, privateKey: generated.privateKey).map(\.message),
            ["after export"]
        )
    }

    /// An empty directory exports as a zip holding only `manifest.txt` with `fileCount=0` — the same
    /// thing Android's `LogExporter` produces for an empty directory, so one runbook covers both.
    func testExportingAnEmptyDirectoryMatchesAndroid() throws {
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig()))
        kit.info("purged away", tag: "empty")
        XCTAssertTrue(kit.flushBlocking(timeout: 10))
        XCTAssertEqual(kit.purge(), 1)
        XCTAssertTrue(kit.archiveURLs().isEmpty)

        let zipURL = destination("empty")
        defer { try? FileManager.default.removeItem(at: zipURL) }
        XCTAssertTrue(kit.export(to: zipURL), "exporting nothing is a success, not a failure")

        let entries = try readZip(Data(contentsOf: zipURL))
        XCTAssertEqual(entries.map(\.name), ["manifest.txt"])
        XCTAssertEqual(
            String(decoding: try XCTUnwrap(entries.first?.contents), as: UTF8.self),
            "logkit export manifest\nfileCount=0\n",
            "Android's LogExporter writes exactly this for an empty directory"
        )
    }

    /// Exporting to an unwritable destination fails **without leaving a half-written zip** behind: a
    /// truncated zip is worse than no zip, because it looks like evidence.
    func testAnUnwritableDestinationLeavesNothingBehind() throws {
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig()))
        kit.info("packed", tag: "unwritable")
        XCTAssertTrue(kit.flushBlocking(timeout: 10))

        // A regular file where the destination's *directory* would have to be.
        let blocker = directory.appendingPathComponent("not-a-directory")
        let blockerBytes = Data("blocker".utf8)
        try blockerBytes.write(to: blocker)
        let zipURL = blocker.appendingPathComponent("export.zip")

        XCTAssertFalse(kit.export(to: zipURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: zipURL.path), "a partial zip must be deleted")
        XCTAssertEqual(try Data(contentsOf: blocker), blockerBytes, "the export must not clobber what is in the way")
    }

    /// Exporting twice replaces the destination instead of appending to it.
    func testRepeatedExportOverwritesTheDestination() throws {
        let kit = LogKit(seams: makeSeams())
        XCTAssertTrue(kit.install(directory: directory, config: makeConfig { $0.totalBudgetBytes = 256 * 1024 }))
        kit.info("first", tag: "twice")
        XCTAssertTrue(kit.flushBlocking(timeout: 10))

        let zipURL = destination("twice")
        defer { try? FileManager.default.removeItem(at: zipURL) }
        XCTAssertTrue(kit.export(to: zipURL))
        let firstEntries = try readZip(Data(contentsOf: zipURL))

        kit.info("second", tag: "twice")
        XCTAssertTrue(kit.flushBlocking(timeout: 10))
        XCTAssertTrue(kit.export(to: zipURL))
        let secondEntries = try readZip(Data(contentsOf: zipURL))

        XCTAssertEqual(firstEntries.count, 2, "one archive + the manifest")
        XCTAssertEqual(secondEntries.count, 3, "the second export sees both archives + the manifest")
        XCTAssertEqual(secondEntries.last?.name, "manifest.txt")
        XCTAssertTrue(
            String(decoding: try XCTUnwrap(secondEntries.last?.contents), as: UTF8.self).contains("fileCount=2\n")
        )
    }

    /// `manifestExtra` is the seam that lets a host append context (app version, user id) to the
    /// manifest; it lands after the file list, before the entry is packed.
    func testManifestExtraIsAppendedAfterTheFileList() throws {
        let store = try LogStore(directory: directory, config: makeConfig(), seams: makeSeams())
        store.append([record(0, message: "with extra")])
        store.flush()
        store.closeCurrentFile()

        let zipURL = destination("extra")
        defer { try? FileManager.default.removeItem(at: zipURL) }
        XCTAssertTrue(LogExportArchive.export(
            directory: directory,
            destination: zipURL,
            manifestExtra: "app=1.2.3(45)"
        ))

        let entries = try readZip(Data(contentsOf: zipURL))
        let manifest = String(decoding: try XCTUnwrap(entries.last?.contents), as: UTF8.self)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(manifest.hasPrefix("logkit export manifest\nfileCount=1\nfile=logkit-"), manifest)
        XCTAssertTrue(manifest.hasSuffix("\napp=1.2.3(45)\n"), manifest)
    }
}
