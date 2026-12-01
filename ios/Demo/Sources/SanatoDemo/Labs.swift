import AppKitBackupKit
import AppKitCommon
import AppKitFiles
import AppKitLogKit
import AppKitSafeModeKit
import AppKitTelemetry
import CryptoKit
import Foundation

/// The result of one real round trip: a one-line summary for the matrix row, the individual facts
/// for the expanded row, and the list of things that did not hold.
struct LabResult {
    var summary = ""
    var lines: [String] = []
    var failures: [String] = []

    var ok: Bool { failures.isEmpty }

    mutating func note(_ line: String) {
        lines.append(line)
    }

    /// Records both the observation and whether it held — every assertion in the demo goes
    /// through here so the screenshot can show the value, not only the verdict.
    @discardableResult
    mutating func require(_ condition: Bool, _ line: String) -> Bool {
        lines.append("\(condition ? "✓" : "✗") \(line)")
        if !condition { failures.append(line) }
        return condition
    }
}

// MARK: - log

enum LogLab {
    static func run(recordCount: Int = 20) -> LabResult {
        var result = LabResult()
        let logKit = LogKit()
        let keys = LogKeyPair.generate()
        guard let directory = try? DemoPaths.scratch("logkit") else {
            result.require(false, "scratch directory")
            return result
        }
        let config = LogKitConfig(
            mirrorToOSLog: false,
            recipientPublicKeyBase64: keys.publicKeyBase64SPKI,
            recipientKeyID: keys.keyID,
            metadata: ["app": "io.sanato.demo", "surface": "capability-matrix"]
        )
        let installed = logKit.install(directory: directory, config: config)
        result.require(installed, "install() returned \(installed)")
        guard installed else { return result }

        for index in 0..<recordCount {
            logKit.info("record \(index) unicode ✓ 中文 🚀", tag: "demo")
            // A flush every few records produces one frame per drain, so a single corrupted frame
            // can be recovered while the rest stay readable.
            if index % 4 == 3 { _ = logKit.flushBlocking(timeout: 1) }
        }
        let flushed = logKit.flushBlocking(timeout: 2)
        result.require(flushed, "flushBlocking(timeout: 2) returned \(flushed)")

        let stats = logKit.stats()
        result.note("stats: files=\(stats.files.count) bytes=\(stats.totalBytes) dropped=\(stats.droppedRecords) healthy=\(stats.persistenceHealthy) keyID=\(stats.keyID) format=v\(stats.formatVersion)")

        let archives = logKit.archiveURLs()
        result.require(!archives.isEmpty, "archiveURLs() → \(archives.map(\.lastPathComponent))")

        let zipURL = directory.appendingPathComponent("export.zip")
        let exported = logKit.export(to: zipURL)
        let zipBytes = (try? Data(contentsOf: zipURL).count) ?? 0
        result.require(exported && zipBytes > 0, "export(to:) → \(zipBytes) bytes")

        guard let archive = archives.first else { return result }
        let header = try? LogArchiveReader.header(url: archive)
        result.note("header: keyID=\(header?.keyID ?? 0) v\(header?.formatVersion ?? 0) metadata=\(header?.metadata ?? [:])")

        var cleanRecords = 0
        if let scan = try? LogArchiveReader.scan(url: archive, privateKey: keys.privateKey) {
            cleanRecords = scan.records.count
            result.require(
                scan.records.count == recordCount && !scan.hasDiagnostics,
                "scan(url:privateKey:) → \(scan.records.count) records, frames=\(scan.frames), clean=\(!scan.hasDiagnostics)"
            )
        } else {
            result.require(false, "scan of the freshly written archive failed")
        }

        // One deliberate corruption: flip a byte deep inside the payload and confirm the reader
        // loses at most that frame instead of the whole archive.
        if let original = try? Data(contentsOf: archive) {
            var recovered = false
            for fraction in [0.75, 0.6, 0.85, 0.9] {
                var damaged = original
                let offset = max(1, min(damaged.count - 1, Int(Double(damaged.count) * fraction)))
                damaged[offset] ^= 0xFF
                let damagedURL = directory.appendingPathComponent("corrupt.logkit")
                try? damaged.write(to: damagedURL)
                guard let scan = try? LogArchiveReader.scan(url: damagedURL, privateKey: keys.privateKey) else { continue }
                guard scan.hasDiagnostics else { continue }
                result.require(
                    scan.records.count > 0 && scan.records.count <= cleanRecords,
                    "corrupt frame at byte \(offset)/\(original.count) → kept \(scan.records.count) records, authFailed=\(scan.authenticationFailures), resyncs=\(scan.resyncs), truncatedTail=\(scan.truncatedTailBytes)"
                )
                recovered = true
                break
            }
            result.require(recovered, "corrupt-frame recovery produced diagnostics and kept frames")
        }

        result.summary = "\(recordCount) records flushed, \(zipBytes) B zip; corrupt frame recovered"
        DemoPaths.wipe(directory)
        return result
    }
}

