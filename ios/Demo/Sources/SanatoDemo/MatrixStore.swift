import AppKitAuth
import AppKitAuthNetBridge
import AppKitCommon
import AppKitData
import AppKitFiles
import AppKitFlags
import AppKitI18n
import AppKitInit
import AppKitIntegrity
import AppKitNet
import AppKitPermissionKit
import AppKitTelemetry
import AppKitUI
import AppKitUpdateChecker
import FeatureAuth
import Foundation
import SwiftUI

/// Owns the matrix: runs every row, publishes progress to the UI, and writes the cross-platform
/// artifact to `Documents/capability-matrix.json`.
@MainActor
final class MatrixStore: ObservableObject {
    @Published private(set) var rows: [CapabilityRow] = CapabilityRow.catalogue
    @Published private(set) var isRunning = false
    @Published private(set) var finishedAt: Date?

    private var cachedServer: DemoHTTPServer?

    static let documentName = "capability-matrix.json"

    var documentURL: URL { DemoPaths.documents.appendingPathComponent(Self.documentName) }

    var counts: (pass: Int, fail: Int, skipped: Int) {
        (
            rows.filter { $0.status == .pass }.count,
            rows.filter { $0.status == .fail }.count,
            rows.filter { $0.status == .skipped }.count
        )
    }

    // MARK: - Running

    func run() async {
        guard !isRunning else { return }
        isRunning = true
        rows = CapabilityRow.catalogue.map { row in
            var row = row
            row.detail = "running…"
            return row
        }

        let server = await loopbackServer()
        for (index, template) in CapabilityRow.catalogue.enumerated() {
            let outcome = await evaluate(template.id, server: server)
            rows[index].status = outcome.status
            rows[index].detail = outcome.detail
            rows[index].facts = outcome.facts
            if outcome.status == .fail {
                // Also on stdout: `simctl launch --console` then shows why a row failed without
                // needing the screenshot or the JSON.
                print("[matrix] FAIL \(template.id) — \(outcome.detail)")
                for fact in outcome.facts { print("[matrix]   \(fact)") }
            }
        }

        let document = MatrixDocument(rows: rows)
        try? document.data.write(to: documentURL, options: .atomic)
        finishedAt = Date()
        isRunning = false
    }

    /// One loopback server for the whole process, started lazily. Kept alive after a run because
    /// the Diagnostics tab probes the same routes by hand.
    func loopbackServer() async -> DemoHTTPServer? {
        if let cachedServer { return cachedServer }
        let server = await makeServer()
        cachedServer = server
        return server
    }

