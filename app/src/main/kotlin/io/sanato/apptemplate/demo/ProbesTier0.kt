package io.sanato.apptemplate.demo

import android.content.Context
import io.sanato.appkit.backup.core.PassphraseProvider
import io.sanato.appkit.backup.remote.BackupOrchestrator
import io.sanato.appkit.core.files.FileStore
import io.sanato.appkit.core.files.FileStoreConfig
import io.sanato.appkit.download.DownloadRequest
import io.sanato.appkit.download.DownloadState
import io.sanato.appkit.permissionkit.AndroidPermissionGateway
import io.sanato.appkit.permissionkit.PermissionAction
import io.sanato.appkit.permissionkit.PermissionCoordinator
import io.sanato.appkit.permissionkit.PermissionKind
import io.sanato.appkit.permissionkit.PermissionRequester
import io.sanato.appkit.permissionkit.PermissionStatus
import io.sanato.appkit.safemode.SafeMode
import io.sanato.apptemplate.R
import io.sanato.logkit.LogKit
import io.sanato.updatechecker.UpdateChecker
import io.sanato.updatechecker.UpdateResult
import io.sanato.updatechecker.VersionCompare
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import java.io.File

/**
 * Tier 0 probes: the standalone `*kit` modules plus `:sdk-bom`. These are the ones with no Hilt
 * wiring at all, so each probe is the only evidence that they work in a real app.
 */
internal suspend fun DemoDeps.tier0Probes(): List<CapabilityRow> =
    listOf(
        rowOf("update", probe { probeUpdate() }),
        rowOf("log", probe { probeLog() }),
        rowOf("backup", probe { probeBackup() }),
        rowOf("download", probe { probeDownload() }),
        rowOf("safemode", probe { probeSafeMode() }),
        rowOf("permissions", probe { probePermissions() }),
        rowOf("sdk-bom", probe { probeSdkBom() }),
    )

private suspend fun DemoDeps.probeUpdate(): ProbeResult {
    // The module keeps its skip/throttle state in its own SharedPreferences; clearing it is what
    // makes this row produce the same result on the 2nd, 3rd and 50th run of the demo.
    context
        .getSharedPreferences("io.sanato.updatechecker.prefs", Context.MODE_PRIVATE)
        .edit()
        .clear()
        .commit()

    val current = buildInfo.versionCode
    server.updateVersionCode = current + 2
    server.updateVersionName = "99.0.0"
    val checker = UpdateChecker(context, "${server.baseUrl}/update.json")

    val info =
        when (val result = checker.check()) {
            is UpdateResult.Available -> result.info
            else -> throw AssertionError("expected Available from the loopback config, got $result")
        }
    expect(info.versionCode == current + 2) { "expected versionCode ${current + 2}, got ${info.versionCode}" }
    expect(VersionCompare.isNewerVersion(info.versionCode, current)) { "a newer version must compare newer" }
    expect(!VersionCompare.isNewerVersion(current, info.versionCode)) { "an older version must not compare newer" }

    checker.skipVersion(info.versionCode)
    val afterSkip = checker.check()
    expect(afterSkip is UpdateResult.UpToDate) { "a skipped version must not be offered again, got $afterSkip" }

    expect(!UpdateChecker.shouldAutoCheck(context)) {
        "the day throttle must suppress a second auto-check on the same day"
    }

    return pass(
        "loopback v${info.versionName} (code ${info.versionCode} > $current) → Available; " +
            "skip → UpToDate; same-day auto-check suppressed; version compare both directions",
    )
}

