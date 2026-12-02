import Foundation
import XCTest
@testable import AppKitDownloadKit

// MARK: - A URLProtocol that misbehaves in one specific way

/// Stands in for "the server did something the transport must not silently accept": either a
/// redirect to another host, or a response head whose `url` is not the one we asked for.
final class OriginViolatingProtocol: URLProtocol, @unchecked Sendable {
    enum Violation {
        /// `302` to `https://evil.example/…`, i.e. a hop that would carry our headers off-origin.
        case offOriginRedirect
        /// A `200` whose `url` is a different host — what a followed redirect looks like to the
        /// response delegate.
        case offOriginResponse
    }

    nonisolated(unsafe) static var violation: Violation = .offOriginRedirect
    nonisolated(unsafe) static var offOriginHits = 0
    nonisolated(unsafe) static var originHits = 0

    static func reset() {
        offOriginHits = 0
        originHits = 0
    }

    private static let origin = "origin.example"
    private static let offOrigin = "https://evil.example/payload.bin"

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.host == Self.origin {
            Self.originHits += 1
            switch Self.violation {
            case .offOriginRedirect:
                let target = URL(string: Self.offOrigin)!
                let redirect =
                    HTTPURLResponse(
                        url: url,
                        statusCode: 302,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Location": target.absoluteString]
                    )!
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
            case .offOriginResponse:
                let response =
                    HTTPURLResponse(
                        url: URL(string: Self.offOrigin)!,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Length": "4"]
                    )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data("EVIL".utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            return
        }
        Self.offOriginHits += 1
        let response =
            HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "4"]
            )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("EVIL".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Paths, redirects, and the final publish

final class DownloadPathSafetyTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appkit-download-safety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        OriginViolatingProtocol.reset()
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: - ① `fileName` is a file name, not a path

    func testAFileNameThatEscapesTheDirectoryIsRefused() async throws {
        let transport = ControlledTransport()
        let downloader = makeDownloader(transport: transport)

        let task = await downloader.enqueue(
            DownloadRequest(
                url: URL(string: "https://example.com/a")!,
                fileName: "../escaped.bin"
            )
        )

        guard case let .failed(error, _, _) = task.state else {
            return XCTFail("expected an immediate .failed, got \(task.state)")
        }
        XCTAssertTrue(
            error.localizedDescription.lowercased().contains("file name"),
            "the reason must name the file name, was \(error.localizedDescription)"
        )
        XCTAssertEqual(transport.calls.count, 0, "a refused request must never reach the transport")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: directory.deletingLastPathComponent()
                .appendingPathComponent("escaped.bin").path),
            "nothing may be written outside the download directory"
        )
    }

    func testEveryTraversalSpellingIsRefused() {
        let bad = [
            "../x.bin", "../../x.bin", "sub/x.bin", "/etc/passwd", "..\\x.bin", "..", ".", "", "   ",
            "nul\u{0}.bin", "bell\u{7}.bin", String(repeating: "x", count: 256),
        ]
        for name in bad {
            XCTAssertNotNil(
                DownloadFileNamePolicy.violation(name),
                "`\(name)` must not be usable as a file name"
            )
        }
        for name in ["movie.mp4", "a b (1).zip", "0f3a.tar.gz"] {
            XCTAssertNil(DownloadFileNamePolicy.violation(name), "`\(name)` must be accepted")
        }
    }

    // MARK: - ② The old file survives a failed publish

    /// `finishCompleted` used to `removeItem(destination)` and *then* `moveItem`, so a publish that
    /// could not complete left the destination gone. The `.part` here cannot be moved as a file,
    /// which is exactly the "the bytes are not what we thought" case.
    func testAFailedPublishKeepsTheFileThatIsAlreadyThere() async throws {
        let part = directory.appendingPathComponent("a.bin.part")
        try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8).write(to: part.appendingPathComponent("leftover"))
        let existing = directory.appendingPathComponent("a.bin")
        try Data("OLD".utf8).write(to: existing)

        let transport = ControlledTransport(steps: [.succeed(bytes: 0)])
        let downloader = makeDownloader(transport: transport)
        let task = await downloader.enqueue(
            DownloadRequest(url: URL(string: "https://example.com/a.bin")!, fileName: "a.bin")
        )
        await downloader.startAll()

        var thrown: (any Error)?
        do {
            _ = try await downloader.run(id: task.id)
        } catch {
            thrown = error
        }
        XCTAssertNotNil(thrown, "a publish that cannot move the bytes must not report success")
        let settled = await downloader.task(id: task.id)?.state
        guard case .failed = settled else {
            return XCTFail("expected .failed, got \(String(describing: settled))")
        }
        XCTAssertEqual(
            try Data(contentsOf: existing),
            Data("OLD".utf8),
            "an interrupted publish may not destroy the good copy"
        )
    }

    func testASuccessfulPublishReplacesTheOldFileInOneStep() async throws {
        let existing = directory.appendingPathComponent("a.bin")
        try Data("OLD".utf8).write(to: existing)

        let transport = ControlledTransport(steps: [.succeed(bytes: 4)])
        let downloader = makeDownloader(transport: transport)
        let task = await downloader.enqueue(
            DownloadRequest(url: URL(string: "https://example.com/a.bin")!, fileName: "a.bin")
        )
        await downloader.startAll()

        let finished = try await downloader.run(id: task.id)

        XCTAssertEqual(finished, existing)
        XCTAssertEqual(try Data(contentsOf: existing).count, 4)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("a.bin.part").path),
            "the `.part` must not survive a successful publish"
        )
    }

    // MARK: - ③ A redirect off the origin is refused, not followed

    func testARedirectToAnotherHostIsRefusedInsteadOfFollowed() async throws {
        OriginViolatingProtocol.violation = .offOriginRedirect
        let error = try await transferThroughMisbehavingServer()

        XCTAssertNotNil(error, "an off-origin redirect must end the transfer")
        XCTAssertEqual(
            OriginViolatingProtocol.offOriginHits,
            0,
            "the request — headers included — must never reach `evil.example`"
        )
    }

    func testAResponseHeadFromAnotherHostIsRefused() async throws {
        OriginViolatingProtocol.violation = .offOriginResponse
        let error = try await transferThroughMisbehavingServer()

        XCTAssertNotNil(error, "a response whose url is not the requested one must end the transfer")
        XCTAssertEqual(OriginViolatingProtocol.offOriginHits, 0)
    }

    func testASameOriginRedirectToAPathIsStillFollowed() async throws {
        // The rule is "same scheme + host", not "no redirects": a CDN path hop must keep working.
        let follow = FollowSameOriginProtocol.self
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [follow]
        let transport = URLSessionDownloadTransport(configuration: configuration)
        let part = directory.appendingPathComponent("f.bin.part")

        let result = try await transport.transfer(
            DownloadTransferRequest(
                url: URL(string: "https://origin.example/f.bin")!,
                headers: [:],
                resumeFrom: 0,
                destination: part
            )
        ) { _, _ in }

        XCTAssertEqual(result.statusCode, 200)
        XCTAssertEqual(FollowSameOriginProtocol.hops, 1)
    }

    // MARK: - ④ `allowsMeteredNetwork` / `allowsCellular` actually do something

    func testAMeteredDisallowedRequestReachesTheTransportAsSuch() async throws {
        let transport = ControlledTransport(steps: [.succeed(bytes: 2)])
        let downloader = makeDownloader(transport: transport, allowsCellular: true)
        let task = await downloader.enqueue(
            DownloadRequest(
                url: URL(string: "https://example.com/a.bin")!,
                fileName: "a.bin",
                allowsMeteredNetwork: false
            )
        )
        await downloader.startAll()
        _ = try await downloader.run(id: task.id)

        XCTAssertEqual(transport.calls.first?.allowsCellular, false)
    }

    func testTheConfigCanForbidCellularForEveryTask() async throws {
        let transport = ControlledTransport(steps: [.succeed(bytes: 2)])
        let downloader = makeDownloader(transport: transport, allowsCellular: false)
        let task = await downloader.enqueue(
            DownloadRequest(url: URL(string: "https://example.com/a.bin")!, fileName: "a.bin")
        )
        await downloader.startAll()
        _ = try await downloader.run(id: task.id)

        XCTAssertEqual(transport.calls.first?.allowsCellular, false)
    }

    func testTheRealTransportDerivesTheCellularPolicyFromTheRequest() {
        let transport = URLSessionDownloadTransport()
        let allowed = transport.sessionConfiguration(
            for: DownloadTransferRequest(
                url: URL(string: "https://example.com/a.bin")!,
                headers: [:],
                resumeFrom: 0,
                destination: directory.appendingPathComponent("a.part"),
                allowsCellular: false
            )
        )

        XCTAssertFalse(allowed.allowsCellularAccess, "`allowsCellularAccess` is the OS-level switch")
    }

    // MARK: - Fixtures

    private func makeDownloader(
        transport: ControlledTransport,
        allowsCellular: Bool = true
    ) -> Downloader {
        Downloader(
            config: DownloadConfig(
                downloadDirectory: directory,
                maxConcurrent: 1,
                retryPolicy: DownloadRetryPolicy(maxAttempts: 1, baseDelaySeconds: 0),
                allowsCellular: allowsCellular
            ),
            notifier: NoOpDownloadNotifier.shared,
            transport: transport
        )
    }

    private func transferThroughMisbehavingServer() async throws -> (any Error)? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OriginViolatingProtocol.self]
        let transport = URLSessionDownloadTransport(configuration: configuration)
        let part = directory.appendingPathComponent("f.bin.part")

        do {
            _ = try await transport.transfer(
                DownloadTransferRequest(
                    url: URL(string: "https://origin.example/f.bin")!,
                    headers: ["Authorization": "Bearer secret"],
                    resumeFrom: 0,
                    destination: part
                )
            ) { _, _ in }
            return nil
        } catch {
            return error
        }
    }
}

/// Redirects once, to a *different path on the same host* — the case that must keep working.
final class FollowSameOriginProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var hops = 0

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/f.bin" {
            let target = URL(string: "https://origin.example/cdn/f.bin")!
            let redirect =
                HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": target.absoluteString]
                )!
            Self.hops += 1
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "4"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("GOOD".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
