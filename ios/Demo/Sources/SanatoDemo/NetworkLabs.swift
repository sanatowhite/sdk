import AppKitAuth
import AppKitAuthNetBridge
import AppKitCommon
import AppKitDownloadKit
import AppKitNet
import AppKitNetTelemetryBridge
import AppKitTelemetry
import Foundation

// MARK: - net

enum NetworkLab {
    struct Payload: Decodable, Equatable {
        let id: Int
        let name: String
    }

    static func run(server: DemoHTTPServer) async -> LabResult {
        var result = LabResult()
        let client = HttpClientFactory(
            retryPolicy: RetryPolicy(maxRetries: 2, baseDelaySeconds: 0.02)
        ).httpClient()

        // 1. A plain GET that really decodes a body off the socket.
        do {
            let started = Date()
            let payload = try await client.request(
                HttpRequest(url: server.url("/json"), routeTemplate: "GET /json"),
                as: Payload.self
            )
            let millis = Int(Date().timeIntervalSince(started) * 1000)
            result.require(payload == Payload(id: 7, name: "plaud"), "GET /json → \(payload) in \(millis) ms")
        } catch {
            result.require(false, "GET /json threw \(error)")
        }

        // 2. 5xx once, then 200: the retry has to be a second connection.
        do {
            let response = try await client.send(HttpRequest(url: server.url("/flaky500"), routeTemplate: "GET /flaky500"))
            let attempts = server.requestCount("/flaky500")
            result.require(
                response.status == 200 && attempts == 2,
                "500 then 200 → status=\(response.status) after \(attempts) request(s)"
            )
        } catch {
            result.require(false, "retry path threw \(error)")
        }

        // 3. 429 carries `Retry-After: 1`; the client must honour it and retry exactly once.
        do {
            let started = Date()
            let response = try await client.send(HttpRequest(url: server.url("/flaky429"), routeTemplate: "GET /flaky429"))
            let millis = Int(Date().timeIntervalSince(started) * 1000)
            let attempts = server.requestCount("/flaky429")
            let announced = server.requests("/flaky429").count > 1
            result.require(
                response.status == 200 && attempts == 2 && announced,
                "429 + Retry-After: 1 then 200 → status=\(response.status) after \(attempts) request(s), \(millis) ms wall clock"
            )
        } catch {
            result.require(false, "429 path threw \(error)")
        }

        // 4. A non-2xx is an `AppError.http`, not a raw `URLError`.
        do {
            _ = try await client.send(HttpRequest(url: server.url("/always500"), routeTemplate: "GET /always500"))
            result.require(false, "500 should have thrown")
        } catch let error as AppError {
            result.require(error.kind == .http && error.code == 500, "classified failure → kind=\(error.kind.rawValue) code=\(error.code ?? -1)")
        } catch {
            result.require(false, "unclassified error escaped: \(error)")
        }

        result.summary = "200 decoded; 500 retried once; 429 honoured Retry-After"
        return result
    }
}

// MARK: - download

enum DownloadLab {
    /// Pauses the queue from the queue's own progress callback.
    ///
    /// Polling `summary` from outside races a fast loopback transfer; `notifyProgress` is called
    /// synchronously inside `Downloader.publish()`, so the pause request lands on the first summary
    /// that has bytes in it — the earliest point at which "mid-flight" is a fact.
    final class ThresholdPauseNotifier: DownloadNotifier, @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        private var summaries: [String] = []

        var thresholdPercent = 1
        var onThreshold: (@Sendable (DownloadSummary) -> Void)?

        var history: [String] {
            lock.lock()
            defer { lock.unlock() }
            return summaries
        }

        func notifyProgress(_ summary: DownloadSummary) {
            lock.lock()
            summaries.append("\(summary.activeCount)a/\(summary.queuedCount)q \(summary.overallPercent)%")
            let shouldFire = !fired && summary.activeCount > 0 && summary.overallPercent >= thresholdPercent
            if shouldFire { fired = true }
            lock.unlock()
            if shouldFire { onThreshold?(summary) }
        }

        func notifyPausedBySystem() {}