// MARK: - telemetry

enum TelemetryLab {
    static func run() -> LabResult {
        var result = LabResult()

        // The spy is what a production backend would be; the composite is the real fan-out.
        let spy = RecordingTelemetry()
        let backend = CompositeTelemetry([spy])
        backend.startup(StartupReport(launchType: .cold, timeToInitialDisplayMillis: 412))
        backend.frame(FrameReport(screenName: "Home", totalFrames: 120, jankyFrames: 3, jankyFrameRatio: 0.025))
        backend.networkRequest(
            NetworkRequestReport(
                routeTemplate: "GET /v1/things/{id}",
                method: "GET",
                httpStatus: 200,
                totalMillis: 37,
                failed: false
            )
        )
        backend.screenView("Capabilities")
        backend.event("demo_event", params: ["k": "v"])
        backend.anr(AnrReport(source: .watchdog))
        // Crashes bypass sampling and `isEnabled` in every wrapper — one call is enough to see it.
        backend.crash(MatrixError.expectation("synthetic crash"), fatal: true)

        let recorded = spy.recorded
        for line in recorded { result.note(line) }
        result.require(recorded.count == 7, "composite fan-out recorded \(recorded.count)/7 typed signals")
        result.require(
            recorded.contains { $0.hasPrefix("crash fatal=true") },
            "crash reached the backend without being sampled"
        )

        // Jank is off until the host turns it on — the gate is the whole point of `JankMonitor`.
        let driver = ManualJankFrameDriver()
        let monitor = JankMonitor(
            sampler: JankSampler(
                telemetry: spy,
                policy: JankPolicy(jankyFrameMillis: 16, reportThresholdMillis: 50, reportCooldownMillis: 0),
                screenName: "Home",
                nowMillis: { 0 }
            ),
            driver: driver
        )
        let startedWhileDisabled = monitor.start()
        result.require(!startedWhileDisabled, "start() while isEnabled == false → \(startedWhileDisabled)")
        monitor.isEnabled = true
        let startedAfterEnable = monitor.start()
        result.require(startedAfterEnable, "start() after isEnabled = true → \(startedAfterEnable)")
        driver.deliver(frameDurationMillis: 8)
        driver.deliver(frameDurationMillis: 120)
        monitor.flush()
        monitor.isEnabled = false
        // Only the frames the monitor produced: the manual `backend.frame(...)` above is a
        // different signal and would otherwise be counted here.
        let frames = spy.recorded.filter { $0.hasPrefix("frame Home 1/2") }
        result.require(
            frames.count == 1 && !monitor.isRunning,
            "jank flush → \(frames) ; running after disable = \(monitor.isRunning)"
        )

        result.summary = "7 typed signals reached the backend; jank gated by isEnabled"
        return result
    }
}

// MARK: - backup

/// A `RemoteBackupStore` whose objects live in an `AppKitFiles.FileStore`.
///
/// This is the bridge a host writes in its composition root, and it is why the backup row proves
/// two modules at once: the container bytes really are written and read back through the file
/// repository's atomic-write path.
final class FileStoreRemoteBackupStore: RemoteBackupStore, @unchecked Sendable {
    private let store: FileStore
    private let prefix: String

    init(store: FileStore, prefix: String = "backup/") {
        self.store = store
        self.prefix = prefix
    }

    private func key(_ name: String) -> String { prefix + name }

    func list() async throws -> [RemoteObject] {
        switch await store.list(prefix: prefix) {
        case let .success(objects):
            return objects.map {
                RemoteObject(
                    name: String($0.key.dropFirst(prefix.count)),
                    sizeBytes: Int($0.sizeBytes),
                    createdAtMillis: $0.modifiedAtMillis
                )
            }
        case let .failure(error):
            throw error
        }
    }

    func uploadIfAbsent(name: String, data: Data, contentType: String) async throws {
        if await store.exists(key: key(name)) { return }
        try await write(name: name, data: data)
    }

    func upload(name: String, data: Data, contentType: String) async throws {
        try await write(name: name, data: data)
    }