private suspend fun DemoDeps.probeLog(): ProbeResult {
    expect(LogKit.isInstalled()) { ":logkit was not installed at startup" }
    val before = LogKit.stats().nextSequence

    repeat(LOG_RECORDS) { index -> LogKit.i("demo", "capability record $index") }
    expect(LogKit.flushBlocking(FLUSH_TIMEOUT_MILLIS)) { "LogKit.flushBlocking timed out" }

    val stats = LogKit.stats()
    expect(stats.persistenceHealthy) { "the writer reported an unhealthy persistence layer" }
    expect(stats.files.isNotEmpty()) { "20 records produced no archive" }
    expect(stats.nextSequence >= before + LOG_RECORDS) {
        "expected at least ${before + LOG_RECORDS} records accepted, got ${stats.nextSequence}"
    }

    val export = File(dir("log"), "logkit-export.zip")
    expect(LogKit.export(export)) { "LogKit.export returned false" }
    expect(export.length() > 0) { "the export zip is empty" }

    // A hand-crafted corrupt frame in the same directory the writer scans: the SDK must keep
    // working (healthy writer, export still succeeds, sequence keeps moving) and drop nothing else.
    val logDirectory = File(application.filesDir, "logkit")
    val corrupt = File(logDirectory, CORRUPT_FRAME_NAME)
    corrupt.writeBytes(byteArrayOf(0x00, 0x11, 0x22, 0x33, 0x7F, 0x00, 0x55, 0x66))
    val afterCorrupt = LogKit.stats()
    expect(afterCorrupt.persistenceHealthy) { "a foreign corrupt file broke the writer" }
    val exportAfterCorrupt = File(dir("log"), "logkit-export-corrupt.zip")
    expect(LogKit.export(exportAfterCorrupt)) { "export failed once a corrupt frame was present" }

    LogKit.i("demo", "record written after the corrupt frame")
    expect(LogKit.flushBlocking(FLUSH_TIMEOUT_MILLIS)) { "flush after the corrupt frame timed out" }
    expect(LogKit.stats().nextSequence > stats.nextSequence) { "the writer stopped accepting records" }
    corrupt.delete()
    expect(LogKit.stats().files.none { it.name == CORRUPT_FRAME_NAME }) { "the corrupt file was not cleaned up" }

    return pass(
        "20 records → flush (healthy); ${stats.files.size} archive(s) ${stats.totalBytes} B; " +
            "export ${export.length()} B; survived a corrupt frame, seq still advancing",
    )
}

private suspend fun DemoDeps.probeBackup(): ProbeResult {
    val mediaBytes = ByteArray(512) { index -> index.toByte() }
    val media = File(dir("backup-src"), "voice.m4a").apply { writeBytes(mediaBytes) }
    val source = DemoBackupDataSource(media)
    val remote =
        FileStoreRemoteBackupStore(
            store = FileStore(FileStoreConfig(dir("backup-remote"))),
            scratchDir = dir("backup-scratch"),
        )
    val restoreTarget = RecordingRestoreTarget(dir("backup-restore"))
    val passphrase = PassphraseProvider { "demo-passphrase".toByteArray() }
    val orchestrator =
        BackupOrchestrator(
            store = remote,
            dataSource = source,
            restoreTarget = restoreTarget,
            sealPassphrase = passphrase,
            unsealPassphrases = listOf(passphrase),
            workDir = dir("backup-work"),
        )

    val backedUp = orchestrator.writeSnapshot(snapshotTimeMillis = FIXED_MILLIS)
    expect(backedUp == 3) { "writeSnapshot backed up $backedUp records, expected 3" }

    val audit = orchestrator.auditRemote()
    expect(audit.snapshotName != null) { "no snapshot reached the remote store" }
    expect(audit.snapshotRecordIds.size == 3) { "manifest listed ${audit.snapshotRecordIds.size} records, expected 3" }
    expect(audit.mediaNames.size == 1) { "expected 1 media blob on the remote, got ${audit.mediaNames.size}" }

    val restored = orchestrator.restore()
    expect(restored == 3) { "restore reported $restored records, expected 3" }
    expect(restoreTarget.accepted.keys == setOf("alpha", "beta", "gamma")) {
        "restored record ids were ${restoreTarget.accepted.keys}"
    }
    expect(
        restoreTarget.accepted
            .getValue("alpha")
            .body
            .contains("demo record alpha"),
    ) {
        "restored body did not survive the round trip: ${restoreTarget.accepted.getValue("alpha").body}"
    }
    val restoredMedia = File(restoreTarget.mediaDirectory(), media.name)
    expect(restoredMedia.isFile) { "the media blob was not restored into the second directory" }
    expect(restoredMedia.readBytes().contentEquals(mediaBytes)) { "restored media bytes differ from the source" }

    return pass(
        "snapshot ${audit.snapshotName} with 3 records + 1 media (${mediaBytes.size} B); " +
            "restore 3/3 records, bodies equal, media bytes identical",
    )
}

