package io.sanato.apptemplate.demo

import android.content.pm.PackageManager
import android.os.Build
import io.sanato.appkit.backup.core.PassphraseProvider
import io.sanato.appkit.backup.remote.BackupOrchestrator
import io.sanato.appkit.core.files.FileStore
import io.sanato.appkit.core.files.FileStoreConfig
import io.sanato.appkit.download.DownloadRequest
import io.sanato.appkit.download.DownloadState
import io.sanato.appkit.integrity.Integrity
import io.sanato.appkit.integrity.RootConfidence
import io.sanato.appkit.integrity.SignatureState
import io.sanato.appkit.permissionkit.AndroidPermissionGateway
import io.sanato.appkit.permissionkit.PermissionAction
import io.sanato.appkit.permissionkit.PermissionCoordinator
import io.sanato.appkit.permissionkit.PermissionKind
import io.sanato.appkit.permissionkit.PermissionRequester
import io.sanato.appkit.permissionkit.PermissionStatus
import io.sanato.appkit.safemode.HoldToUnlockDetector
import io.sanato.appkit.safemode.SafeMode
import io.sanato.appkit.safemode.SafeModeLockState
import io.sanato.apptemplate.R
import io.sanato.logkit.LogFileStatus
import io.sanato.logkit.LogKit
import io.sanato.logkit.LogLevel
import io.sanato.logkit.LogReader
import io.sanato.updatechecker.AutoCheckPolicy
import io.sanato.updatechecker.InMemoryAutoCheckStore
import io.sanato.updatechecker.SharedPreferencesAutoCheckStore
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
import java.security.MessageDigest
import java.security.PrivateKey
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId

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
        rowOf("integrity", probe { probeIntegrity() }),
        rowOf("sdk-bom", probe { probeSdkBom() }),
    )

private suspend fun DemoDeps.probeUpdate(): ProbeResult {
    // 1) The day rule, with an injected clock. `AutoCheckPolicy` + `InMemoryAutoCheckStore` are the
    //    public seam that makes the midnight-crossing rule assertable without depending on what day
    //    the demo happens to run (the old version of this row cleared the SDK's private preference
    //    file by name and then asserted "same day ⇒ suppressed", which passed or failed by date).
    val zone = ZoneId.systemDefault()
    val newYearsEve = LocalDate.of(2026, 12, 31).atStartOfDay(zone)
    val lateTonight = newYearsEve.plusDays(1).minusMinutes(1).toInstant() // 23:59 local
    val justAfterMidnight = newYearsEve.plusDays(1).plusMinutes(1).toInstant() // 00:01 next day
    val store = InMemoryAutoCheckStore()
    val policy = AutoCheckPolicy(store, now = { lateTonight.toEpochMilli() })

    expect(policy.shouldAutoCheck()) { "a store that never checked must allow the automatic check" }
    policy.markAutoChecked()
    expect(!policy.shouldAutoCheck()) { "23:59 must not allow a second automatic check on the same day" }
    expect(
        AutoCheckPolicy(store, now = { justAfterMidnight.toEpochMilli() }).shouldAutoCheck(),
    ) {
        "00:01 the next day must allow a check again — the day key is a calendar day, not a 24h window"
    }
    policy.skipVersion(SKIPPED_VERSION_PROBE)
    expect(store.skippedVersionCode == SKIPPED_VERSION_PROBE) { "skipVersion did not round trip" }
    expect(
        AutoCheckPolicy(store, now = { lateTonight.toEpochMilli() }).shouldAutoCheck() == false,
    ) {
        "skipping a version must not spend the day's auto-check budget"
    }

    // 2) The real check against the loopback config. Reset through the public store instead of
    //    guessing the preference file name.
    val persisted = SharedPreferencesAutoCheckStore(context)
    persisted.skippedVersionCode = null
    persisted.lastAutoCheckDay = null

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

    AutoCheckPolicy(persisted).skipVersion(info.versionCode)
    val afterSkip = checker.check()
    expect(afterSkip is UpdateResult.UpToDate) { "the skipped version must not be offered again, got $afterSkip" }

    server.updateVersionCode = current + 4
    server.updateVersionName = "99.0.1"
    val strictlyNewer = checker.check()
    expect(strictlyNewer is UpdateResult.Available) {
        "skip means 'this version and older' — a newer one must be offered again, got $strictlyNewer"
    }

    return pass(
        "auto-check at 23:59=true → marked → false; 00:01 next day=true (injected clock); " +
            "skip v${info.versionCode} → UpToDate, v${current + 4} → Available (=${current + 4})",
    )
}

