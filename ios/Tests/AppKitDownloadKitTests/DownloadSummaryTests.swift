import XCTest

@testable import AppKitDownloadKit

/// `overallPercent` is user-visible on both platforms, so it follows Android's
/// `DownloadService.summarize` formula exactly. These tests pin the three properties that make the
/// two halves agree: running-only, all-totals-known, and byte-weighted (not a mean of ratios).
final class DownloadSummaryPercentTests: XCTestCase {
    private func task(_ id: String, _ state: DownloadState) -> DownloadTask {
        DownloadTask(
            id: id,
            request: DownloadRequest(url: URL(string: "https://example.com/\(id)")!, fileName: "\(id).bin"),
            state: state
        )
    }

    func testPercentIsByteWeightedNotAMeanOfRatios() {
        // 100 MB done of 1 GB is 9.9%; 10 MB done of 10 MB is 100%. The mean of the two ratios is
        // ~55%, the byte-weighted truth is ~10%. Android reports the latter.
        let tasks = [
            task("big", .running(bytesDownloaded: 100_000_000, totalBytes: 1_000_000_000)),
            task("small", .running(bytesDownloaded: 10_000_000, totalBytes: 10_000_000)),
        ]
        let summary = DownloadSummary.make(from: tasks)
        XCTAssertEqual(summary.overallPercent, 10)
    }

    func testUnknownTotalOnAnyRunningTaskMakesThePercentUnknown() {
        let tasks = [
            task("known", .running(bytesDownloaded: 5, totalBytes: 10)),
            // No `Content-Length`/`Content-Range` seen yet.
            task("unknown", .running(bytesDownloaded: 5, totalBytes: 0)),
        ]
        XCTAssertEqual(DownloadSummary.make(from: tasks).overallPercent, -1)
    }

    func testQueuedAndPausedTasksDoNotContributeProgress() {
        let tasks = [
            task("queued", .queued),
            task("paused", .paused(bytesDownloaded: 5, totalBytes: 10)),
        ]
        let summary = DownloadSummary.make(from: tasks)
        XCTAssertEqual(summary.overallPercent, -1, "nothing is transferring, so there is no bar to fill")
        XCTAssertEqual(summary.activeCount, 0)
        XCTAssertEqual(summary.queuedCount, 1)
        XCTAssertFalse(summary.canPause)
        XCTAssertTrue(summary.canResume)
        XCTAssertEqual(summary.totalCount, 2)
    }

    func testCompletedTasksAreNotCountedAsActive() {
        let tasks = [
            task("done", .completed(fileURL: URL(fileURLWithPath: "/tmp/a.bin"), totalBytes: 10)),
            task("running", .running(bytesDownloaded: 5, totalBytes: 10)),
        ]
        let summary = DownloadSummary.make(from: tasks)
        XCTAssertEqual(summary.activeCount, 1)
        XCTAssertEqual(summary.overallPercent, 50)
        XCTAssertTrue(summary.canPause)
    }

    func testIntegerTruncationMatchesAndroid() {
        // Android does `(downloaded * 100) / total` on Longs, i.e. truncation, not rounding.
        let tasks = [task("a", .running(bytesDownloaded: 999, totalBytes: 1_000))]
        XCTAssertEqual(DownloadSummary.make(from: tasks).overallPercent, 99)
    }
}