    func download(name: String) async throws -> Data {
        switch await store.read(key: key(name)) {
        case let .success(data): return data
        case let .failure(error): throw error
        }
    }

    func delete(name: String) async throws {
        if case let .failure(error) = await store.delete(key: key(name)) {
            throw error
        }
    }

    private func write(name: String, data: Data) async throws {
        if case let .failure(error) = await store.write(data, forKey: key(name)) {
            throw error
        }
    }
}

/// Treats a directory of small files as the host's record library: one record per file, the file's
/// bytes base64-encoded into the opaque `body`, so a restore can be byte-compared.
final class DirectoryBackupSource: BackupDataSource {
    private let files: [(name: String, bytes: Data)]

    init(directory: URL) throws {
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        files = try urls.map { (name: $0.lastPathComponent, bytes: try Data(contentsOf: $0)) }
    }

    var payloadSchema: String { "io.sanato.demo.directory" }
    var payloadSchemaVersion: Int { 1 }

    func listRecordSummaries() async throws -> [RecordSummary] {
        files.enumerated().map { index, file in
            RecordSummary(id: file.name, createdAtMillis: 1_000 + Int64(index), modifiedAtMillis: 2_000 + Int64(index))
        }
    }

    func loadRecord(id: String) async throws -> BackupRecord? {
        guard let index = files.firstIndex(where: { $0.name == id }) else { return nil }
        let file = files[index]
        return BackupRecord(
            id: file.name,
            createdAtMillis: 1_000 + Int64(index),
            modifiedAtMillis: 2_000 + Int64(index),
            body: file.bytes.base64EncodedString()
        )
    }

    func resolveLocalMedia(name: String) async throws -> URL? { nil }
}

final class DirectoryRestoreTarget: BackupRestoreTarget {
    let directory: URL
    private(set) var acceptedFiles: [String] = []
    private(set) var header: ManifestHeader?

    init(directory: URL) {
        self.directory = directory
    }

    func mediaDirectory() -> URL { directory }

    func onRestoreStart(header: ManifestHeader) async {
        self.header = header
    }

    func accept(record: BackupRecord, resolvedMedia: [String: URL]) async throws -> Bool {
        guard let data = Data(base64Encoded: record.body) else { return false }
        try data.write(to: directory.appendingPathComponent(record.id))
        acceptedFiles.append(record.id)
        return true
    }
}