private suspend fun DemoDeps.probeLog(): ProbeResult {
    expect(LogKit.isInstalled()) { ":logkit was not installed at startup" }
    val before = LogKit.stats().nextSequence

    repeat(LOG_RECORDS) { index -> LogKit.i(LOG_TAG, "capability record $index") }
    expect(LogKit.flushBlocking(FLUSH_TIMEOUT_MILLIS)) { "LogKit.flushBlocking timed out" }

    val stats = LogKit.stats()
    expect(stats.persistenceHealthy) { "the writer reported an unhealthy persistence layer" }
    expect(stats.files.isNotEmpty()) { "${LOG_RECORDS} records produced no archive" }
    expect(stats.nextSequence >= before + LOG_RECORDS) {
        "expected at least ${before + LOG_RECORDS} records accepted, got ${stats.nextSequence}"
    }

    val export = File(dir("log"), "logkit-export.zip")
    expect(LogKit.export(export)) { "LogKit.export returned false" }
    expect(export.length() > 0) { "the export zip is empty" }

    val logDirectory = File(application.filesDir, "logkit")
    val written =
        "wrote ${LOG_RECORDS} records → flush (healthy), ${stats.files.size} archive(s) " +
            "${stats.totalBytes} B, export ${export.length()} B"

    // Decoding what was just written is the whole point of :logkit's public LogReader — without it
    // this row could only prove "bytes appeared on disk".
    val recipientKey = logRecipientPrivateKeyOrNull(context)
    if (recipientKey == null) {
        // No recipient private key was pushed into this run (a plain `installDebug` without the
        // script). Assert the documented wrong-key contract instead of guessing a key — a reader that
        // reported "no records" for a key it cannot unwrap would look like "nothing was ever logged".
        val foreign = LogReader(ephemeralEcPrivateKey()).read(logDirectory)
        expect(foreign.files.isNotEmpty()) { "no .logkit file was produced" }
        expect(foreign.keyMismatches == foreign.files.size) {
            "a wrong key must be reported as KEY_MISMATCH on every file, got " +
                "${foreign.files.map { "${it.name}=${it.status}" }}"
        }
        expect(foreign.records.isEmpty()) { "a wrong key must not yield records" }
        expect(foreign.files.all { it.status == LogFileStatus.KEY_MISMATCH }) {
            "a wrong key must not be reported as UNREADABLE/HEADER_UNUSABLE"
        }
        return pass(
            "$written; no recipient key was pushed for this run, so the wrong-key contract was verified: " +
                "KEY_MISMATCH on ${foreign.files.size} file(s), 0 records — not an empty archive",
        )
    }

    val reader = LogReader(recipientKey)
    val archive = reader.read(logDirectory)
    expect(archive.files.any { it.status == LogFileStatus.OK }) {
        "no file decoded with the recipient key: ${archive.files.map { "${it.name}=${it.status}" }}"
    }
    val mine = archive.records.filter { it.tag == LOG_TAG }
    expect(mine.size >= LOG_RECORDS) { "expected ≥${LOG_RECORDS} records back, decoded ${mine.size}" }
    // `seq` is a per-*session* counter — it restarts on every app launch — so the total order the
    // format guarantees is per file, not across a corpus that spans several launches. Asserting the
    // cross-file version would only pass on a freshly wiped log directory.
    val byFile = mine.groupBy { it.sourceFile }
    expect(byFile.isNotEmpty()) { "no file contributed a tagged record" }
    byFile.forEach { (file, records) ->
        expect(records.map { it.seq }.zipWithNext().all { (older, newer) -> newer > older }) {
            "records in $file must come back in seq order: ${records.map { it.seq }}"
        }
    }
    val lastMessage = "capability record ${LOG_RECORDS - 1}"
    val last =
        mine.lastOrNull { it.message == lastMessage }
            ?: throw AssertionError("'$lastMessage' did not round trip; got ${mine.map { it.message }}")
    expect(last.level == LogLevel.INFO) { "level did not round trip: ${last.level}" }
    expect(last.threadName.isNotEmpty()) { "thread name did not round trip" }
    expect(last.wallMillis > 0L) { "wall clock stamp did not round trip: ${last.wallMillis}" }
    expect(last.sourceFile.endsWith(".logkit")) { "source file missing: ${last.sourceFile}" }

    // One hand-crafted corrupt frame: its own GCM tag must fail, and only that frame is lost.
    val sourceFile =
        archive.files.filter { it.status == LogFileStatus.OK }.maxByOrNull { it.sizeBytes }
            ?: throw AssertionError("no decodable archive to corrupt")
    val corrupted = File(logDirectory, sourceFile.name).readBytes()
    val damage =
        corruptSecondFramePayload(corrupted)
            ?: throw AssertionError("'${sourceFile.name}' has no second frame to corrupt")
    val scratch = dir("log-corrupt")
    File(scratch, sourceFile.name).writeBytes(corrupted)

    val damaged = reader.read(scratch)
    val damagedFile = damaged.files.singleOrNull() ?: throw AssertionError("expected exactly 1 file to read")
    expect(damagedFile.status == LogFileStatus.OK) {
        "a damaged frame must not make the whole file unreadable: ${damagedFile.status}"
    }
    expect(damaged.authenticationFailures == 1) {
        "expected exactly 1 authentication failure, reported ${damaged.authenticationFailures}"
    }
    expect(damagedFile.recordCount == sourceFile.recordCount - damage.recordCount) {
        "only the damaged frame's ${damage.recordCount} record(s) may be lost, " +
            "kept ${damagedFile.recordCount} of ${sourceFile.recordCount}"
    }
    expect(damaged.records.isNotEmpty()) { "the frames after the damaged one did not survive" }
    val newestInSourceFile =
        archive.records.filter { it.sourceFile == sourceFile.name }.maxOf { it.seq }
    expect(damaged.records.maxOf { it.seq } == newestInSourceFile) {
        "the newest record of ${sourceFile.name} (seq $newestInSourceFile) must survive a damaged older frame"
    }
    expect(damaged.truncatedTailBytes == 0L) { "the copy is not truncated: ${damaged.truncatedTailBytes}" }

    // A wrong key reports KEY_MISMATCH rather than an empty archive.
    val foreign = LogReader(ephemeralEcPrivateKey()).read(logDirectory)
    expect(foreign.files.any { it.status == LogFileStatus.KEY_MISMATCH }) {
        "a wrong key must be reported as KEY_MISMATCH: ${foreign.files.map { it.status }}"
    }
    expect(foreign.records.isEmpty()) { "a wrong key must not yield records" }

    return pass(
        "$written; LogReader decoded ${mine.size} record(s) across ${byFile.size} file(s), seq ordered " +
            "per file with fields intact; " +
            "1 corrupt frame → 1 auth failure, only ${damage.recordCount} record(s) lost, neighbours " +
            "and the newest record survived; wrong key → KEY_MISMATCH",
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
        // Wait until a real fraction is on disk, so "paused mid-flight" is a pause at a meaningful
        // offset rather than at the first progress event.
        withTimeout(DOWNLOAD_TIMEOUT_MILLIS) {
            while (states.none { it is DownloadState.Running && it.progress >= PAUSE_AT_FRACTION }) {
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
        // `Paused.progress` is the paused task's real offset expressed the same way `Running` does —
        // asserting it is what proves this was a pause at a point, not a stop that lost its place.
        expect(paused.totalBytes == LoopbackServer.PAYLOAD_BYTES.toLong()) {
            "the paused task lost the total size: ${paused.totalBytes}"
        }
        val expectedPausedProgress = paused.bytesDownloaded.toFloat() / paused.totalBytes.toFloat()
        expect(paused.progress > 0.2f && paused.progress < 1f) {
            "Paused.progress must report a real partial offset (${paused.progress}), not 0 and not 1"
        }
        expect(kotlin.math.abs(paused.progress - expectedPausedProgress) < 0.0001f) {
            "Paused.progress=${paused.progress} must equal ${paused.bytesDownloaded}/${paused.totalBytes}"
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
        expect(completed.progress == 1f) { "Completed.progress must be 1f, got ${completed.progress}" }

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
            "1 MiB from the loopback server; paused at ${paused.bytesDownloaded} B " +
                "(Paused.progress=${"%.1f".format(paused.progress * 100)}%), resumed with one ranged request, " +
                "progress peaked ${(peakProgress * 100).toInt()}%, completed=${completed.totalBytes} B " +
                "(progress=1.0); ${server.bytesServed.get()} B served",
        )
    } finally {
        watcher.cancel()
        scope.cancel()
    }
}

private fun DemoDeps.probeSafeMode(): ProbeResult {
    // ── The lock state machine, driven with an injected clock ────────────────────────────────────
    // `SafeModeLockState` is public API now, so the three rules the module owns are asserted here
    // rather than trusted to its unit tests.
    var now = 0L
    val state = SafeModeLockState(graceMs = { DEMO_GRACE_MILLIS }, now = { now })
    expect(state.isLocked) { "a fresh instance must start locked — process death lands on the decoy" }
    state.unlock()
    expect(!state.isLocked) { "unlock() must unlock" }

    // Grace boundary: leaving at t, returning one millisecond before graceMs is still unlocked…
    now = 1_000L
    expect(!state.onAppBackgrounded()) { "with a grace period, backgrounding must not lock immediately" }
    expect(!state.isLocked) { "backgrounding within the grace period must stay unlocked" }
    now = 1_000L + DEMO_GRACE_MILLIS - 1
    expect(!state.onAppForegrounded()) { "returning 1 ms before graceMs must not lock" }
    expect(!state.isLocked) { "returning just inside the grace period must stay unlocked" }

    // …and exactly at graceMs it locks.
    state.unlock()
    now = 10_000L
    state.onAppBackgrounded()
    now = 10_000L + DEMO_GRACE_MILLIS
    expect(state.onAppForegrounded()) { "returning exactly at graceMs must lock" }
    expect(state.isLocked) { "the state machine must report locked after the grace period expired" }

    // Grace 0: backgrounding locks immediately.
    val immediate = SafeModeLockState(graceMs = { 0L }, now = { now })
    immediate.unlock()
    now = 20_000L
    expect(immediate.onAppBackgrounded()) { "with grace 0 backgrounding must lock immediately" }
    expect(immediate.isLocked) { "the immediate-lock path must leave the machine locked" }

    // Keep-alive postpones, it never cancels.
    val keepAlive = SafeModeLockState(graceMs = { DEMO_GRACE_MILLIS }, now = { now })
    keepAlive.unlock()
    now = 30_000L
    keepAlive.postponeBackground()
    expect(!keepAlive.isLocked) { "postponeBackground must not lock while keep-alive is running" }
    now = 30_000L + DEMO_GRACE_MILLIS - 1
    expect(!keepAlive.onKeepAliveEnded()) { "keep-alive ending inside the grace period must not lock" }
    expect(!keepAlive.isLocked) { "the postponed decision must still be pending" }
    now = 30_000L + DEMO_GRACE_MILLIS
    expect(keepAlive.onKeepAliveEnded()) { "keep-alive ending at graceMs must apply the postponed lock" }
    expect(keepAlive.isLocked) { "the postponed lock must actually be applied" }

    // A verified user who comes back inside the grace period cancels the postponed lock.
    val returned = SafeModeLockState(graceMs = { DEMO_GRACE_MILLIS }, now = { now })
    returned.unlock()
    now = 40_000L
    returned.postponeBackground()
    returned.cancelPostponedBackground()
    expect(!returned.onKeepAliveEnded()) { "returning to the foreground voids the postponed background" }
    expect(!returned.isLocked) { "the machine must stay unlocked after a cancel" }

    // Being in the middle of verification is not a background event.
    val verifying = SafeModeLockState(graceMs = { 0L }, now = { now })
    verifying.unlock()
    verifying.beginAuthentication()
    now = 50_000L
    expect(!verifying.onAppBackgrounded()) { "the system credential sheet must not count as backgrounding" }
    expect(!verifying.isLocked) { "verification in progress must not lock the app" }
    verifying.endAuthentication()
    expect(verifying.onAppBackgrounded()) { "once verification ends, backgrounding locks again (grace 0)" }

    // ── The hold detector: 1500 ms fires exactly once ───────────────────────────────────────────
    val detector = HoldToUnlockDetector(triggerPx = HOLD_TRIGGER_PX, holdMs = DEMO_HOLD_MILLIS)
    var fires = 0
    detector.onDown(atTop = true, y = 0f, t = 0L)
    detector.onMove(y = HOLD_TRIGGER_PX + 10f, t = 10L)
    expect(!detector.isHoldSatisfied(t = 10L + DEMO_HOLD_MILLIS - 1)) { "1499 ms must not be enough" }
    expect(!detector.consumeIfSatisfied(t = 10L + DEMO_HOLD_MILLIS - 1)) { "1499 ms must not fire" }
    if (detector.consumeIfSatisfied(t = 10L + DEMO_HOLD_MILLIS)) fires++
    expect(fires == 1) { "the 1500 ms hold must fire exactly once, fired $fires time(s)" }
    if (detector.consumeIfSatisfied(t = 10L + DEMO_HOLD_MILLIS + 500L)) fires++
    if (detector.onUp(t = 10L + DEMO_HOLD_MILLIS + 900L)) fires++
    expect(fires == 1) { "later move/up events from the same gesture must not fire again, fired $fires" }

    // A pull that never reaches the trigger is an ordinary pull-to-refresh.
    val refresh = HoldToUnlockDetector(triggerPx = HOLD_TRIGGER_PX, holdMs = DEMO_HOLD_MILLIS)
    refresh.onDown(atTop = true, y = 0f, t = 0L)
    refresh.onMove(y = HOLD_TRIGGER_PX / 2f, t = 10L)
    expect(!refresh.onUp(t = 10L + DEMO_HOLD_MILLIS * 4)) { "a short pull must never unlock" }

    // ── The preference surface the settings screen uses ──────────────────────────────────────────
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
        expect(SafeMode.formatSeconds(1_500L) == "1.5") {
            "formatSeconds(1500) = '${SafeMode.formatSeconds(1_500L)}'"
        }

        val options = SafeMode.HOLD_DURATION_OPTIONS_MS
        expect(options == listOf(300L, 500L, 800L, 1_200L, 1_500L, 2_000L, 3_000L)) {
            "hold options changed: $options"
        }
        expect(SafeMode.DEFAULT_HOLD_DURATION_MS == 800L) {
            "default hold is ${SafeMode.DEFAULT_HOLD_DURATION_MS} ms"
        }
        val explanation = SafeMode.enableExplanation(context, "Calculator")
        expect(explanation.contains("1.5")) { "the explanation must quote the configured hold: '$explanation'" }

        val canAuthenticate = SafeMode.canAuthenticate(context)
        return pass(
            "state machine: locked→unlocked→grace $DEMO_GRACE_MILLIS ms boundary (locks at exactly graceMs, " +
                "not 1 ms before), grace 0 locks immediately, keep-alive postpones then applies, " +
                "cancel voids it, verification ≠ backgrounding; hold detector fires once at " +
                "$DEMO_HOLD_MILLIS ms; prefs/labels/explanation ok; canAuthenticate=$canAuthenticate",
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

/**
 * `:integritykit` — the self-check run against this very binary.
 *
 * What is asserted is the discriminating half, because that is the half a "detector" can silently
 * lose: the expected digest is read from the running app's own `PackageManager` record (so the
 * assertion is "the check reads its own signature and calls it a Match", not a digest hardcoded
 * here that would break on every signing-key change), and a deliberately wrong digest has to come
 * back as `Mismatch` — without the second half, a check that always answers `Match` would pass.
 *
 * Root is **not** asserted either way: an emulator and a retail device legitimately differ, so the
 * row only proves the detection ran to completion and landed in one of the three buckets, and
 * reports which one in the detail.
 */
private fun DemoDeps.probeIntegrity(): ProbeResult {
    val expected = ownSignerDigests()
    expect(expected.isNotEmpty()) { "could not read this app's own signing certificates" }

    val report = Integrity.check(context, expected)
    val signature = report.signature
    expect(signature is SignatureState.Match) {
        "the app must recognise its own signature, got $signature"
    }
    expect(report.rootConfidence in RootConfidence.entries) {
        "the root detection must land in one of the three buckets, got ${report.rootConfidence}"
    }
    expect(!report.isCompromised || report.rootConfidence == RootConfidence.Strong) {
        "a Match plus ${report.rootConfidence} cannot be compromised"
    }

    // The check has to discriminate — see this probe's KDoc.
    val repackaged = Integrity.check(context, setOf(WRONG_DIGEST))
    expect(repackaged.signature is SignatureState.Mismatch) {
        "a wrong expected digest must be a Mismatch, got ${repackaged.signature}"
    }
    expect(repackaged.isCompromised) { "a Mismatch must be compromised" }

    val signals = report.signals.joinToString(",") { it.id }.ifEmpty { "no signals" }
    return pass(
        "own cert ${expected.joinToString(",") { it.take(12) }}… → Match, wrong digest → Mismatch+compromised; " +
            "root=${report.rootConfidence} [$signals], debuggable=${report.isDebuggable}, " +
            "installer=${report.installerPackageName ?: "none"}",
    )
}

/** The digest(s) the running app is actually signed with — read from the platform, not hardcoded. */
private fun DemoDeps.ownSignerDigests(): Set<String> {
    val manager = context.packageManager
    val info =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            manager.getPackageInfo(context.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
        } else {
            @Suppress("DEPRECATION")
            manager.getPackageInfo(context.packageName, PackageManager.GET_SIGNATURES)
        }
    val certificates =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.signingInfo?.apkContentsSigners ?: emptyArray()
        } else {
            @Suppress("DEPRECATION")
            info.signatures ?: emptyArray()
        }
    return certificates.mapTo(mutableSetOf()) { certificate ->
        MessageDigest.getInstance("SHA-256").digest(certificate.toByteArray()).joinToString("") { "%02x".format(it) }
    }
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
private const val LOG_TAG = "demo-log-row"
private const val SKIPPED_VERSION_PROBE = 4_242L
private const val HOLD_TRIGGER_PX = 120f
private const val DOWNLOAD_TIMEOUT_MILLIS = 60_000L
private const val WRONG_DIGEST = "0000000000000000000000000000000000000000000000000000000000000000"
private const val POLL_MILLIS = 25L
private const val PAUSE_AT_FRACTION = 0.25f
private const val DEMO_HOLD_MILLIS = 1_500L
private const val DEMO_GRACE_MILLIS = 60_000L

internal const val LOGKIT_DECRYPT_EVIDENCE: String = "logkit-decrypt-evidence.txt"
