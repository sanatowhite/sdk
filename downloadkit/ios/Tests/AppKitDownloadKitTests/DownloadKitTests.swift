import XCTest
@testable import AppKitDownloadKit

final class DownloadRequestTests: XCTestCase {
    private let url = URL(string: "https://example.com/file.bin")!

    func testTaskIDIsStableForAnEquivalentRequest() {
        // Stability is what makes "enqueue again after a relaunch resumes" possible; a random id
        // would start a duplicate transfer every time.
        XCTAssertEqual(
            DownloadRequest(url: url, fileName: "file.bin").taskID,
            DownloadRequest(url: url, fileName: "file.bin", headers: ["X": "1"], priority: 9).taskID
        )
    }

    func testTaskIDDiffersPerURLAndFileName() {
        XCTAssertNotEqual(
            DownloadRequest(url: url, fileName: "a.bin").taskID,
            DownloadRequest(url: url, fileName: "b.bin").taskID
        )
        XCTAssertNotEqual(
            DownloadRequest(url: url, fileName: "a.bin").taskID,
            DownloadRequest(url: URL(string: "https://example.com/other.bin")!, fileName: "a.bin").taskID
        )
    }
}

final class DownloadSummaryTests: XCTestCase {
    private func task(_ id: String, _ state: DownloadState) -> DownloadTask {
        DownloadTask(
            id: id,
            request: DownloadRequest(url: URL(string: "https://example.com/\(id)")!, fileName: id),
            state: state
        )
    }

    func testSummaryCountsActiveAndResumable() {
        let tasks = [
            task("a", .running(bytesDownloaded: 50, totalBytes: 100)),
            task("b", .paused(bytesDownloaded: 10, totalBytes: 100)),
            task("c", .queued),
        ]
        let summary = DownloadSummary.make(from: tasks)
        XCTAssertEqual(summary.activeCount, 1)
        XCTAssertEqual(summary.queuedCount, 1)
        XCTAssertEqual(summary.totalCount, 3)
        XCTAssertTrue(summary.canPause)
        XCTAssertTrue(summary.canResume)
        // Byte-weighted over **running** tasks only (Android `DownloadService.summarize`): the
        // paused and queued rows contribute nothing, so 50/100 is exactly 50 — the old code
        // averaged the three known ratios and said 30, which no user can reconcile with a bar
        // that only moves while something is transferring.
        XCTAssertEqual(summary.overallPercent, 50)
    }

    func testUnknownTotalsReportMinusOne() {
        let summary = DownloadSummary.make(from: [task("a", .queued)])
        XCTAssertEqual(summary.overallPercent, -1)
        XCTAssertFalse(summary.canPause)
        XCTAssertFalse(summary.canResume)
    }

    func testProgressEquationNeverDividesByZero() {
        XCTAssertNil(DownloadState.running(bytesDownloaded: 5, totalBytes: -1).progress)
        XCTAssertEqual(DownloadState.running(bytesDownloaded: 5, totalBytes: 10).progress, 0.5)
        XCTAssertEqual(DownloadState.completed(fileURL: URL(fileURLWithPath: "/tmp/x"), totalBytes: 10).progress, 1)
    }
}

final class FileChecksumTests: XCTestCase {
    func testKnownSHA256Vector() throws {
        // "abc" — the standard test vector, so a regression in the streaming implementation is
        // caught against an external value rather than against itself.
        let data = Data("abc".utf8)
        let expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        XCTAssertEqual(FileChecksum.sha256Hex(of: data), expected)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-download-sha-\(UUID().uuidString)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(try FileChecksum.sha256Hex(of: url), expected)
    }

    func testChecksumErrorCarriesExpectedAndActual() {
        let error = DownloadError.checksumMismatch(expected: "abc", actual: "def")
        XCTAssertTrue(error.localizedDescription.contains("abc"))
        XCTAssertTrue(error.localizedDescription.contains("def"))
    }
}

final class DownloadRetryPolicyTests: XCTestCase {
    func testBackoffGrowsExponentiallyFromTheFirstRetry() {
        let policy = DownloadRetryPolicy(maxAttempts: 3, baseDelaySeconds: 0.5)
        XCTAssertEqual(policy.delaySeconds(attempt: 1), 0.5)
        XCTAssertEqual(policy.delaySeconds(attempt: 2), 1.0)
    }

    func testMaxAttemptsIsAtLeastOne() {
        XCTAssertEqual(DownloadRetryPolicy(maxAttempts: 0).maxAttempts, 1)
    }
}

final class DownloaderStateTests: XCTestCase {
    func testEnqueueDerivesResumeStateFromAnExistingPartFile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-download-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let request = DownloadRequest(
            url: URL(string: "https://example.com/big.bin")!,
            fileName: "big.bin"
        )
        // A previous launch's partial file is what "resume" means — the task must report it before
        // any transfer starts.
        try Data(repeating: 7, count: 32).write(to: directory.appendingPathComponent("big.bin.part"))

        let downloader = Downloader(
            config: DownloadConfig(downloadDirectory: directory),
            notifier: RecordingDownloadNotifier()
        )
        let task = await downloader.enqueue(request)
        guard case let .paused(bytes, _) = task.state else {
            return XCTFail("expected .paused, got \(task.state)")
        }
        XCTAssertEqual(bytes, 32)

        // Enqueueing the same request again must not create a second task.
        let again = await downloader.enqueue(request)
        XCTAssertEqual(again.id, task.id)
        let all = await downloader.allTasks
        XCTAssertEqual(all.count, 1)
    }
}