private suspend fun DemoDeps.probeDownload(): ProbeResult {
    val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    val destination = dir("download")
    val fileName = "demo-run-$runId.bin"
    val states = mutableListOf<DownloadState>()
    val taskId =
        downloader.enqueue(
            DownloadRequest(
                url = "${server.baseUrl}/download",
                fileName = fileName,
                destDir = destination,
            ),
        )
    val watcher = scope.launch { downloader.observe(taskId).filterNotNull().collect { states += it } }
    try {
        withTimeout(DOWNLOAD_TIMEOUT_MILLIS) {
            while (states.none { it is DownloadState.Running && it.bytesDownloaded > 0 }) {
                delay(POLL_MILLIS)
            }
        }

        downloader.pause(taskId)
        val paused =
            withTimeout(DOWNLOAD_TIMEOUT_MILLIS) {
                while (states.none { it is DownloadState.Paused }) delay(POLL_MILLIS)
                states.first { it is DownloadState.Paused } as DownloadState.Paused
            }
        expect(paused.bytesDownloaded in 1 until LoopbackServer.PAYLOAD_BYTES.toLong()) {
            "pause happened at ${paused.bytesDownloaded} B, expected a partial transfer"
        }
        val partsBeforeResume = server.downloadParts.get()

        downloader.resume(taskId)
        val finished =
            withTimeout(DOWNLOAD_TIMEOUT_MILLIS) {
                while (states.none { it is DownloadState.Completed || it is DownloadState.Failed }) {
                    delay(POLL_MILLIS)
                }
                states.first { it is DownloadState.Completed || it is DownloadState.Failed }
            }
        expect(finished is DownloadState.Completed) { "the download finished as $finished" }
        val completed = finished as DownloadState.Completed
        expect(completed.totalBytes == LoopbackServer.PAYLOAD_BYTES.toLong()) {
            "completed with ${completed.totalBytes} bytes, expected ${LoopbackServer.PAYLOAD_BYTES}"
        }
        expect(completed.file.length() == LoopbackServer.PAYLOAD_BYTES.toLong()) {
            "the file on disk is ${completed.file.length()} B"
        }

        val peakProgress =
            states.filterIsInstance<DownloadState.Running>().maxOfOrNull { it.progress } ?: 0f
        expect(peakProgress > 0.5f) { "progress peaked at ${(peakProgress * 100).toInt()}%, expected > 50%" }

        expect(server.downloadParts.get() == partsBeforeResume + 1) {
            "resume must send exactly one more (ranged) request, server saw ${server.downloadParts.get() - partsBeforeResume}"
        }
        expect(server.bytesServed.get() < LoopbackServer.PAYLOAD_BYTES.toLong() * 2) {
            "the server served ${server.bytesServed.get()} B for a ${LoopbackServer.PAYLOAD_BYTES} B file — it restarted from zero"
        }

        return pass(
            "1 MiB from the loopback server; paused at ${paused.bytesDownloaded} B, resumed with one ranged " +
                "request, progress peaked ${(peakProgress * 100).toInt()}%, ${server.bytesServed.get()} B served " +
                "(includes what the server had already queued for the cancelled connection)",
        )
    } finally {
        watcher.cancel()
        scope.cancel()
    }
}

