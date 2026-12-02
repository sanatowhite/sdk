import XCTest

@testable import AppKitDownloadKit

/// `DownloadState.progress` must be readable in every resumable state, not just `.running` — a
/// paused download still has a bar to draw (the row stays in the list, greyed out, showing how much
/// is already on disk). Android's `DownloadState.Paused` gained the same accessor in the same
/// change; see `Docs/modules/AppKitDownloadKit.md` for the one deliberate difference (sentinel).
final class DownloadProgressTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-download-progress-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testHalfwayThroughAPausedTransferReportsOneHalf() {
        XCTAssertEqual(DownloadState.paused(bytesDownloaded: 50, totalBytes: 100).progress, 0.5)
        // The paused value must equal what the running state reported, or the bar jumps on pause.
        XCTAssertEqual(DownloadState.paused(bytesDownloaded: 50, totalBytes: 100).progress,
                       DownloadState.running(bytesDownloaded: 50, totalBytes: 100).progress)
    }

    func testAnUnknownTotalReportsNoProgress() {
        // `nil` is this platform's documented "unknown" sentinel (`total <= 0`). It is
        // deliberately **not** 0 — 0 would render an empty bar that looks like "0% done".
        XCTAssertNil(DownloadState.paused(bytesDownloaded: 5, totalBytes: 0).progress)
        XCTAssertNil(DownloadState.paused(bytesDownloaded: 5, totalBytes: -1).progress)
    }

    func testProgressSurvivesPausingARealTransfer() async throws {
        let gate = TestGate()
        let transport = ControlledTransport(
            steps: [.gated(before: 50, after: 0, gate: gate)],
            totalBytes: 100
        )
        let downloader = Downloader(
            config: DownloadConfig(
                downloadDirectory: directory,
                maxConcurrent: 1,
                retryPolicy: DownloadRetryPolicy(maxAttempts: 1, baseDelaySeconds: 0)
            ),
            transport: transport
        )
        let task = await downloader.enqueue(
            DownloadRequest(url: URL(string: "https://example.com/p.bin")!, fileName: "p.bin")
        )
        await downloader.startAll()
        await transport.waitForAttempts(1)

        let running = await downloader.task(id: task.id)?.state
        XCTAssertEqual(running?.progress, 0.5)

        await downloader.pause(id: task.id)

        let paused = await downloader.task(id: task.id)?.state
        guard case let .paused(bytes, total)? = paused else {
            return XCTFail("expected .paused, got \(String(describing: paused))")
        }
        XCTAssertEqual(bytes, 50)
        XCTAssertEqual(total, 100)
        XCTAssertEqual(paused?.progress, 0.5, "pausing must not throw away the progress it already had")
    }
}