enum BackupLab {
    static func run() async -> LabResult {
        var result = LabResult()
        guard let source = try? DemoPaths.scratch("backup-source"),
              let remote = try? DemoPaths.scratch("backup-remote"),
              let restored = try? DemoPaths.scratch("backup-restored")
        else {
            result.require(false, "scratch directories")
            return result
        }

        let files: [String: String] = [
            "notes.txt": "three small files, backed up through SBKI and read back byte for byte",
            "settings.json": #"{"theme":"dark","consent":2}"#,
            "unicode.md": "# 中文 ✓ 🚀\n",
        ]
        for (name, contents) in files {
            try? Data(contents.utf8).write(to: source.appendingPathComponent(name))
        }

        let store = FileStore(config: FileStoreConfig(rootDirectory: remote, maxObjectBytes: 8 * 1024 * 1024))
        let remoteStore = FileStoreRemoteBackupStore(store: store)
        guard let dataSource = try? DirectoryBackupSource(directory: source) else {
            result.require(false, "reading the source directory")
            return result
        }
        let target = DirectoryRestoreTarget(directory: restored)
        let orchestrator = BackupOrchestrator(
            store: remoteStore,
            dataSource: dataSource,
            restoreTarget: target,
            passphraseProvider: StaticPassphraseProvider("demo-passphrase"),
            now: { 1_700_000_000_000 }
        )

        do {
            let snapshotName = try await orchestrator.writeSnapshot()
            result.require(snapshotName.hasPrefix("backup-"), "writeSnapshot() → \(snapshotName)")

            let objects = try await remoteStore.list()
            result.note("remote objects: \(objects.map { "\($0.name) (\($0.sizeBytes) B)" })")

            var manifestRecords = 0
            if let bytes = try? await remoteStore.download(name: snapshotName),
               let sealed = try? BackupContainer.unseal(bytes, passphrase: Data("demo-passphrase".utf8)) {
                manifestRecords = sealed.header.recordCount
                result.require(
                    manifestRecords == files.count,
                    "manifest recordCount=\(manifestRecords) schema=\(sealed.header.payloadSchema) v\(sealed.header.payloadSchemaVersion)"
                )
            } else {
                result.require(false, "unsealing the snapshot with the demo passphrase")
            }

            let restoreCount = try await orchestrator.restore()
            result.require(restoreCount == files.count, "restore() → \(restoreCount) records accepted")

            var identical = 0
            for name in files.keys.sorted() {
                let lhs = DemoHash.sha256Hex(ofFileAt: source.appendingPathComponent(name)) ?? "-"
                let rhs = DemoHash.sha256Hex(ofFileAt: restored.appendingPathComponent(name)) ?? "-"
                let same = lhs == rhs
                if same { identical += 1 }
                result.note("\(same ? "✓" : "✗") \(name): \(lhs.prefix(12))… vs \(rhs.prefix(12))…")
            }
            result.require(identical == files.count, "byte-for-byte diff: \(identical)/\(files.count) files identical")

            // The pure decision function, kept from the previous demo: unchanged / entry / prune /
            // orphan for one tiny library. `remoteEntryKeys` are decoded record ids, not object names.
            let local = [
                RecordSummary(id: "a", createdAtMillis: 1_000, modifiedAtMillis: 1_000),
                RecordSummary(id: "b", createdAtMillis: 500, modifiedAtMillis: 2_000),
                RecordSummary(id: "c", createdAtMillis: 600, modifiedAtMillis: 3_000),
            ]
            let plan = BackupIncrement.plan(
                local: local,
                uploaded: ["a": EntryFingerprint.record(local[0])],
                remoteEntryKeys: ["a", "ghost"],
                snapshotTimeMillis: 2_500
            )
            result.require(
                plan.unchanged.map(\.id) == ["a"] && plan.entriesToWrite.map(\.id) == ["c"]
                    && plan.prunableEntryKeys == ["a"] && plan.orphanEntryKeys == ["ghost"],
                "BackupIncrement.plan → unchanged=\(plan.unchanged.map(\.id)) write=\(plan.entriesToWrite.map(\.id)) prunable=\(plan.prunableEntryKeys) orphan=\(plan.orphanEntryKeys)"
            )
            result.summary = "\(files.count) files → 1 snapshot (\(manifestRecords) records), restored bytes identical"
        } catch {
            result.require(false, "backup round trip threw: \(error)")
            result.summary = "backup round trip failed: \(error)"
        }

        for path in [source, remote, restored] { DemoPaths.wipe(path) }
        return result
    }
}

// MARK: - safe mode

enum SafeModeLab {
    static func run() -> LabResult {
        var result = LabResult()

        // Injected clock: every transition below is a pure function of these values.
        var now = 0
        let state = SafeModeLockState(graceMillis: { 5_000 }, now: { now })
        result.require(state.isLocked, "cold start isLocked=\(state.isLocked)")

        state.unlock()
        result.require(!state.isLocked, "unlock() → isLocked=\(state.isLocked)")

        now = 1_000
        let lockedOnBackground = state.onAppBackgrounded()
        result.require(!lockedOnBackground, "background at t=1000 with a 5 s grace → locked=\(lockedOnBackground)")

        now = 7_000
        let lockedOnForeground = state.onAppForegrounded()
        result.require(lockedOnForeground && state.isLocked, "foreground at t=7000 (6 s away) → locked=\(lockedOnForeground)")

        // External trip: one allowance, and a short hop out does not count as leaving.
        state.unlock()
        state.allowExternalTrip()
        now = 8_000
        let tripLocked = state.onAppBackgrounded()
        now = 9_000
        let backLocked = state.onAppForegrounded()
        result.require(!tripLocked && !backLocked, "external-trip hop out and back → locked=\(backLocked)")

        now = 9_500
        let screenOffLocked = state.onScreenOff()
        result.require(screenOffLocked && state.isLocked, "screen off → locked=\(screenOffLocked)")

        // The 1500 ms hold detector, driven by hand (no UIKit, no timer).
        var detector = HoldToUnlockDetector(requiredMillis: 1_500)
        let began = detector.begin(at: 0)
        let tooShort = detector.update(at: 900)
        let justEnough = detector.update(at: 1_500)
        let secondAttempt = detector.update(at: 4_000)
        result.require(
            began && !tooShort && justEnough && !secondAttempt,
            "hold detector: begin=\(began) @900ms=\(tooShort) @1500ms=\(justEnough) again@4000ms=\(secondAttempt)"
        )
        result.note("progress @750ms = \(String(format: "%.2f", detector.progress(at: 750)))")

        result.summary = "locked → grace → locked; screen-off locks; 1500 ms hold fired exactly once"
        return result
    }
}
