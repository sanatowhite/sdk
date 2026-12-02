package io.sanato.apptemplate.demo.ui.diagnostics

import android.app.Application
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dagger.hilt.android.lifecycle.HiltViewModel
import io.sanato.appkit.backup.core.PassphraseProvider
import io.sanato.appkit.backup.remote.BackupOrchestrator
import io.sanato.appkit.core.files.FileStore
import io.sanato.appkit.core.files.FileStoreConfig
import io.sanato.appkit.core.net.HttpClientFactory
import io.sanato.appkit.core.telemetry.FrameReport
import io.sanato.appkit.download.DownloadRequest
import io.sanato.appkit.download.DownloadState
import io.sanato.appkit.permissionkit.AndroidPermissionGateway
import io.sanato.appkit.permissionkit.PermissionCoordinator
import io.sanato.appkit.permissionkit.PermissionKind
import io.sanato.appkit.permissionkit.PermissionRequester
import io.sanato.appkit.safemode.SafeMode
import io.sanato.apptemplate.demo.DemoBackupDataSource
import io.sanato.apptemplate.demo.DemoDeps
import io.sanato.apptemplate.demo.DemoEnvironment
import io.sanato.apptemplate.demo.FileStoreRemoteBackupStore
import io.sanato.apptemplate.demo.LoopbackServer
import io.sanato.apptemplate.demo.RecordingRestoreTarget
import io.sanato.logkit.LogKit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.Request
import java.io.File
import javax.inject.Inject

/** The operations that need a button, as values. Every line here is produced by a real module call. */
data class DiagnosticsUiState(
    val lines: List<String> = emptyList(),
    val jankTracking: Boolean = true,
    val downloadTaskId: String? = null,
    val downloadState: DownloadState? = null,
    val safeModeHoldMs: Long = 0L,
    val safeModeGraceMs: Long = 0L,
    val safeModeEnabled: Boolean = false,
    val permissionSummary: List<String> = emptyList(),
) {
    val downloadProgress: Float
        get() =
            when (val current = downloadState) {
                is DownloadState.Running -> {
                    current.progress
                }

                is DownloadState.Paused -> {
                    if (current.totalBytes > 0) current.bytesDownloaded.toFloat() / current.totalBytes else 0f
                }

                is DownloadState.Completed -> {
                    1f
                }

                else -> {
                    0f
                }
            }
}

/**
 * The `Diagnostics` tab's state holder. It is the same set of operations as the matching
 * capability rows, but button-driven — the spec asks for both: a matrix row proves the module
 * works headlessly, this tab proves a human can drive it.
 */