    private func makeServer() async -> DemoHTTPServer? {
        guard let server = try? DemoHTTPServer() else { return nil }

        server.route("/json") { _, _ in
            DemoHTTPServer.Response(status: 200, headers: ["Content-Type": "application/json"], body: DemoAssets.json)
        }
        server.route("/flaky500") { _, ordinal in
            ordinal == 1
                ? DemoHTTPServer.Response(status: 500, body: Data("boom".utf8))
                : DemoHTTPServer.Response(status: 200, body: DemoAssets.json)
        }
        server.route("/flaky429") { _, ordinal in
            ordinal == 1
                ? DemoHTTPServer.Response(status: 429, headers: ["Retry-After": "1"], body: Data("slow down".utf8))
                : DemoHTTPServer.Response(status: 200, body: DemoAssets.json)
        }
        server.route("/always500") { _, _ in
            DemoHTTPServer.Response(status: 500, body: Data("nope".utf8))
        }
        server.route("/protected") { request, _ in
            request.header("Authorization") == AuthHeader.value(forToken: "fresh-token")
                ? DemoHTTPServer.Response(status: 200, body: Data(#"{"ok":true}"#.utf8))
                : DemoHTTPServer.Response(status: 401, body: Data(#"{"error":"stale token"}"#.utf8))
        }
        server.route("/big.bin") { request, _ in
            let total = DemoAssets.bigBody.count
            var start = 0
            if let range = request.header("Range"), let parsed = Self.rangeStart(range) {
                start = min(parsed, total)
            }
            var headers = ["Content-Type": "application/octet-stream"]
            if start > 0 { headers["Content-Range"] = "bytes \(start)-\(total - 1)/\(total)" }
            return DemoHTTPServer.Response(
                status: start > 0 ? 206 : 200,
                headers: headers,
                body: DemoAssets.bigBody.subdata(in: start..<total),
                chunkBytes: 4 * 1024,
                chunkDelayMillis: 15
            )
        }
        _ = try? await server.start()
        return server
    }

    /// Parses `bytes=<n>-` (the only form `URLSessionDownloadTransport` sends).
    private static func rangeStart(_ value: String) -> Int? {
        guard value.lowercased().hasPrefix("bytes=") else { return nil }
        let body = value.dropFirst("bytes=".count)
        let start = body.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
        return Int(start.trimmingCharacters(in: .whitespaces))
    }

    // MARK: - One row

    private func evaluate(_ id: String, server: DemoHTTPServer?) async -> CapabilityOutcome {
        switch id {
        case "common": return checkCommon()
        case "init": return checkInit()
        case "ui": return await checkUI()
        case "net": return await network(server)
        case "data": return await checkData()
        case "telemetry": return telemetryRow()
        case "auth": return await checkAuth()
        case "files": return await checkFiles()
        case "flags": return await checkFlags()
        case "i18n": return await checkI18n()
        case "update": return await checkUpdate()
        case "log": return await checkLog()
        case "backup": return await checkBackup()
        case "download": return await download(server)
        case "safemode": return safeModeRow()
        case "permission": return await checkPermission()
        case "integrity": return checkIntegrity()
        case "feature-settings": return await FeatureProbes.settings()
        case "feature-feedback": return await FeatureProbes.feedback()
        case "feature-licenses": return await FeatureProbes.licenses()
        case "feature-update": return await FeatureProbes.update()
        case "feature-auth": return await FeatureProbes.auth()
        case "bridge-auth-net": return await authNetBridge(server)
        case "bridge-net-telemetry": return await netTelemetryBridge(server)
        case "tool-logkit-decrypt": return checkTool()
        default: return .fail("no check implemented for \(id)")
        }
    }

    // MARK: - Tier 1

    private func checkCommon() -> CapabilityOutcome {
        let failure = AppResult<Int>.failure(MatrixError.expectation("offline"))
        let mapped = failure.map { $0 * 2 }
        let stale = UiState<String>.success("cached payload")
        let refreshing = UiState<String>.loading(previous: stale.data)
        let failedWithData = UiState<String>.failure(MatrixError.expectation("offline"), previous: stale.data)
        let initial = UiState<String>.loading(previous: nil)

        let facts: [String] = [
            "AppResult.failure.value = \(String(describing: failure.value))",
            "AppResult.failure.isSuccess = \(failure.isSuccess)",
            "map() keeps the same error instance = \(mapped.error is MatrixError)",
            "refreshing: isRefreshing=\(refreshing.isRefreshing) isInitialLoading=\(refreshing.isInitialLoading) isEmpty=\(refreshing.isEmpty)",
            "failed+stale: isEmpty=\(failedWithData.isEmpty) hasData=\(failedWithData.data != nil)",
            "initial loading: isInitialLoading=\(initial.isInitialLoading)",
        ]
        let ok = failure.value == nil
            && !failure.isSuccess
            && mapped.error is MatrixError
            && refreshing.isRefreshing
            && !refreshing.isInitialLoading
            && !refreshing.isEmpty
            && !failedWithData.isEmpty
            && initial.isInitialLoading
        return ok
            ? .pass("failure keeps its typed error; a refresh keeps stale data", facts)
            : .fail("AppResult/UiState derivations did not hold", facts)
    }

    private final class BootstrapLog {
        private(set) var entries: [String] = []
        func append(_ entry: String) { entries.append(entry) }
    }

    private final class BootstrapProbe: AppInitializer {
        let label: String
        let group: InitializerGroup
        private let log: BootstrapLog

        init(_ label: String, _ group: InitializerGroup, log: BootstrapLog) {
            self.label = label
            self.group = group
            self.log = log
        }

        func initialize(_ context: AppLaunchContext) {
            log.append("\(label) at +\(context.elapsedSinceLaunchMillis(now: context.launchUptime))ms")
        }
    }

    private func checkInit() -> CapabilityOutcome {
        let log = BootstrapLog()
        let firstFrame = FirstFrame()
        let container = AppInitializers(all: [
            BootstrapProbe("eager-boot", .eager, log: log),
            BootstrapProbe("deferred-config", .deferred, log: log),
            BootstrapProbe("deferred-warm", .deferred, log: log),
        ])
        let context = AppLaunchContext(launchUptime: 0)
        container.runEager(context)
        let afterEager = log.entries
        container.runDeferredAfterFirstFrame(firstFrame, context: context)
        let beforeFirstFrame = log.entries
        firstFrame.markRendered()
        let afterFirstFrame = log.entries
        firstFrame.markRendered()
        let afterSecondMark = log.entries.count

        var facts: [String] = [
            "eager=\(container.eagerCount) deferred=\(container.deferredCount)",
            "after runEager: \(afterEager)",
            "after runDeferredAfterFirstFrame (no signal yet): \(beforeFirstFrame)",
            "after markRendered(): \(afterFirstFrame)",
            "didFire=\(firstFrame.didFire), records after a second markRendered=\(afterSecondMark)",
        ]
        facts.append("group order is not a contract — this is the observed run order only")

        let ok = container.eagerCount == 1
            && container.deferredCount == 2
            && afterEager == ["eager-boot at +0ms"]
            && beforeFirstFrame.count == 1
            && afterFirstFrame.count == 3
            && afterFirstFrame.count == afterSecondMark
            && firstFrame.didFire
        return ok
            ? .pass("eager ran before the first frame, both deferred ran after the signal", facts)
            : .fail("startup orchestration did not match (eager \(afterEager.count), deferred \(afterFirstFrame.count - 1))", facts)
    }

    private func checkUI() async -> CapabilityOutcome {
        let cases: [(String, UiState<String>, StatePresentation)] = [
            ("loading", UiState<String>(isLoading: true), .loading),
            ("empty", UiState<String>(), .empty),
            ("error", UiState<String>(error: MatrixError.expectation("boom")), .error),
            ("content", .success("payload"), .content(isRefreshing: false)),
            ("refreshing", .loading(previous: "payload"), .content(isRefreshing: true)),
        ]
        var facts: [String] = []
        var allMatched = true
        for (name, state, expected) in cases {
            let mode = StatePresentation.mode(for: state)
            let matched = mode == expected
            allMatched = allMatched && matched
            facts.append("\(matched ? "✓" : "✗") \(name) → \(mode)")
        }

        let board = VStack(spacing: AppSpacing.m.value) {
            VStack(alignment: .leading, spacing: AppSpacing.xs.value) {
                Text("Fonts").font(.headline)
                Text("headline / body / caption").font(.body)
                Text("monospaced detail").font(.caption.monospaced())
            }
            .demoCard()
            LoadingStateView(message: "Loading documents")
                .frame(height: 110)
                .demoCard()
            EmptyStateView(title: "No documents", message: "Scan one to see it here.")
                .frame(height: 130)
                .demoCard()
            ErrorStateView(message: "offline (demo)", retry: {})
                .frame(height: 130)
                .demoCard()
            StateContent(state: UiState<String>.success("payload"), emptyTitle: "Nothing") {
                Label("Content rendered", systemImage: "checkmark.seal")
            }
            .frame(height: 110)
            .demoCard()
            Spacer(minLength: 0)
        }
        .padding(AppSpacing.l.value)

        facts.append(await HostRender.render(board, size: CGSize(width: 390, height: 760)))
        facts.append("spacing scale = \(AppSpacing.allCases.map { "\($0)" }.joined(separator: "/"))")
        return allMatched
            ? .pass("theme + four state views rendered; StatePresentation matched 5/5", facts)
            : .fail("StatePresentation mismatched a case", facts)
    }

    private func network(_ server: DemoHTTPServer?) async -> CapabilityOutcome {
        guard let server else { return .fail("loopback server did not start") }
        let lab = await NetworkLab.run(server: server)
        return CapabilityOutcome(
            status: lab.ok ? .pass : .fail,
            detail: lab.ok ? lab.summary : (lab.failures.first ?? lab.summary),
            facts: lab.lines
        )
    }

    private func checkData() async -> CapabilityOutcome {
        let suiteName = "io.sanato.demo.matrix.data"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)

        let repository = UserDefaultsUserSettingsRepository(defaults: defaults, storageKey: "settings")
        let initial = repository.current
        _ = await repository.setThemeMode(.dark)
        _ = await repository.setTelemetryEnabled(false)
        _ = await repository.setConsentVersion(2)

        // A second instance reading the same suite is the only proof the blob reached disk.
        let reopened = UserDefaultsUserSettingsRepository(defaults: defaults, storageKey: "settings").current
        let snapshot = repository.exportSnapshot()
        let json = snapshot.value.flatMap { String(data: $0, encoding: .utf8) } ?? "-"

        var observed = "no value"
        for await value in repository.observe() {
            observed = "theme=\(value.themeMode.rawValue) telemetry=\(value.telemetryEnabled) consent=\(value.consentVersion)"
            break
        }

        var facts = [
            "first read = .defaults (theme=\(initial.themeMode.rawValue), consent=\(initial.consentVersion))",
            "reopened instance: theme=\(reopened.themeMode.rawValue) telemetry=\(reopened.telemetryEnabled) consent=\(reopened.consentVersion)",
            "observe() first value = \(observed)",
            "snapshot JSON = \(json)",
        ]
        let ok = reopened.themeMode == .dark && reopened.telemetryEnabled == false && reopened.consentVersion == 2
        facts.append("suite = \(suiteName) (never UserDefaults.standard)")
        defaults.removePersistentDomain(forName: suiteName)
        return ok
            ? .pass("3 settings written and read back from a second instance", facts)
            : .fail("settings did not survive the round trip", facts)
    }

    private func telemetryRow() -> CapabilityOutcome {
        let lab = TelemetryLab.run()
        return CapabilityOutcome(
            status: lab.ok ? .pass : .fail,
            detail: lab.ok ? lab.summary : (lab.failures.first ?? lab.summary),
            facts: lab.lines
        )
    }

    private func checkAuth() async -> CapabilityOutcome {
        let repository = FakeAuthRepository()
        var facts: [String] = []
        var states: [String] = ["\(repository.currentState)"]

        // The observer streams the current value first, then each transition.
        var observed: [String] = []
        let stream = repository.observeState()
        let observer = Task {
            for await state in stream {
                observed.append("\(state)")
                if observed.count >= 4 { break }
            }
        }

        let gateUnknown = AuthEntryPolicy.gate(for: repository.currentState)
        repository.restoreNoSession()
        states.append("\(repository.currentState)")
        let gateSignedOut = AuthEntryPolicy.gate(for: repository.currentState)

        var flow = AuthFlow()
        _ = flow.apply(.signedOut)
        let signedInResult = await repository.signIn(email: "pilot@example.com", password: "correct horse")
        states.append("\(repository.currentState)")
        let gateSignedIn = AuthEntryPolicy.gate(for: repository.currentState)

        // Sign-out has to drain session-scoped state *before* flipping the state.
        let registry = SessionScopedRegistry()
        var cleared = 0
        registry.register(ClosureSessionScopedStore { cleared += 1 })
        await registry.clearAll()
        _ = await repository.signOut()
        states.append("\(repository.currentState)")
        let transition = AuthSessionTransition.reason(
            from: .signedIn(AuthUser(uid: "uid-demo")),
            to: repository.currentState
        )
        _ = flow.apply(.signedOut)
        observer.cancel()

        facts.append("journey: \(repository.journey.map(\.description).joined(separator: " → "))")
        facts.append("AuthState sequence: \(states.joined(separator: " → "))")
        facts.append("observed stream: \(observed)")
        facts.append("gates: unknown=\(gateUnknown) signedOut=\(gateSignedOut) signedIn=\(gateSignedIn)")
        facts.append("AuthSessionTransition.reason = \(transition?.rawValue ?? "nil"); session stores cleared = \(cleared)")
        facts.append("stack after .signedOut = \(flow.stack)")

        let signedIn = signedInResult.value
        let ok = gateUnknown == .resolving
            && gateSignedOut == .requiresSignIn
            && gateSignedIn == .signedIn
            && signedIn?.uid == "uid-demo"
            && cleared == 1
            && transition == .userInitiated
            && repository.journey.contains(.signingIn)
            && flow.stack == [.signIn]
        return ok
            ? .pass("unknown → signedOut → signingIn → signedIn → signedOut; 1 store cleared", facts)
            : .fail("auth state machine did not follow the expected path", facts)
    }

    private struct NoteV1: Codable, Equatable { var name: String }
    private struct NoteV2: Codable, Equatable { var title: String; var body: String }

    private func checkFiles() async -> CapabilityOutcome {
        var facts: [String] = []
        guard let root = try? DemoPaths.scratch("files") else {
            return .fail("scratch directory")
        }
        let files = FileStore(config: FileStoreConfig(rootDirectory: root, fsyncOnWrite: false))
        _ = await files.write(Data("alpha".utf8), forKey: "exports/alpha.bin")
        _ = await files.write(Data("beta".utf8), forKey: "exports/beta.bin")
        _ = await files.write(Data("gamma".utf8), forKey: "notes/gamma.txt")

        let alphaResult = await files.read(key: "exports/alpha.bin")
        let readBack = alphaResult.value.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let listResult = await files.list(prefix: "exports/")
        let listed = listResult.value?.map { "\($0.key)(\($0.sizeBytes)B)" } ?? []
        facts.append("write/read: exports/alpha.bin = \(readBack)")
        facts.append("list(prefix: exports/) → \(listed)")

        // A hand-made stale temporary, then the documented cleanup entry point.
        let staleTemp = root.appendingPathComponent("orphan.tmp")
        try? Data("half written".utf8).write(to: staleTemp)
        let purgeResult = await files.purgeStaleTemporaries()
        let purged = purgeResult.value ?? -1
        let staleGone = !FileManager.default.fileExists(atPath: staleTemp.path)
        facts.append("purgeStaleTemporaries() → \(purged), file gone=\(staleGone)")

        // Versioned objects: write v1, read it as v2 through the migration hook.
        let v1 = ObjectStore<NoteV1>(store: files, schemaVersion: 1)
        _ = await v1.write(NoteV1(name: "Recap"), forKey: "notes/recap.json")
        let v2 = ObjectStore<NoteV2>(store: files, schemaVersion: 2) { version, payload in
            guard version == 1,
                  let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                  let name = object["name"] as? String
            else { return nil }
            return try? JSONSerialization.data(withJSONObject: ["title": name, "body": "migrated on read"])
        }
        let migratedResult = await v2.read(key: "notes/recap.json")
        let migrated = migratedResult.value
        facts.append("ObjectStore v1 → v2 read: \(String(describing: migrated))")
        let onDisk = (try? Data(contentsOf: root.appendingPathComponent("notes/recap.json")))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "-"
        facts.append("read never writes: disk still holds the v1 envelope = \(onDisk.contains("\\\"v\\\" : 1"))")

        // Path traversal must be rejected by policy, not by the filesystem.
        _ = await files.delete(key: "exports/alpha.bin")
        let escape = await files.write(Data("nope".utf8), forKey: "../escape.txt")
        let escapedOutside = FileManager.default.fileExists(
            atPath: root.deletingLastPathComponent().appendingPathComponent("escape.txt").path
        )
        var reportedInvalidKey = false
        if case let .failure(error) = escape,
           let storeError = error as? FileStoreError,
           case .invalidKey = storeError {
            reportedInvalidKey = true
        }
        facts.append("write(../escape.txt) → \(escape); created outside root=\(escapedOutside)")
        let alphaStillThere = await files.exists(key: "exports/alpha.bin")
        facts.append("exists(exports/alpha.bin) after delete = \(alphaStillThere)")

        let ok = readBack == "alpha"
            && listed.count == 2
            && purged == 1 && staleGone
            && migrated == NoteV2(title: "Recap", body: "migrated on read")
            && reportedInvalidKey && !escapedOutside
        DemoPaths.wipe(root)
        return ok
            ? .pass("write/read/list/purge, v1→v2 migration, and ../escape rejected", facts)
            : .fail("file repository did not hold its guarantees", facts)
    }

    private enum DemoTheme: String { case system, light, dark }

    private enum DemoFlags {
        static let newOnboarding = boolFlag("new_onboarding", defaultValue: false, description: "New onboarding flow.")
        static let uploadRetries = intFlag("upload_retries", defaultValue: 3, description: "Retry budget.")
        static let bannerText = stringFlag("banner_text", defaultValue: "", description: "Home banner copy.")
        static let theme = enumFlag("app_theme", defaultValue: DemoTheme.system, description: "Forced scheme.")
    }

    private func checkFlags() async -> CapabilityOutcome {
        let source = FakeFlagSource(values: [
            "new_onboarding": .bool(true),
            "app_theme": .string("dark"),
            "upload_retries": .string("three"), // wrong type on purpose
            "banner_text": .string("hello from remote"),
        ])
        let cache = RecordingFlagCache([
            "upload_retries": .int(5),
            "banner_text": .string("hello from cache"),
        ])
        let flags = Flags(
            source: source,
            cache: cache,
            config: FlagsConfig(debugOverridesEnabled: true)
        )
        let lockedFlags = Flags(source: source, cache: RecordingFlagCache([:]))

        // Synchronous values need the cache loaded first — that is the documented order.
        // `value(_:)` never fetches: reading a flag is a pure lookup, so the host pulls the remote
        // table itself (`refresh()`, or `refreshIfStale()` in a real app).
        _ = await flags.loadCache()
        let cachedRetries = flags.value(DemoFlags.uploadRetries)
        let cachedBanner = flags.value(DemoFlags.bannerText)
        let refresh = await flags.refresh()
        _ = flags.setLocalOverride(id: "banner_text", value: .string("hello from debug override"))

        let onboarding = flags.value(DemoFlags.newOnboarding)
        let retries = flags.value(DemoFlags.uploadRetries)
        let banner = flags.value(DemoFlags.bannerText)
        let theme = flags.value(DemoFlags.theme)
        let diagnostics = flags.recordedDiagnostics()
        let rejected = lockedFlags.setLocalOverride(id: "banner_text", value: .string("nope"))

        var facts = [
            "cache layer only: upload_retries=\(cachedRetries), banner_text=\"\(cachedBanner)\"",
            "refresh() → \(String(describing: refresh.value)), cache writes = \(cache.writes)",
            "new_onboarding = \(onboarding) (remote beats default)",
            "upload_retries = \(retries) (remote sent a String → fell through to the cache)",
            "banner_text = \"\(banner)\" (debug override beats remote)",
            "app_theme = \(theme.rawValue) (remote enum)",
            "diagnostics = \(diagnostics.map { "\($0.flagID):\($0.origin)/\($0.reason)" })",
            "overrides = \(flags.describeOverrides())",
            "release-mode lock: setLocalOverride → \(rejected)",
        ]
        facts.append("lockedFlags.value(banner_text) = \"\(lockedFlags.value(DemoFlags.bannerText))\" (override refused, nothing changed)")

        var overrideRejected = false
        if case let .failure(error) = rejected,
           let flagsError = error as? FlagsError,
           flagsError.kind == .overridesDisabled {
            overrideRejected = true
        }
        let ok = cachedRetries == 5
            && cachedBanner == "hello from cache"
            && onboarding
            && retries == 5
            && banner == "hello from debug override"
            && theme == .dark
            && diagnostics.count == 1
            && overrideRejected
        return ok
            ? .pass("4 layers resolved per id; a wrong-typed value fell through with a diagnostic", facts)
            : .fail("flag precedence did not hold", facts)
    }

    // MARK: - Tier 0

    private final class CannedConfigFetcher: ConfigFetcher {
        let data: Data

        init(_ data: Data) { self.data = data }

        func fetch(_ url: URL) async throws -> Data { data }
    }

    private final class MutableConfigFetcher: ConfigFetcher {
        let payload: () -> Data

        init(payload: @escaping () -> Data) { self.payload = payload }

        func fetch(_ url: URL) async throws -> Data { payload() }
    }

    private final class FixedVersionReader: CurrentVersionReader {
        let versionCode: Int
        let versionName: String

        init(versionCode: Int, versionName: String) {
            self.versionCode = versionCode
            self.versionName = versionName
        }
    }

    private func checkUpdate() async -> CapabilityOutcome {
        var facts: [String] = []
        var remote = 42
        let fetcher = MutableConfigFetcher {
            Data(
                """
                {"versionCode":\(remote),"versionName":"0.\(remote).0","app_store_id":"123456789",
                 "release_notes":"Faster matrix.","force":false}
                """.utf8
            )
        }
        let skipped = InMemorySkippedVersionStore()
        let policyStore = InMemoryAutoCheckStore()
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let day = 86_400.0
        let policy = AutoCheckPolicy(store: policyStore, now: { now })
        let checker = UpdateChecker(
            configURL: URL(string: "https://demo.invalid/update.json")!,
            fetcher: fetcher,
            currentVersionReader: FixedVersionReader(versionCode: 41, versionName: "0.1.0"),
            skippedVersionStore: skipped,
            autoCheckPolicy: policy
        )

        let first = await checker.check()
        facts.append("check() with remote 42 vs local 41 → \(first)")
        checker.skipVersion(42)
        let afterSkip = await checker.check()
        facts.append("skipVersion(42) then check() → \(afterSkip)")
        remote = 43
        let newer = await checker.check()
        facts.append("remote bumped to 43 → \(newer) (a strictly newer build still prompts)")

        let throttleFirst = policy.shouldAutoCheck()
        policy.markChecked()
        let throttleSameDay = policy.shouldAutoCheck()
        now = now.addingTimeInterval(day)
        let throttleNextDay = policy.shouldAutoCheck()
        now = now.addingTimeInterval(-3 * day)
        let throttleAfterRollback = policy.shouldAutoCheck(now: now)
        facts.append("throttle: first=\(throttleFirst) sameDay=\(throttleSameDay) nextDay=\(throttleNextDay) clockRollback=\(throttleAfterRollback)")

        let codeCompare = VersionCompare.isNewer(remoteVersionCode: 42, currentVersionCode: 41)
        let dotted = VersionCompare.compareDotted("1.10", "1.9")
        facts.append("VersionCompare: 42>41=\(codeCompare), compareDotted(\"1.10\",\"1.9\")=\(dotted) (numeric, not lexical)")

        var firstAvailable = false
        if case .available = first { firstAvailable = true }
        var skippedBecomesUpToDate = false
        if case .upToDate = afterSkip { skippedBecomesUpToDate = true }
        var newerStillPrompts = false
        if case .available = newer { newerStillPrompts = true }

        let ok = firstAvailable && skippedBecomesUpToDate && newerStillPrompts
            && throttleFirst && !throttleSameDay && throttleNextDay && throttleAfterRollback
            && codeCompare && dotted == 1
        return ok
            ? .pass("versionCode compare, skip-a-version and the day throttle all held", facts)
            : .fail("update decision logic did not hold", facts)
    }

    private func checkLog() async -> CapabilityOutcome {
        // `flushBlocking` must not run on the UI thread; the whole pipeline runs off-main.
        let lab = await Task.detached { LogLab.run() }.value
        return CapabilityOutcome(
            status: lab.ok ? .pass : .fail,
            detail: lab.ok ? lab.summary : (lab.failures.first ?? lab.summary),
            facts: lab.lines
        )
    }

    private func checkBackup() async -> CapabilityOutcome {
        let lab = await BackupLab.run()
        return CapabilityOutcome(
            status: lab.ok ? .pass : .fail,
            detail: lab.ok ? lab.summary : (lab.failures.first ?? lab.summary),
            facts: lab.lines
        )
    }

    private func download(_ server: DemoHTTPServer?) async -> CapabilityOutcome {
        guard let server else { return .fail("loopback server did not start") }
        let lab = await DownloadLab.run(server: server)
        return CapabilityOutcome(
            status: lab.ok ? .pass : .fail,
            detail: lab.ok ? lab.summary : (lab.failures.first ?? lab.summary),
            facts: lab.lines
        )
    }

    private func safeModeRow() -> CapabilityOutcome {
        let lab = SafeModeLab.run()
        return CapabilityOutcome(
            status: lab.ok ? .pass : .fail,
            detail: lab.ok ? lab.summary : (lab.failures.first ?? lab.summary),
            facts: lab.lines
        )
    }

    // MARK: - i18n

    private func checkI18n() async -> CapabilityOutcome {
        let resolver = LanguageResolver(supported: ["en", "zh-Hans", "ja"], defaultTag: "en")
        let matched = resolver.resolve(systemPreferences: ["ja-JP", "en-US"], override: nil)
        let fellBack = resolver.resolve(systemPreferences: ["fr-FR"], override: nil)
        let overridden = resolver.resolve(systemPreferences: ["ja-JP"], override: "zh-Hans")
        let rejected = resolver.resolve(systemPreferences: ["ja-JP"], override: "klingon")
        let chain = resolver.fallbackChain(systemPreferences: ["fr-FR", "zh-Hans-CN"], override: nil)

        // The host-side facade: a stored override plus an applier, over an injected store.
        let store = InMemoryLanguageStore()
        let preference = LanguagePreference(
            supported: ["en", "zh-Hans", "ja"],
            defaultTag: "en",
            store: store,
            applier: NoOpLanguageApplier(),
            systemPreferences: { ["en-US"] }
        )
        let loadedBefore = await preference.load()
        let accepted = await preference.setOverride("ja")
        let afterOverride = preference.currentValue
        let refused = await preference.setOverride("klingon")

        let en = LanguageTag(raw: "en")!
        let ja = LanguageTag(raw: "ja")!
        let arabic = LanguageTag(raw: "ar")!
        let german = LanguageTag(raw: "de")!
        let decimal = LocaleFormatter.formatDecimal(Decimal(string: "1234.5")!, tag: en)
        let germanDecimal = LocaleFormatter.formatDecimal(Decimal(string: "1234.5")!, tag: german)
        let pattern = LocaleFormatter.dateFormatPattern(.shortDate, tag: ja)
        let rtl = RightToLeft.isRightToLeft(arabic)
        let ltr = RightToLeft.isRightToLeft(en)

        var facts: [String] = [
            "resolve(ja-JP, en-US) → \(matched.tag.raw) (\(matched.source))",
            "resolve(fr-FR) → \(fellBack.tag.raw) (\(fellBack.source)) — unsupported falls back to the default",
            "resolve(ja-JP, override zh-Hans) → \(overridden.tag.raw) (\(overridden.source))",
            "resolve(ja-JP, override klingon) → \(rejected.tag.raw) (\(rejected.source)) — an unusable override is ignored",
            "fallbackChain(fr-FR, zh-Hans-CN) → \(chain)",
            "preference.load() → \(loadedBefore.tag.raw) (\(loadedBefore.source))",
            "setOverride(ja) → \(accepted.value != nil) ; currentValue = \(afterOverride.tag.raw) (\(afterOverride.source)) ; store = \(store.snapshot ?? "nil")",
            "setOverride(klingon) → \(refused) ; currentValue still \(preference.currentValue.tag.raw)",
            "formatDecimal(1234.5): en=\(decimal) de=\(germanDecimal)",
            "dateFormatPattern(.short, ja) = \(pattern)",
            "RightToLeft: ar=\(rtl) en=\(ltr)",
        ]
        facts.append("supported tags as parsed: \(resolver.supported.map(\.raw)), rejected at construction: \(resolver.rejectedSupported)")

        let ok = matched.tag.raw == "ja"
            && fellBack.tag.raw == "en"
            && overridden.tag.raw == "zh-Hans"
            && rejected.tag.raw == "ja"
            && afterOverride.tag.raw == "ja"
            && store.snapshot == "ja"
            && refused.value == nil
            && rtl && !ltr
            && decimal != germanDecimal
        return ok
            ? .pass("fallback chain, override store and RTL resolved as documented", facts)
            : .fail("language resolution did not follow the fallback chain", facts)
    }

    // MARK: - permissions

    private func checkPermission() async -> CapabilityOutcome {
        let decision = PermissionDecision()
        let table: [(PermissionStatus, Bool, PermissionAction)] = [
            (.notDetermined, true, .request),
            (.denied, true, .showRationaleThenRequest),
            (.denied, false, .openSettings),
            (.deniedPermanently, true, .openSettings),
            (.restricted, true, .doNothing),
            (.unsupported, false, .doNothing),
            (.granted, true, .doNothing),
            (.limited, false, .doNothing),
        ]
        var facts: [String] = []
        var mismatched = 0
        for (status, canAskAgain, expected) in table {
            let actual = decision.decide(kind: .camera, status: status, canAskAgain: canAskAgain)
            if actual != expected { mismatched += 1 }
            facts.append("\(actual == expected ? "✓" : "✗") \(status.rawValue)/canAsk=\(canAskAgain) → \(actual.rawValue)")
        }

        // Batch: an askable kind must win over a permanently-blocked one.
        let plan = decision.plan(
            for: [.microphone, .camera],
            statuses: [.microphone: .deniedPermanently, .camera: .notDetermined],
            statusesCanAskAgain: [.camera: true]
        )
        let blockedPlan = decision.plan(
            for: [.microphone],
            statuses: [.microphone: .deniedPermanently],
            statusesCanAskAgain: [:]
        )
        facts.append("plan([microphone: deniedPermanently, camera: notDetermined]) → \(plan.rawValue)")
        facts.append("plan([microphone: deniedPermanently]) → \(blockedPlan.rawValue)")

        // Same-kind concurrent ensure must prompt exactly once.
        let gateway = DemoPermissionGateway([.camera: .notDetermined, .microphone: .deniedPermanently])
        let coordinator = PermissionCoordinator(gateway: gateway)
        async let first = coordinator.ensure(PermissionKind.camera)
        async let second = coordinator.ensure(PermissionKind.camera)
        let outcomes = await [first, second]
        let prompts = gateway.promptCount
        facts.append("concurrent ensure(.camera) → \(outcomes.map(\.rawValue)), system prompts = \(prompts)")

        let settingsOutcome = await coordinator.ensure(PermissionKind.microphone)
        let settingsOpened = gateway.settingsOpened
        facts.append("ensure(.microphone) with a permanent denial → \(settingsOutcome.rawValue), settings opened = \(settingsOpened)")

        // Plist self-check: a missing usage description is a launch-time crash on a real device.
        let missing = PermissionKind.missingUsageDescriptionKeys { $0 != "NSCameraUsageDescription" }
        facts.append("missingUsageDescriptionKeys → \(missing) of \(PermissionKind.requiredUsageDescriptionKeys)")
        facts.append("canAskAgain(.notDetermined)=\(SystemPermissionGateway.canAskAgain(for: .notDetermined)), afterPrompt(.denied)=\(SystemPermissionGateway.afterPrompt(.denied).rawValue)")

        let ok = mismatched == 0
            && plan == .request
            && blockedPlan == .openSettings
            && prompts == 1
            && outcomes.allSatisfy { $0 == .granted }
            && settingsOutcome == .openedSettings
            && settingsOpened == 1
            && missing == ["NSCameraUsageDescription"]
        return ok
            ? .pass("7×2 decision table, batch precedence, single prompt, plist self-check", facts)
            : .fail("permission decision table or coordinator single-flight did not hold", facts)
    }

    // MARK: - integrity

    /// Runs the real self-check against this binary.
    ///
    /// What this row can and cannot prove on a simulator — measured, not assumed:
    ///
    /// `run-demo.sh` hand-assembles the `.app` around an SPM binary whose *signature* is ad-hoc
    /// (`codesign -dv`: `Signature=adhoc`, `TeamIdentifier=not set`). The identity is still readable:
    /// Xcode writes the build's entitlements into the binary's `__TEXT,__entitlements` section, so
    /// `application-identifier` and the team id are really there on a machine with a signing account
    /// (`87K75YWRC3.demo.SanatoDemo` on the machine this was written on). Hand re-signing the bundle
    /// with `codesign --entitlements` is *not* an option — it makes `simctl launch` fail.
    ///
    /// So `signature` is `.match` when the identity is readable and `.unknown` when it is not (a
    /// machine without a signing team). Both branches are asserted: what is never allowed is an
    /// unreadable identity reporting `.match`, or a *readable* one failing to contradict a wrong
    /// expectation — the latter is what proves the comparison runs on real `SecCode`/Mach-O data
    /// rather than on the injected fakes the unit tests use.
    private func checkIntegrity() -> CapabilityOutcome {
        var facts: [String] = []
        let prober = SystemIntegrityProber()
        let identity = prober.signingFacts()
        let bundleID = Bundle.main.bundleIdentifier ?? "io.sanato.demo"

        facts.append("bundle identifier = \(bundleID)")
        if let identity {
            facts.append("signed identity: team=\(identity.teamIdentifier ?? "nil") certs=\(identity.certificateDigests.count) appID=\(identity.applicationIdentifier ?? "nil")")
        } else {
            facts.append("signed identity: none readable (ad-hoc / unsigned build)")
        }

        // ① The identity this binary actually claims, compared against itself.
        let readableTeam = identity?.teamIdentifier.flatMap { $0.isEmpty ? nil : $0 }
        let readableCerts = identity?.certificateDigests ?? []
        let selfExpectation: SigningExpectation
        if let readableTeam {
            selfExpectation = .teamIdentifier(readableTeam, bundleIdentifier: bundleID)
        } else if !readableCerts.isEmpty {
            selfExpectation = .certificateDigests(readableCerts, bundleIdentifier: bundleID)
        } else {
            selfExpectation = .teamIdentifier("DEMO000000", bundleIdentifier: bundleID)
        }
        let report = Integrity.check(selfExpectation)
        facts.append("self expectation = \(selfExpectation.requirement) bundleID=\(selfExpectation.bundleIdentifier)")
        facts.append("signature = \(report.signature)")
        facts.append("rootConfidence = \(report.rootConfidence.rawValue), signals = \(report.signals.count) \(report.signals.map(\.id))")
        facts.append("isDebuggable = \(report.isDebuggable), installerPackageName = \(String(describing: report.installerPackageName))")

        // ② A readable identity must contradict a wrong bundle id — the substitution check.
        let wrongBundle = Integrity.check(.teamIdentifier(readableTeam ?? "DEMO000000", bundleIdentifier: "com.example.not-this-app"))
        facts.append("wrong bundle id → \(wrongBundle.signature)")

        // ③ A wrong team must be caught too, when a team is readable at all.
        let wrongTeam = identity.map { SignatureVerifier.verify($0, against: .teamIdentifier("ZZZZZ99999", bundleIdentifier: bundleID)) }
        facts.append("wrong team → \(String(describing: wrongTeam))")

        // ④ A half-configured expectation is `.unknown`, never `.match`.
        let incomplete = Integrity.check(.teamIdentifier("", bundleIdentifier: ""))
        facts.append("incomplete expectation → \(incomplete.signature)")

        // ⑤ The report agrees with the pure evaluator it was built from.
        let observation = IntegrityObservation.collect(using: prober)
        let recount = JailbreakEvaluator.confidence(for: JailbreakEvaluator.signals(for: observation))
        facts.append("independent re-evaluation of the probes → \(recount.rawValue)")

        let identityIsReadable = readableTeam != nil || !readableCerts.isEmpty
        let selfVerdictOK = identityIsReadable ? (report.signature == .match) : {
            if case .unknown = report.signature { return true }
            return false
        }()
        let wrongBundleCaught = {
            if case .mismatch = wrongBundle.signature { return true }
            return false
        }()
        let wrongTeamCaught = wrongTeam.map { state in
            if case .mismatch = state { return true }
            return false
        } ?? true
        let incompleteIsUnknown = {
            if case .unknown = incomplete.signature { return true }
            return false
        }()
        let confidenceMatchesRecount = report.rootConfidence == recount
        // An unreadable identity must be *visible* in `signals`, not just absent from `.match`.
        let signatureSignalOK = identityIsReadable
            ? !report.signals.contains { $0.id == IntegritySignalID.signatureUnknown }
            : report.signals.contains { $0.id == IntegritySignalID.signatureUnknown }
        let compromisedRuleHolds: Bool = {
            let expected: Bool = {
                if case .mismatch = report.signature { return true }
                return report.rootConfidence == .strong
            }()
            return report.isCompromised == expected
        }()

        let ok = selfVerdictOK && wrongBundleCaught && wrongTeamCaught && incompleteIsUnknown
            && confidenceMatchesRecount && compromisedRuleHolds && report.installerPackageName == nil
            && signatureSignalOK

        let summary = "signature=\(report.signature) root=\(report.rootConfidence.rawValue) "
            + "signals=\(report.signals.count) identity=\(identityIsReadable ? "readable" : "ad-hoc/unknown")"
        return ok
            ? .pass(summary, facts)
            : .fail("integrity invariants did not hold (selfOK=\(selfVerdictOK) wrongBundle=\(wrongBundleCaught) wrongTeam=\(wrongTeamCaught) incomplete=\(incompleteIsUnknown))", facts)
    }

    // MARK: - Tier 3 and tooling
    private func authNetBridge(_ server: DemoHTTPServer?) async -> CapabilityOutcome {
        guard let server else { return .fail("loopback server did not start") }
        let lab = await AuthNetBridgeLab.run(server: server)
        return CapabilityOutcome(
            status: lab.ok ? .pass : .fail,
            detail: lab.ok ? lab.summary : (lab.failures.first ?? lab.summary),
            facts: lab.lines
        )
    }

    private func netTelemetryBridge(_ server: DemoHTTPServer?) async -> CapabilityOutcome {
        guard let server else { return .fail("loopback server did not start") }
        let lab = await NetTelemetryBridgeLab.run(server: server)
        return CapabilityOutcome(
            status: lab.ok ? .pass : .fail,
            detail: lab.ok ? lab.summary : (lab.failures.first ?? lab.summary),
            facts: lab.lines
        )
    }

    /// The decrypt CLI is an executable target: the app cannot run it, and pretending otherwise
    /// would be the one dishonest row in the matrix. `run-demo.sh` builds it, runs it against the
    /// shared golden fixture on the host, and copies both the binary and its transcript into the
    /// app's Documents so this row can show real evidence next to the documented flag list.
    private func checkTool() -> CapabilityOutcome {
        var facts: [String] = []
        let documents = DemoPaths.documents
        let candidates = [
            documents.appendingPathComponent("logkit-decrypt"),
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("logkit-decrypt"),
        ]
        var found: String?
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: candidate.path)
            let size = (attributes?[.size] as? Int) ?? 0
            found = "\(candidate.lastPathComponent) (\(size) B) at \(candidate.path)"
        }
        facts.append("binary: \(found ?? "not shipped with the app bundle")")

        let evidenceURL = documents.appendingPathComponent("logkit-decrypt-evidence.txt")
        if let evidence = try? String(contentsOf: evidenceURL, encoding: .utf8) {
            facts.append(contentsOf: evidence.split(separator: "\n").map(String.init).suffix(6))
        } else {
            facts.append("host transcript: not copied into Documents (run-demo.sh does this)")
        }
        facts.append("flags: --private-key (PEM or 64-hex) --in (file|dir) --out --json --verify-seq --strict")
        facts.append("exit codes: 0 ok / 1 usage / 2 key mismatch / 3 unsupported or unusable header / 4 seq failed")
        facts.append("iOS writes the same LKF1 bytes as Android; ios/Tests/Fixtures holds both directions")

        return .skipped(
            "executable tool target — cannot execute inside the app; binary and host transcript checked instead",
            facts
        )
    }
}
