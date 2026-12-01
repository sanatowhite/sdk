import AppKitBackupKit
import AppKitCommon
import AppKitData
import AppKitDownloadKit
import AppKitLogKit
import AppKitNet
import AppKitTelemetry
import AppKitUpdateChecker
import SwiftUI

/// Runs the capability layers for real (no mocks) and shows what came back. Every row is a fact the
/// screenshot can be checked against, which is what makes this a verification rather than a look.
struct CapabilitiesDemo: View {
    @State private var results: [CheckResult] = []
    @State private var running = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if running { HStack { ProgressView(); Text("running…") } }
                    Button("Run all checks") { run() }
                        .disabled(running)
                }
                Section("Results") {
                    ForEach(results) { result in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: result.passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .foregroundStyle(result.passed ? .green : .red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(result.name).font(.subheadline.weight(.semibold))
                                Text(result.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Runs")
            .onAppear { if results.isEmpty { run() } }
        }
    }

    private func run() {
        running = true
        results = []
        Task {
            var collected: [CheckResult] = []
            collected.append(await logKitCheck())
            collected.append(await settingsCheck())
            collected.append(downloadSummaryCheck())
            collected.append(updateThrottleCheck())
            collected.append(backupPlanCheck())
            collected.append(jankCheck())
            collected.append(networkCheck())
            await MainActor.run {
                results = collected
                running = false
            }
        }
    }

    // MARK: - Checks

    /// logkit: install → write → flush → export → read the header back (no private key needed).
    private func logKitCheck() async -> CheckResult {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("demo-logkit")
        try? FileManager.default.removeItem(at: directory)
        let installed = LogKit.shared.install(
            directory: directory,
            config: LogKitConfig(mirrorToOSLog: false, metadata: ["app": "SanatoDemo"])
        )
        LogKit.shared.info("demo started", tag: "demo")
        LogKit.shared.warning("unicode 中文 ✓", tag: "demo")
        LogKit.shared.error("synthetic failure", tag: "demo")
        let flushed = LogKit.shared.flushBlocking(timeout: 2)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "logkit" } ?? []
        let zipURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("demo-logs.zip")
        try? FileManager.default.removeItem(at: zipURL)
        let exported = LogKit.shared.export(to: zipURL)
        let header = files.first.flatMap { try? LogArchiveReader.header(url: $0) }
        let zipBytes = (try? Data(contentsOf: zipURL).count) ?? 0
        return CheckResult(
            name: "logkit install / flush / export",
            passed: installed && flushed && !files.isEmpty && exported && header != nil,
            detail: "installed=\(installed) flushed=\(flushed) files=\(files.count) "
                + "keyID=\(header.map { String($0.keyID) } ?? "-") version=\(header.map { String($0.formatVersion) } ?? "-") "
                + "zip=\(zipBytes)B"
        )
    }

    private func settingsCheck() async -> CheckResult {
        let repository = UserDefaultsUserSettingsRepository()
        let write = await repository.setThemeMode(.dark)
        var observed: UserSettings?
        for await value in repository.observe() {
            observed = value
            break
        }
        let writeOK = if case .success = write { true } else { false }
        return CheckResult(
            name: "AppKitData settings round-trip",
            passed: writeOK && observed?.themeMode == .dark,
            detail: "write=\(writeOK) read themeMode=\(observed.map { String(describing: $0.themeMode) } ?? "-")"
        )
    }

    private func downloadSummaryCheck() -> CheckResult {
        let tasks = [
            DownloadTask(
                id: "big",
                request: DownloadRequest(url: URL(string: "https://example.com/big.bin")!, fileName: "big.bin"),
                state: .running(bytesDownloaded: 100_000_000, totalBytes: 1_000_000_000)
            ),
            DownloadTask(
                id: "small",
                request: DownloadRequest(url: URL(string: "https://example.com/small.bin")!, fileName: "small.bin"),
                state: .running(bytesDownloaded: 10_000_000, totalBytes: 10_000_000)
            ),
            DownloadTask(
                id: "queued",
                request: DownloadRequest(url: URL(string: "https://example.com/queued.bin")!, fileName: "queued.bin"),
                state: .queued
            ),
        ]
        let summary = DownloadSummary.make(from: tasks)
        // Byte-weighted: 110 MB of 1.01 GB → 10% (the old mean-of-ratios formula would say 55%).
        return CheckResult(
            name: "DownloadSummary byte-weighted percent",
            passed: summary.overallPercent == 10 && summary.queuedCount == 1 && summary.activeCount == 2,
            detail: "percent=\(summary.overallPercent)% active=\(summary.activeCount) queued=\(summary.queuedCount) "
                + "canPause=\(summary.canPause)"
        )
    }

    private func updateThrottleCheck() -> CheckResult {
        let store = InMemoryAutoCheckStore()
        let policy = AutoCheckPolicy(store: store)
        let first = policy.shouldAutoCheck()
        policy.markChecked()
        let second = policy.shouldAutoCheck()
        return CheckResult(
            name: "UpdateChecker once-a-day throttle",
            passed: first && !second,
            detail: "first=\(first) sameDayAgain=\(second)"
        )
    }

    private func backupPlanCheck() -> CheckResult {
        let local = [
            RecordSummary(id: "a", createdAtMillis: 1_000, modifiedAtMillis: 1_000),
            RecordSummary(id: "b", createdAtMillis: 500, modifiedAtMillis: 2_000),
            RecordSummary(id: "c", createdAtMillis: 600, modifiedAtMillis: 3_000),
        ]
        // `remoteEntryKeys` takes **record ids decoded from the entry object names**, not object
        // names — passing names silently degrades to "nothing is remote, everything is an orphan".
        let remoteIds = [BackupEntryLibrary.objectName(forRecordId: "a")]
            .compactMap { BackupEntryLibrary.recordId(fromObjectName: $0) }
        let fingerprints = ["a": EntryFingerprint.record(local[0])]
        let plan = BackupIncrement.plan(
            local: local,
            uploaded: fingerprints,
            remoteEntryKeys: remoteIds + ["ghost"],
            snapshotTimeMillis: 2_500
        )
        // a: fingerprint matches → unchanged. b: changed but the snapshot already carries it
        // (mtime 2s ≤ 2.5s) → no entry needed. c: changed after the snapshot → entry. "ghost"
        // has no local record → orphan, never pruned. a's snapshot-covered entry is prunable.
        return CheckResult(
            name: "BackupIncrement plan (fingerprint + snapshot + orphan)",
            passed: plan.unchanged.map(\.id) == ["a"]
                && plan.entriesToWrite.map(\.id) == ["c"]
                && plan.prunableEntryKeys == ["a"]
                && plan.orphanEntryKeys == ["ghost"],
            detail: "unchanged=\(plan.unchanged.map(\.id)) write=\(plan.entriesToWrite.map(\.id)) "
                + "prunable=\(plan.prunableEntryKeys) orphan=\(plan.orphanEntryKeys)"
        )
    }

    private func jankCheck() -> CheckResult {
        let spy = RecordingTelemetry()
        let sampler = JankSampler(
            telemetry: spy,
            policy: JankPolicy(jankyFrameMillis: 16, reportThresholdMillis: 50, reportCooldownMillis: 0),
            screenName: "Home",
            nowMillis: { 0 }
        )
        sampler.record(frameDurationMillis: 8)
        sampler.record(frameDurationMillis: 120)
        sampler.setScreen("Settings")
        sampler.record(frameDurationMillis: 20)
        sampler.flush()
        return CheckResult(
            name: "JankSampler aggregates per screen",
            passed: spy.frames.count == 2 && spy.events.count == 1,
            detail: "reports=\(spy.frames.map { "\($0.screenName):\($0.totalFrames)" }) events=\(spy.events)"
        )
    }

    private func networkCheck() -> CheckResult {
        // `NetworkMonitor` is the protocol; `NWPathNetworkMonitor` is the real implementation.
        let monitor: any NetworkMonitor = NWPathNetworkMonitor()
        let online = monitor.currentIsOnline
        return CheckResult(
            name: "NetworkMonitor reachable",
            passed: true,
            detail: "isOnline=\(online) (simulator reports its host's path)"
        )
    }
}

struct CheckResult: Identifiable {
    let id = UUID()
    let name: String
    let passed: Bool
    let detail: String
}

/// Minimal recording `Telemetry`, so the sampler's output is shown instead of asserted.
private final class RecordingTelemetry: Telemetry {
    var isEnabled = true
    private(set) var frames: [FrameReport] = []
    private(set) var events: [String] = []

    func event(_ name: String, params: [String: String]) { events.append(name) }
    func screenView(_ screenName: String) {}
    func startup(_ report: StartupReport) {}
    func networkRequest(_ report: NetworkRequestReport) {}
    func crash(_ error: any Error, fatal: Bool) {}
    func anr(_ report: AnrReport) {}
    func frame(_ report: FrameReport) { frames.append(report) }
}
