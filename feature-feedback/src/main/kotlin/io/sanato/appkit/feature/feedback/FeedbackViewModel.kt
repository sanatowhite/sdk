package io.sanato.appkit.feature.feedback

import android.app.Application
import android.content.Intent
import android.graphics.Bitmap
import android.net.Uri
import androidx.core.content.FileProvider
import androidx.lifecycle.ViewModel
import dagger.hilt.android.lifecycle.HiltViewModel
import io.sanato.appkit.core.common.AppBuildInfo
import io.sanato.appkit.core.telemetry.RingLogBuffer
import java.io.File
import javax.inject.Inject

/** 不自建后端——反馈就是本地拼一封邮件,交给用户手机上已装的邮件客户端发送。 */
@HiltViewModel
class FeedbackViewModel
    @Inject
    constructor(
        private val application: Application,
        private val ringLogBuffer: RingLogBuffer,
        private val buildInfo: AppBuildInfo,
    ) : ViewModel() {
        /**
         * [includeLogs] 由调用方(反馈页)决定,默认 `false`——见 [FeedbackAttachmentChoice]。
         * 附件落在 `cacheDir/feedback/`,与 `FileProvider` 声明的窄目录一致。
         */
        fun sendFeedback(
            description: String,
            screenshot: Bitmap?,
            includeLogs: Boolean,
        ) {
            // 一次调用完成"清上一次残留 + 写这一次附件",顺序由 FeedbackAttachments.prepare
            // 保证(清理时机见 deleteStale 的注释:不能在 startActivity 之后立刻删,收件
            // App 是异步读 content:// 的)。

            val files =
                FeedbackAttachments.prepare(
                    cacheDir = application.cacheDir,
                    screenshot =
                        screenshot?.let { bitmap ->
                            { out: java.io.OutputStream -> bitmap.compress(Bitmap.CompressFormat.PNG, 100, out) }
                        },
                    logs = if (includeLogs) ringLogBuffer.snapshot() else null,
                )
            val attachments = files.map(::fileUri)

            val body =
                buildString {
                    appendLine(description)
                    appendLine()
                    append(DeviceInfoProvider.snapshot(buildInfo))
                }

            val sendIntent =
                Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                    type = "*/*"
                    putExtra(
                        Intent.EXTRA_SUBJECT,
                        application.getString(
                            R.string.appkit_feedback_email_subject,
                            buildInfo.versionName,
                            buildInfo.gitSha,
                        ),
                    )
                    putExtra(Intent.EXTRA_TEXT, body)
                    putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(attachments))
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            application.startActivity(Intent.createChooser(sendIntent, null).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        }

        private fun fileUri(file: File): Uri =
            FileProvider.getUriForFile(application, "${application.packageName}.feedback.fileprovider", file)
    }
