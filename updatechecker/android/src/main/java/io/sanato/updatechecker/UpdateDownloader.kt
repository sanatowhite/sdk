package io.sanato.updatechecker

import android.app.DownloadManager
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

/**
 * 只新增文件,不改动任何现有公开签名(见 CLAUDE.md 的 :updatechecker 四条铁律)。
 * 包装 internal 的 [ApkDownloader],补上进度观察能力。
 *
 * 轮询的实现保证 collect 取消时自动停止、不泄漏——`delay()` 本身就是一个
 * 挂起点,协程取消会在下一次 `delay()` 处自然抛出并结束这个 flow,不需要
 * 额外注册/反注册任何监听器。
 *
 * 校验(`ApkVerifier`)是对整个文件的读 + `PackageManager` 解析,所以它被显式
 * 放在 `Dispatchers.IO`:这个 flow 的消费方是主线程 scope(`:feature-update` 的
 * `viewModelScope`),在收集线程上算 SHA-256 就是 ANR。
 */
class UpdateDownloader(
    private val context: Context,
) {
    /** 发起下载,持续 emit 进度直到 [UpdateDownloadState.ReadyToInstall] 或 [UpdateDownloadState.Failed]。 */
    fun download(info: UpdateInfo): Flow<UpdateDownloadState> =
        flow {
            if (!UpdateUrlPolicy.isHttps(info.apkUrl)) {
                emit(UpdateDownloadState.Failed(UpdateUrlPolicy.rejection("apkUrl", info.apkUrl)))
                return@flow
            }
            val downloadId = ApkDownloader.enqueue(context, info)
            val downloadManager = context.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager

            emit(UpdateDownloadState.InProgress(bytesDownloaded = 0L, totalBytes = 0L))

            while (true) {
                val progress = queryProgress(downloadManager, downloadId)
                if (progress == null) {
                    // A row that is gone is *not* "still running". DownloadManager's row can
                    // disappear (provider data cleared, DownloadManager.remove(), the download
                    // provider's database reset) long before the task finishes. Reporting
                    // STATUS_RUNNING for it — which is what this used to do — made the flow
                    // emit InProgress every 500 ms forever: it never emitted Failed and never
                    // completed, and :feature-update's Downloading dialog is modal with no
                    // escape, so the user was stuck until they killed the app.
                    discard(downloadManager, downloadId, ApkDownloader.downloadedFile(context, info))
                    emit(UpdateDownloadState.Failed("download already gone"))
                    return@flow
                }
                when (progress.status) {
                    DownloadManager.STATUS_SUCCESSFUL -> {
                        val file = ApkDownloader.downloadedFile(context, info)
                        emit(UpdateDownloadState.Verifying(file))
                        val verdict = withContext(Dispatchers.IO) { ApkVerifier.verify(context, file, info) }
                        if (verdict is ApkVerification.Rejected) {
                            Log.w(TAG, "refusing the downloaded update: ${verdict.reason}")
                            discard(downloadManager, downloadId, file)
                            emit(UpdateDownloadState.Failed(verdict.reason))
                        } else {
                            // Remembered so install() can re-run the same comparison instead of
                            // trusting that the file at this path is still the one verified here.
                            VerifiedApkStore.remember(file, info)
                            emit(UpdateDownloadState.ReadyToInstall(file))
                        }
                        return@flow
                    }

                    DownloadManager.STATUS_FAILED -> {
                        discard(downloadManager, downloadId, ApkDownloader.downloadedFile(context, info))
                        emit(UpdateDownloadState.Failed("Download failed (status=${progress.status})"))
                        return@flow
                    }

                    else -> {
                        emit(UpdateDownloadState.InProgress(progress.bytesDownloaded, progress.totalBytes))
                    }
                }
                delay(POLL_INTERVAL_MILLIS)
            }
        }.distinctUntilChanged()

    /**
     * 引导用户安装已下载并校验通过的 APK。FileProvider authority 必须继续用
     * SDK 自己的 `${applicationId}.versioncheck.fileprovider`,不要误用宿主
     * app 的 authority——那是两个不同 `<provider>` 声明,用错会直接
     * `IllegalArgumentException`。
     *
     * 这个方法**不信任**传进来的 file:下载落点在外部存储、文件名可预测,API ≤ 29
     * 上拿到 `WRITE_EXTERNAL_STORAGE` 的应用可以在"校验通过"到"用户点安装"之间把
     * 同名文件换掉。所以这里重跑 [ApkVerifier](有校验记录时连 `sha256`/`versionCode`
     * 一起比,没有记录时至少比包名+签名),不符就删文件、拒绝安装;通过后从
     * 应用私有存储里的副本安装,堵住"安装器读之前再换一次"的窗口。
     *
     * 公开签名 `install(file: File)` 不能改(API 只增不减),所以失败只能记日志
     * + 不安装,没有返回值可给。
     */
    fun install(file: File) {
        val expected = VerifiedApkStore.expectationFor(file)
        installScope.launch {
            val verdict =
                try {
                    if (expected != null) {
                        ApkVerifier.verify(context, file, expected)
                    } else {
                        ApkVerifier.verifyIdentity(context, file)
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "could not verify ${file.name} before installing it", e)
                    ApkVerification.Rejected("verification failed")
                }
            if (verdict is ApkVerification.Rejected) {
                Log.w(TAG, "refusing to install ${file.name}: ${verdict.reason}")
                VerifiedApkStore.forget(file)
                file.delete()
                return@launch
            }
            val staged = ApkInstaller.stage(context, file) ?: return@launch
            mainHandler.post { ApkInstaller.launch(context.applicationContext, staged) }
        }
    }

    /** Bytes that failed verification are never left behind for somebody else to install. */
    private fun discard(
        downloadManager: DownloadManager,
        downloadId: Long,
        file: File,
    ) {
        file.delete()
        // remove() throws IllegalArgumentException for an id DownloadManager no longer knows
        // (which is one of the ways we get here).
        runCatching { downloadManager.remove(downloadId) }
    }

    /** Returns `null` when DownloadManager has no row at all for [downloadId] — distinct from "the row says running". */
    private fun queryProgress(
        downloadManager: DownloadManager,
        downloadId: Long,
    ): DownloadProgress? {
        downloadManager.query(DownloadManager.Query().setFilterById(downloadId)).use { cursor ->
            if (!cursor.moveToFirst()) return null
            val status = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS))
            val downloaded =
                cursor.getLong(
                    cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR),
                )
            val total = cursor.getLong(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES))
            return DownloadProgress(status, downloaded, total)
        }
    }

    private data class DownloadProgress(
        val status: Int,
        val bytesDownloaded: Long,
        val totalBytes: Long,
    )

    private companion object {
        const val POLL_INTERVAL_MILLIS = 500L
        const val TAG = "UpdateChecker"

        /**
         * install() is fire-and-forget (its public signature returns Unit), and the verification
         * it has to redo is a full file read — so it runs here rather than on the caller, which
         * is a Compose click handler on the main thread.
         */
        val installScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

        val mainHandler = Handler(Looper.getMainLooper())
    }
}