@HiltViewModel
class DiagnosticsViewModel
    @Inject
    constructor(
        private val deps: DemoDeps,
        private val application: Application,
    ) : ViewModel() {
        private val mutableState = MutableStateFlow(DiagnosticsUiState())
        val state: StateFlow<DiagnosticsUiState> = mutableState.asStateFlow()

        private val permissionGateway = AndroidPermissionGateway(application, PermissionRequester { emptyMap() })
        private val coordinator = PermissionCoordinator(permissionGateway)

        init {
            refreshSafeMode()
            refreshPermissions()
            append("ready: LogKit installed=${LogKit.isInstalled()}, loopback=${deps.server.baseUrl}")
        }

        private fun append(line: String) {
            mutableState.update { it.copy(lines = (it.lines + line).takeLast(MAX_LINES)) }
        }

        fun writeLogRecords() {
            repeat(5) { index -> LogKit.i("demo-diag", "diagnostics record $index") }
            val flushed = LogKit.flushBlocking(5_000)
            val stats = LogKit.stats()
            append("log: wrote 5 records, flush=$flushed, archives=${stats.files.size}, ${stats.totalBytes} B")
        }

        fun scanLogStats() {
            val stats = LogKit.stats()
            val files = stats.files.joinToString { "${it.name}=${it.sizeBytes}B" }
            append(
                "log stats: seq=${stats.nextSequence} healthy=${stats.persistenceHealthy} " +
                    "keyId=${stats.keyId} format=v${stats.formatVersion}; $files",
            )
        }

        fun exportLogs() {
            viewModelScope.launch {
                val destination = File(application.cacheDir, "demo-diag/logkit-export.zip")
                val exported = withContext(Dispatchers.IO) { LogKit.export(destination) }
                append("log export: ok=$exported size=${destination.length()} B → ${destination.name}")
            }
        }

        fun emitTelemetry() {
            val recorder = deps.recording
            val backend = deps.telemetry
            backend.event("diagnostics_button", mapOf("at" to "manual"))
            backend.screenView("Diagnostics")
            backend.frame(FrameReport("Diagnostics", totalFrames = 1, jankyFrames = 0, jankyFrameRatio = 0f))
            append(
                "telemetry: event + screenView + frame emitted to ${deps.ringLogBuffer.snapshot().size} buffered lines",
            )
            append("telemetry recorder has ${recorder.records.size} row(s) from the capability run")
        }

        fun toggleJank() {
            val reporter = DemoEnvironment.jankReporter
            val next = !mutableState.value.jankTracking
            reporter?.setTrackingEnabled(next)
            if (!next) reporter?.flush()
            mutableState.update { it.copy(jankTracking = next) }
            append("jank monitor: tracking=$next (ScreenJankReporter${if (next) " resumed" else " paused + flushed"})")
        }

        fun probeNetwork() {
            viewModelScope.launch {
                val client = HttpClientFactory.okHttpClient()
                val base = deps.server.baseUrl
                withContext(Dispatchers.IO) {
                    val ok = client.status("$base/ok")
                    val retried = client.status("$base/retry")
                    val limited = client.status("$base/limited")
                    append("net: /ok=$ok /retry=$retried (3 attempts) /limited=$limited (429 then Retry-After)")
                }
            }
        }

        fun backupNow() {
            viewModelScope.launch {
                val result =
                    withContext(Dispatchers.IO) {
                        runCatching {
                            val root = deps.dir("diag-backup")
                            val media = File(root, "voice.m4a").apply { writeBytes(ByteArray(256) { it.toByte() }) }
                            val source = DemoBackupDataSource(media)
                            val remote =
                                FileStoreRemoteBackupStore(
                                    store = FileStore(FileStoreConfig(deps.dir("diag-remote"))),
                                    scratchDir = deps.dir("diag-scratch"),
                                )
                            val target = RecordingRestoreTarget(deps.dir("diag-restore"))
                            val passphrase = PassphraseProvider { "demo-passphrase".toByteArray() }
                            val orchestrator =
                                BackupOrchestrator(
                                    store = remote,
                                    dataSource = source,
                                    restoreTarget = target,
                                    sealPassphrase = passphrase,
                                    unsealPassphrases = listOf(passphrase),
                                    workDir = deps.dir("diag-work"),
                                )
                            val backedUp = orchestrator.writeSnapshot(snapshotTimeMillis = 1_700_000_000_000L)
                            val restored = orchestrator.restore()
                            "backup=$backedUp restored=$restored media=${target.acceptedMedia.size}"
                        }
                    }
                val summary = result.getOrElse { "failed: ${it.message}" }
                append("backup: $summary")
            }
        }

        fun startDownload() {
            val fileName = "diag-${deps.runId}-${System.nanoTime()}.bin"
            val id =
                deps.downloader.enqueue(
                    DownloadRequest(
                        url = "${deps.server.baseUrl}/download",
                        fileName = fileName,
                        destDir = deps.dir("diag-download"),
                    ),
                )
            mutableState.update { it.copy(downloadTaskId = id) }
            watch(id)
            append("download: enqueued ${LoopbackServer.PAYLOAD_BYTES} B from the loopback server")
        }

        fun pauseDownload() {
            val id = mutableState.value.downloadTaskId ?: return
            deps.downloader.pause(id)
            append("download: pause() on $id")
        }

        fun resumeDownload() {
            val id = mutableState.value.downloadTaskId ?: return
            deps.downloader.resume(id)
            append("download: resume() on $id")
        }

        private fun watch(id: String) {
            viewModelScope.launch {
                deps.downloader.observe(id).collect { state ->
                    mutableState.update { it.copy(downloadState = state) }
                }
            }
        }

        fun refreshSafeMode() {
            mutableState.update {
                it.copy(
                    safeModeHoldMs = SafeMode.holdDurationMs(application),
                    safeModeGraceMs = SafeMode.gracePeriodMs(application),
                    safeModeEnabled = SafeMode.isEnabled(application),
                )
            }
        }

        fun enableGracePeriod(graceMillis: Long) {
            SafeMode.setGracePeriodMs(application, graceMillis)
            refreshSafeMode()
            append(
                "safe mode: grace → ${SafeMode.formatGracePeriod(application, graceMillis)}; " +
                    "locked → grace → unlocked is unit-tested in :safemodekit",
            )
        }

        fun refreshPermissions() {
            val summary =
                PermissionKind.entries.map { kind ->
                    val decision = coordinator.decision(kind)
                    "${kind.name}: ${permissionGateway.status(kind)} → $decision"
                }
            mutableState.update { it.copy(permissionSummary = summary) }
        }

        private companion object {
            const val MAX_LINES = 40
        }
    }

private fun okhttp3.OkHttpClient.status(url: String): Int =
    newCall(Request.Builder().url(url).build()).execute().use { it.code }
