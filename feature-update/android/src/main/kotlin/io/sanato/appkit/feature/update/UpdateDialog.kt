package io.sanato.appkit.feature.update

import androidx.compose.foundation.layout.Row
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import io.sanato.updatechecker.UpdateInfo
import java.io.File

/** 无状态,不用 Hilt 也能直接用——状态来自 [UpdateViewModel.uiState],或者你自己的等价实现。 */
@Composable
fun UpdateDialog(
    state: UpdateUiState,
    onDownload: (UpdateInfo) -> Unit,
    onInstall: (File) -> Unit,
    onDismiss: () -> Unit,
    onSkip: (UpdateInfo) -> Unit = {},
) {
    when (state) {
        is UpdateUiState.Available -> {
            AlertDialog(
                // force 更新不能被手势/返回键关掉——只有下载完成一条路径能离开这个对话框。
                onDismissRequest = { if (!state.info.force) onDismiss() },
                title = { Text(stringResource(R.string.appkit_update_available_title, state.info.versionName)) },
                text = { Text(state.info.releaseNotes) },
                confirmButton = {
                    Button(onClick = { onDownload(state.info) }) {
                        Text(stringResource(R.string.appkit_update_download))
                    }
                },
                dismissButton =
                    if (!state.info.force) {
                        {
                            // 跳过此版本和关闭放同一个插槽:AlertDialog 只有 confirm/dismiss
                            // 两个按钮位,跳过是强制更新时也不该出现的"次要关闭"动作,
                            // 语义上和 close 同级,不值得为它单独占一个视觉位置。
                            Row {
                                TextButton(onClick = { onSkip(state.info) }) {
                                    Text(stringResource(R.string.appkit_update_action_skip))
                                }
                                TextButton(onClick = onDismiss) {
                                    Text(stringResource(R.string.appkit_update_action_close))
                                }
                            }
                        }
                    } else {
                        null
                    },
            )
        }

        is UpdateUiState.Downloading -> {
            AlertDialog(
                // An empty onDismissRequest plus an empty confirmButton made this the one
                // modal a user could not leave: with the polling loop fixed to end on a
                // missing DownloadManager row this is no longer *reachable* forever, but a
                // 500 ms poll against a stalled transfer still deserves a way out. Wired to
                // the existing onDismiss seam, so the screens stay stateless.
                onDismissRequest = onDismiss,
                title = { Text(stringResource(R.string.appkit_update_downloading)) },
                text = {
                    if (state.totalBytes > 0) {
                        LinearProgressIndicator(
                            progress = { state.bytesDownloaded.toFloat() / state.totalBytes.toFloat() },
                        )
                    } else {
                        CircularProgressIndicator()
                    }
                },
                confirmButton = {
                    TextButton(onClick = onDismiss) {
                        Text(stringResource(R.string.appkit_update_action_close))
                    }
                },
            )
        }

        is UpdateUiState.ReadyToInstall -> {
            AlertDialog(
                onDismissRequest = onDismiss,
                title = { Text(stringResource(R.string.appkit_update_ready_title)) },
                text = { Text(stringResource(R.string.appkit_update_ready_body)) },
                confirmButton = {
                    Button(onClick = { onInstall(state.file) }) {
                        Text(stringResource(R.string.appkit_update_install))
                    }
                },
                dismissButton = {
                    TextButton(onClick = onDismiss) { Text(stringResource(R.string.appkit_update_action_close)) }
                },
            )
        }

        is UpdateUiState.DownloadFailed -> {
            AlertDialog(
                onDismissRequest = onDismiss,
                title = { Text(stringResource(R.string.appkit_update_failed_title)) },
                text = { Text(state.reason) },
                confirmButton = {
                    TextButton(onClick = onDismiss) { Text(stringResource(R.string.appkit_update_action_close)) }
                },
            )
        }

        // Idle/Checking/UpToDate/Error 不弹对话框——调用方用 Toast/Snackbar 展示这几个
        // 瞬时结果,不需要额外的模态打断([UpdateCheckHost] 默认给了一个 Toast 实现)。
        UpdateUiState.Idle, UpdateUiState.Checking, UpdateUiState.UpToDate, is UpdateUiState.Error -> {
            Unit
        }
    }
}
