package io.sanato.apptemplate.demo.ui.diagnostics

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.sanato.appkit.download.DownloadState
import io.sanato.apptemplate.demo.ui.Mono

/**
 * The button-driven half of the demo. Every button calls the same module operation its capability
 * row asserts, so a human can watch the round trip happen instead of trusting a green badge.
 */
@Composable
fun DiagnosticsScreen(
    state: DiagnosticsUiState,
    viewModel: DiagnosticsActions,
    padding: PaddingValues,
    modifier: Modifier = Modifier,
) {
    LazyColumn(
        modifier = modifier.fillMaxWidth().padding(padding),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    SectionTitle(":logkit")
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = viewModel.writeLogRecords, modifier = Modifier.weight(1f)) {
                            Text("Write + flush")
                        }
                        OutlinedButton(onClick = viewModel.scanLogStats, modifier = Modifier.weight(1f)) {
                            Text("Stats")
                        }
                    }
                    OutlinedButton(onClick = viewModel.exportLogs, modifier = Modifier.fillMaxWidth()) {
                        Text("Export zip")
                    }
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    SectionTitle(":core-telemetry")
                    OutlinedButton(onClick = viewModel.emitTelemetry, modifier = Modifier.fillMaxWidth()) {
                        Text("Emit event + screen view + frame")
                    }
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            "Jank monitor",
                            modifier = Modifier.weight(1f),
                            style = MaterialTheme.typography.bodyMedium,
                        )
                        Text(
                            if (state.jankTracking) "tracking" else "paused",
                            style = MaterialTheme.typography.bodySmall,
                        )
                        Switch(checked = state.jankTracking, onCheckedChange = { viewModel.toggleJank() })
                    }
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    SectionTitle(":core-net / loopback")
                    OutlinedButton(onClick = viewModel.probeNetwork, modifier = Modifier.fillMaxWidth()) {
                        Text("GET /ok, /retry (500×2), /limited (429)")
                    }
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    SectionTitle(":downloadkit")
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(onClick = viewModel.startDownload, modifier = Modifier.weight(1f)) {
                            Text("Start 1 MiB")
                        }
                        OutlinedButton(onClick = viewModel.pauseDownload, modifier = Modifier.weight(1f)) {
                            Text("Pause")
                        }
                        OutlinedButton(onClick = viewModel.resumeDownload, modifier = Modifier.weight(1f)) {
                            Text("Resume")
                        }
                    }
                    LinearProgressIndicator(
                        progress = { state.downloadProgress },
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Mono(
                        text =
                            when (val current = state.downloadState) {
                                is DownloadState.Running -> {
                                    "running ${current.bytesDownloaded}/${current.totalBytes} B"
                                }

                                is DownloadState.Paused -> {
                                    "paused ${current.bytesDownloaded}/${current.totalBytes} B"
                                }

                                is DownloadState.Completed -> {
                                    "completed ${current.totalBytes} B → ${current.file.name}"
                                }

                                is DownloadState.Failed -> {
                                    "failed: ${current.error}"
                                }

                                DownloadState.Queued -> {
                                    "queued"
                                }

                                DownloadState.Canceled -> {
                                    "canceled"
                                }

                                null -> {
                                    "no task yet"
                                }
                            },
                        maxLines = 2,
                    )
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    SectionTitle(":backupkit (local FileStore remote)")
                    Button(onClick = viewModel.backupNow, modifier = Modifier.fillMaxWidth()) {
                        Text("Snapshot → upload → restore")
                    }
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    SectionTitle(":safemodekit")
                    Mono(
                        "enabled=${state.safeModeEnabled} hold=${state.safeModeHoldMs} ms " +
                            "grace=${state.safeModeGraceMs} ms",
                        maxLines = 2,
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedButton(
                            onClick = { viewModel.enableGracePeriod(0L) },
                            modifier = Modifier.weight(1f),
                        ) { Text("0 s") }
                        OutlinedButton(
                            onClick = { viewModel.enableGracePeriod(30_000L) },
                            modifier = Modifier.weight(1f),
                        ) { Text("30 s") }
                        OutlinedButton(
                            onClick = { viewModel.enableGracePeriod(300_000L) },
                            modifier = Modifier.weight(1f),
                        ) { Text("5 min") }
                    }
                }
            }
        }

        item {
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    SectionTitle(":permissionkit (read-only decisions)")
                    state.permissionSummary.forEach { Mono(it, maxLines = 2) }
                    OutlinedButton(onClick = viewModel.refreshPermissions, modifier = Modifier.fillMaxWidth()) {
                        Text("Re-read device statuses")
                    }
                }
            }
        }

        item {
            SectionTitle("Activity")
            if (state.lines.isEmpty()) {
                Mono("nothing yet")
            } else {
                state.lines.asReversed().forEach { line -> Mono("• $line", maxLines = 3) }
            }
        }
    }
}

/** The screen's callbacks, so the screen stays a pure function of `state`. */
class DiagnosticsActions(
    val writeLogRecords: () -> Unit,
    val scanLogStats: () -> Unit,
    val exportLogs: () -> Unit,
    val emitTelemetry: () -> Unit,
    val toggleJank: () -> Unit,
    val probeNetwork: () -> Unit,
    val startDownload: () -> Unit,
    val pauseDownload: () -> Unit,
    val resumeDownload: () -> Unit,
    val backupNow: () -> Unit,
    val enableGracePeriod: (Long) -> Unit,
    val refreshPermissions: () -> Unit,
)

@Composable
private fun SectionTitle(title: String) {
    Text(
        text = title,
        style = MaterialTheme.typography.titleSmall,
        fontWeight = FontWeight.SemiBold,
        color = MaterialTheme.colorScheme.primary,
    )
}