private fun DemoDeps.probeSafeMode(): ProbeResult {
    val originalHold = SafeMode.holdDurationMs(context)
    val originalGrace = SafeMode.gracePeriodMs(context)
    try {
        SafeMode.setHoldDurationMs(context, DEMO_HOLD_MILLIS)
        expect(SafeMode.holdDurationMs(context) == DEMO_HOLD_MILLIS) {
            "hold duration round trip failed: ${SafeMode.holdDurationMs(context)}"
        }
        SafeMode.setGracePeriodMs(context, DEMO_GRACE_MILLIS)
        expect(SafeMode.gracePeriodMs(context) == DEMO_GRACE_MILLIS) {
            "grace period round trip failed: ${SafeMode.gracePeriodMs(context)}"
        }
        val immediately = SafeMode.formatGracePeriod(context, 0L)
        val oneMinute = SafeMode.formatGracePeriod(context, DEMO_GRACE_MILLIS)
        expect(immediately.isNotEmpty() && oneMinute.isNotEmpty()) { "grace labels were empty" }
        expect(immediately != oneMinute) { "0 ms and 60 s must not format to the same label" }

        expect(SafeMode.formatSeconds(2_000L) == "2") { "formatSeconds(2000) = '${SafeMode.formatSeconds(2_000L)}'" }
        expect(SafeMode.formatSeconds(1_500L) == "1.5") { "formatSeconds(1500) = '${SafeMode.formatSeconds(1_500L)}'" }

        val options = SafeMode.HOLD_DURATION_OPTIONS_MS
        expect(options == listOf(300L, 500L, 800L, 1_200L, 1_500L, 2_000L, 3_000L)) {
            "hold options changed: $options"
        }
        expect(SafeMode.DEFAULT_HOLD_DURATION_MS == 800L) { "default hold is ${SafeMode.DEFAULT_HOLD_DURATION_MS} ms" }

        val explanation = SafeMode.enableExplanation(context, "Calculator")
        expect(explanation.contains("1.5")) { "the explanation must quote the configured hold: '$explanation'" }

        val canAuthenticate = SafeMode.canAuthenticate(context)
        return pass(
            "hold/grace round-tripped through prefs ($DEMO_HOLD_MILLIS/$DEMO_GRACE_MILLIS ms), " +
                "labels '$immediately' / '$oneMinute', ${options.size} hold options, canAuthenticate=$canAuthenticate",
        )
    } finally {
        SafeMode.setHoldDurationMs(context, originalHold)
        SafeMode.setGracePeriodMs(context, originalGrace)
    }
}

private suspend fun DemoDeps.probePermissions(): ProbeResult {
    val gateway = RecordingPermissionGateway(status = PermissionStatus.NotDetermined, askAgain = true)
    val coordinator = PermissionCoordinator(gateway)
    val cases =
        listOf(
            PermissionCase(PermissionStatus.NotDetermined, askAgain = true, PermissionAction.Request),
            PermissionCase(PermissionStatus.Denied, askAgain = true, PermissionAction.ShowRationaleThenRequest),
            PermissionCase(PermissionStatus.Denied, askAgain = false, PermissionAction.OpenSettings),
            PermissionCase(PermissionStatus.DeniedPermanently, askAgain = true, PermissionAction.OpenSettings),
            PermissionCase(PermissionStatus.Granted, askAgain = false, PermissionAction.DoNothing),
            PermissionCase(PermissionStatus.Unsupported, askAgain = false, PermissionAction.DoNothing),
        )
    var requests = 0
    var settingsOpened = 0
    var settledWithoutRequest = 0

    for (case in cases) {
        gateway.status = case.status
        gateway.askAgain = case.askAgain
        gateway.reset()

        val decision = coordinator.decision(PermissionKind.Camera)
        expect(decision == case.expected) { "${case.status}/askAgain=${case.askAgain} decided $decision" }
        coordinator.ensure(PermissionKind.Camera)

        val shouldAsk = decision == PermissionAction.Request || decision == PermissionAction.ShowRationaleThenRequest
        if (shouldAsk) {
            expect(
                gateway.requestCalls == 1,
            ) { "$decision must call request exactly once, saw ${gateway.requestCalls}" }
        } else {
            expect(gateway.requestCalls == 0) {
                "$decision must never call request, saw ${gateway.requestCalls}"
            }
            settledWithoutRequest++
            if (decision == PermissionAction.OpenSettings) {
                expect(gateway.settingsCalls == 1) { "OpenSettings must open settings once" }
            }
        }
        requests += gateway.requestCalls
        settingsOpened += gateway.settingsCalls
    }

    // The real gateway, read-only: `status()` never prompts, so this is safe on a device.
    val real = AndroidPermissionGateway(context, PermissionRequester { emptyMap() })
    val device = PermissionKind.entries.joinToString(", ") { "${it.name}=${real.status(it)}" }

    return pass(
        "6 statuses decided correctly; request called $requests time(s), $settledWithoutRequest row(s) settled " +
            "without it, settings opened $settingsOpened time(s); device: $device",
    )
}