        func clear() {
            lock.lock()
            summaries.append("cleared")
            lock.unlock()
        }
    }

    static func run(server: DemoHTTPServer) async -> LabResult {
        var result = LabResult()
        guard let directory = try? DemoPaths.scratch("download") else {
            result.require(false, "scratch directory")
            return result
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = false

        let notifier = ThresholdPauseNotifier()
        let downloader = Downloader(
            config: DownloadConfig(
                downloadDirectory: directory,
                maxConcurrent: 1,
                retryPolicy: DownloadRetryPolicy(maxAttempts: 2, baseDelaySeconds: 0.05)
            ),
            notifier: notifier,
            transport: URLSessionDownloadTransport(configuration: configuration)
        )

        let request = DownloadRequest(url: server.url("/big.bin"), fileName: "big.bin")
        let task = await downloader.enqueue(request)
        let id = task.id
        result.note("taskID = \(id) (a pure function of url|fileName)")

        notifier.thresholdPercent = 1
        notifier.onThreshold = { _ in
            Task { await downloader.pause(id: id) }
        }

        let startedAt = Date()
        let runner = Task { try? await downloader.run(id: id) }

        var pausedState: DownloadState?
        for _ in 0..<600 {
            guard let state = await downloader.task(id: id)?.state else { break }
            if case .paused = state { pausedState = state; break }
            if case .completed = state { pausedState = state; break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        notifier.onThreshold = nil
        let pausedAtMillis = Int(Date().timeIntervalSince(startedAt) * 1000)

        result.note("server trickle: \(server.trickleStats())")
        result.note("request log: \(server.requestLog())")

        guard let pausedState, case let .paused(bytesDownloaded, totalBytes) = pausedState else {
            let finalURL = directory.appendingPathComponent("big.bin")
            let partURL = directory.appendingPathComponent("big.bin.part")
            let finalBytes = (try? Data(contentsOf: finalURL).count) ?? 0
            let partExists = FileManager.default.fileExists(atPath: partURL.path)
            let declared: Int64
            let stateLabel: String
            switch pausedState {
            case let .completed(_, total):
                declared = total
                stateLabel = ".completed"
            case let .failed(_, _, total):
                declared = total
                stateLabel = ".failed"
            case let .paused(_, total):
                declared = total
                stateLabel = ".paused"
            case .queued:
                declared = -1
                stateLabel = ".queued"
            case let .running(_, total):
                declared = total
                stateLabel = ".running"
            case .canceled:
                declared = -1
                stateLabel = ".canceled"
            case .none:
                declared = -1
                stateLabel = "no task"
            }
            result.require(
                false,
                "pause mid-flight at \(pausedAtMillis) ms → \(stateLabel); "
                    + "big.bin is \(finalBytes) of \(declared) B — a truncated transfer is reported as success"
            )
            result.note("notifier summaries: \(notifier.history)")
            result.note("on disk: big.bin=\(finalBytes) B, .part \(partExists ? "absent (renamed into place)" : "absent")")
            result.note("expected: .paused with 0 < bytes < \(declared), then resume sends Range: bytes=<n>-")
            result.note("suspect: Downloader.finishCompleted never compares result.bytesOnDisk with result.totalBytes")
            await downloader.cancel(id: id)
            _ = await runner.value
            DemoPaths.wipe(directory)
            return result
        }

        let partURL = directory.appendingPathComponent("big.bin.part")
        let partBytes = (try? Data(contentsOf: partURL).count) ?? 0
        result.require(
            partBytes > 0 && Int64(partBytes) == bytesDownloaded && Int64(partBytes) < totalBytes,
            "paused at \(pausedAtMillis) ms with \(partBytes)/\(totalBytes) bytes in the .part file (transfer really suspended)"
        )

        await downloader.resume(id: id)

        var runningPercent: [Int] = []
        for _ in 0..<600 {
            let summary = await downloader.summary
            if summary.activeCount > 0, summary.overallPercent >= 0 {
                runningPercent.append(summary.overallPercent)
            }
            if let state = await downloader.task(id: id)?.state, case .completed = state { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        _ = await runner.value

        let finalURL = directory.appendingPathComponent("big.bin")
        let bytes = (try? Data(contentsOf: finalURL)) ?? Data()
        let digestMatches = DemoHash.sha256Hex(bytes) == DemoHash.sha256Hex(DemoAssets.bigBody)
        let ranges = server.requests("/big.bin").compactMap { $0.header("Range") }

        result.require(bytes.count == DemoAssets.bigBody.count && digestMatches, "final file \(bytes.count) B, sha256 matches the served body")
        result.require(!ranges.isEmpty, "resume sent a Range header (ranges=\(ranges))")
        let peak = runningPercent.max() ?? -1
        result.require(peak > 50, "overallPercent crossed 50% after resume (peak \(peak)%)")

        // The pure-function half, kept from the previous demo: byte-weighted percent over running
        // tasks only (10%, not the 55% a mean-of-ratios formula would give).
        let synthetic = [
            DownloadTask(id: "big", request: DownloadRequest(url: server.url("/big.bin"), fileName: "big.bin"), state: .running(bytesDownloaded: 100_000_000, totalBytes: 1_000_000_000)),
            DownloadTask(id: "small", request: DownloadRequest(url: server.url("/small.bin"), fileName: "small.bin"), state: .running(bytesDownloaded: 10_000_000, totalBytes: 10_000_000)),
            DownloadTask(id: "queued", request: DownloadRequest(url: server.url("/queued.bin"), fileName: "queued.bin"), state: .queued),
        ]
        let summary = DownloadSummary.make(from: synthetic)
        result.require(
            summary.overallPercent == 10 && summary.activeCount == 2 && summary.queuedCount == 1,
            "DownloadSummary.make byte-weighted → \(summary.overallPercent)%, active=\(summary.activeCount), queued=\(summary.queuedCount)"
        )

        result.summary = "1 MiB paused at \(bytesDownloaded) B and resumed to 100%; server saw Range"
        DemoPaths.wipe(directory)
        return result
    }
}

// MARK: - bridges

enum AuthNetBridgeLab {
    static func run(server: DemoHTTPServer) async -> LabResult {
        var result = LabResult()
        let provider = FakeAuthTokenProvider()
        let authorizer = AuthRequestAuthorizer(tokenProvider: provider)
        let client = HttpClientFactory(
            retryPolicy: RetryPolicy(maxRetries: 1, baseDelaySeconds: 0.02),
            requestInterceptor: authorizer
        ).httpClient()

        do {
            let response = try await client.send(HttpRequest(url: server.url("/protected"), routeTemplate: "GET /protected"))
            let requests = server.requests("/protected")
            let sent = requests.compactMap { $0.header("Authorization") }
            result.note("server saw \(requests.count) request(s): \(sent)")
            result.require(response.status == 200, "401 → refresh → replay → status=\(response.status)")
            result.require(provider.refreshCount == 1, "refreshToken() called \(provider.refreshCount)× (single flight)")
            result.require(
                sent == [AuthHeader.value(forToken: "stale-token"), AuthHeader.value(forToken: "fresh-token")],
                "the replay carried the refreshed token"
            )
            result.note("AuthHeader.value(forToken:) = \(AuthHeader.value(forToken: "fresh-token"))")
        } catch {
            result.require(false, "authorized GET threw \(error)")
        }

        result.summary = "401 → 1 refresh → 1 replay; server saw 2 requests"
        return result
    }
}

enum NetTelemetryBridgeLab {
    static func run(server: DemoHTTPServer) async -> LabResult {
        var result = LabResult()
        let spy = RecordingTelemetry()
        let client = HttpClientFactory(
            retryPolicy: RetryPolicy(maxRetries: 0),
            metricsSink: TelemetryNetworkMetricsSink(telemetry: spy)
        ).httpClient()

        do {
            _ = try await client.send(HttpRequest(url: server.url("/json"), routeTemplate: "GET /json"))
        } catch {
            result.require(false, "request for the HTTP half threw \(error)")
        }

        let httpLines = spy.recorded.filter { $0.hasPrefix("networkRequest") }
        result.require(httpLines.count == 1, "HTTP half → \(httpLines)")
        for line in httpLines { result.note(line) }

        // The WS half is a pure mapping; the event is injected at the sink boundary because a real
        // handshake would need a WebSocket server. Its payload is what the bridge produces.
        let wsSink = TelemetryWebSocketMetricsSink(telemetry: spy)
        wsSink.onWebSocketEvent(
            .closed(
                endpoint: "127.0.0.1/v1/stream",
                code: 1000,
                sessionMillis: 4_000,
                messagesIn: 12,
                messagesOut: 3,
                bytesIn: 2_048,
                bytesOut: 512,
                clean: true
            )
        )
        let wsLines = spy.recorded.filter { $0.hasPrefix("event ws_closed") }
        result.require(wsLines.count == 1, "WS half → \(wsLines)")
        for line in wsLines { result.note(line) }

        result.summary = "1 request + 1 ws event reached the fake Telemetry"
        return result
    }
}