private fun DemoDeps.probeSdkBom(): ProbeResult {
    val published =
        context.resources
            .openRawResource(R.raw.sdk_modules)
            .bufferedReader()
            .use { reader -> reader.readLines().map { it.trim() }.filter { it.isNotEmpty() } }
    expect(published.size > 20) { "the generated module list only has ${published.size} entries" }

    val publishedSet = published.toSet()
    val demoModules = ROW_MODULES.values.toSet()
    val withoutARow = published.filter { it !in demoModules }
    expect(withoutARow.isEmpty()) { "published module(s) with no capability row: $withoutARow" }
    val notPublished = demoModules.filter { it !in publishedSet && it != ":logkit" && it != ":logkit-decrypt" }
    expect(notPublished.isEmpty()) { "rows pointing at modules that are not published: $notPublished" }

    return pass(
        "${publishedSet.size} published modules ≡ ${demoModules.size} demo rows, 0 drift " +
            "(BOM constraint list itself gated by ./gradlew verifySdkBomConstraints)",
    )
}

/** Rows that cannot run on this build, reported with their own stated reason. */
internal suspend fun DemoDeps.toolProbes(): List<CapabilityRow> =
    listOf(
        rowOf("tool-logkit-decrypt", probe { probeLogKitDecrypt() }),
    )

/**
 * `:logkit-decrypt` is a host JVM CLI, so it cannot run inside the app. `run-android-demo.sh`
 * builds it, runs it against the golden fixture and pushes the transcript into the app's external
 * files directory; this row reports that evidence rather than pretending the tool ran here.
 */
private fun DemoDeps.probeLogKitDecrypt(): ProbeResult {
    val evidence = File(application.getExternalFilesDir(null) ?: application.filesDir, LOGKIT_DECRYPT_EVIDENCE)
    if (!evidence.isFile) {
        throw CapabilitySkipped(
            "CLI cannot run in-app; run-android-demo.sh pushes $LOGKIT_DECRYPT_EVIDENCE after running the " +
                "host binary (flags: --private-key --in [--verify-seq])",
        )
    }
    val lines = evidence.readLines().filter { it.isNotBlank() }
    val exitLine = lines.lastOrNull { it.startsWith("exit=") } ?: ""
    expect(exitLine == "exit=0") { "the host CLI reported $exitLine" }
    val verdict = lines.firstOrNull { it.contains("verify-seq OK") } ?: lines.firstOrNull().orEmpty()
    return pass("host binary ran offline ($exitLine); $verdict")
}

private class PermissionCase(
    val status: PermissionStatus,
    val askAgain: Boolean,
    val expected: PermissionAction,
)

private const val LOG_RECORDS = 20
private const val FLUSH_TIMEOUT_MILLIS = 5_000L
private const val CORRUPT_FRAME_NAME = "logkit-000000000000-0000000000001-demo.logkit"
private const val DOWNLOAD_TIMEOUT_MILLIS = 60_000L
private const val POLL_MILLIS = 25L
private const val DEMO_HOLD_MILLIS = 1_500L
private const val DEMO_GRACE_MILLIS = 60_000L

internal const val LOGKIT_DECRYPT_EVIDENCE: String = "logkit-decrypt-evidence.txt"
