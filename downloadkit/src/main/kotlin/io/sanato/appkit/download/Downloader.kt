package io.sanato.appkit.download

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat
import io.sanato.appkit.core.net.HttpClientFactory
import io.sanato.appkit.core.net.RetryInterceptor
import io.sanato.appkit.download.engine.OkHttpDownloadEngine
import io.sanato.appkit.download.notify.AndroidDownloadNotifier
import io.sanato.appkit.download.notify.DownloadNotifier
import io.sanato.appkit.download.notify.DownloadService
import io.sanato.appkit.download.queue.DownloadQueue
import io.sanato.appkit.download.store.TaskStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import okhttp3.OkHttpClient
import kotlin.time.Duration

/**
 * Public entry point. Two ways in, and they differ in one thing only — how
 * many instances exist:
 *
 *  - [getInstance] is the **convenience** for an app that wants exactly one
 *    downloader, process-wide. Same accessor shape as
 *    [android.app.DownloadManager]/`androidx.work.WorkManager`, and necessary
 *    for the same reason: `notify.DownloadService` is instantiated by the OS,
 *    not by application code, so it has no constructor-injection path to reach
 *    whichever [Downloader] the rest of the app is using — it looks one up via
 *    [getInstance]. A transfer on any *other* instance therefore has no
 *    foreground service behind it.
 *  - The public `Downloader(context, config, …)` constructor creates an
 *    **independent** instance with its own queue, task store and coroutine
 *    scope. Two instances never share task state: an in-flight task of one is
 *    invisible to [tasks] of the other. Use it for a second, isolated transfer
 *    lane (a demo with two labs, a test harness, a single-purpose module with
 *    its own cache directory).
 *
 * Everything is per-instance: the queue, the on-disk [store.TaskStore], the
 * scope. What is *shared* when you build a second instance: the
 * [OkHttpClient] you hand in (pass a separate derived client if the two lanes
 * should not compete for one dispatcher), the app-wide notification channel
 * and the single aggregate notification id — and the service itself, which
 * only ever drives [getInstance]'s task list.
 *
 * ⚠️ Two instances pointed at the same [DownloadConfig.downloadDir] will fight
 * over the same `.part`/`.meta` files: give each one its own directory.
 *
 * ### What a process restart does, and does not, resume
 *
 * Checkpoints found on disk come back as [DownloadState.Paused] and stay there
 * until the host calls [resume] — a restored task never starts on its own (see
 * `store/TaskStore.kt` for why that is a security property, not a convenience).
 * The exceptions:
 * - a checkpoint whose credential headers could not be written (download
 *   directory on external storage) comes back as [DownloadState.Failed] with
 *   [DownloadError.CredentialsUnavailable]; re-[enqueue] it with headers.
 * - a checkpoint outside [DownloadConfig.downloadDir] (`destDir`) is not
 *   restored at all.
 *
 * Construction takes a real [Context] and wires a real [OkHttpClient] +
 * on-disk [store.TaskStore] + `queue.DownloadQueue`; the actual transfer work
 * runs on this instance's own [CoroutineScope], independent of any
 * particular `Activity`/`Service` lifecycle — a task keeps making progress
 * whether or not anything is currently observing [tasks].
 */
class Downloader internal constructor(
    private val appContext: Context,
    private val queue: DownloadQueue,
    internal val notifier: DownloadNotifier,
    private val notificationsEnabled: Boolean,
) {
    /**
     * Host-facing constructor: an independent downloader with an explicit
     * [DownloadConfig], no process-wide state involved.
     *
     * Prefer [getInstance] when the app needs the foreground-service +
     * notification path (`config.notificationsEnabled = true` with a service
     * the OS can resume), because [notify.DownloadService] can only look up
     * the singleton. See this class's KDoc for what two live instances share
     * and for the one rule that matters: one `downloadDir` per instance.
     */
    constructor(
        context: Context,
        config: DownloadConfig = DownloadConfig.default(context),
        client: OkHttpClient = downloadOkHttpClient(HttpClientFactory.okHttpClient()),
        notifier: DownloadNotifier? = null,
    ) : this(
        context.applicationContext,
        newQueue(context.applicationContext, config, client),
        notifier ?: AndroidDownloadNotifier(context.applicationContext),
        config.notificationsEnabled,
    )

    /** Every known task, most recently changed first is *not* guaranteed — this is queue order, not history order. */
    val tasks: StateFlow<List<DownloadTask>> get() = queue.tasks

    /**
     * Enqueues [request]. Calling this again with an equivalent request
     * (same [DownloadRequest.url] + [DownloadRequest.fileName] — e.g. after a
     * process restart) is idempotent: it resumes the existing task rather
     * than starting a duplicate transfer. Returns the derived task id.
     *
     * Two cases are deliberately *not* idempotent:
     * - A task whose credentials were never persisted (external download
     *   directory — see `store/TaskStore.kt`) comes back as
     *   [DownloadState.Failed] with [DownloadError.CredentialsUnavailable];
     *   calling this again **replaces** it with the fresh request, headers
     *   included. This is the documented way to continue such a task.
     * - A [DownloadRequest.fileName] that is a path (or `.`/`..`/blank/too long)
     *   never reaches this method: [DownloadRequest]'s constructor throws
     *   [IllegalArgumentException] at the call site.
     */
    fun enqueue(request: DownloadRequest): String {
        val id = queue.enqueue(request)
        if (notificationsEnabled) DownloadService.ensureStarted(appContext)
        return id
    }

    fun pause(id: String) = queue.pause(id)

    fun resume(id: String) {
        queue.resume(id)
        if (notificationsEnabled) DownloadService.ensureStarted(appContext)
    }

    fun cancel(id: String) = queue.cancel(id)

    fun cancelAll() = queue.cancelAll()

    /** `null` once/if [id] is not (or no longer) known — e.g. it was never enqueued, or [cancel] already dropped it. */
    fun observe(id: String): Flow<DownloadState?> =
        tasks.map { list -> list.find { it.id == id }?.state }.distinctUntilChanged()

    /**
     * Always `true` below API 33 (the permission didn't exist yet). Callers
     * decide when/whether to request it — `:downloadkit` never prompts on
     * its own; a task without this permission still downloads normally, it
     * just has no visible notification (see [DownloadNotifier]'s contract).
     */
    fun hasNotificationPermission(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            ContextCompat.checkSelfPermission(appContext, Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED

    companion object {
        @Volatile
        private var instance: Downloader? = null

        /**
         * Test-only escape hatch. [instance] otherwise persists for the whole
         * process (by design — see the class KDoc), which includes surviving
         * across test methods that share a JVM/classloader (Robolectric only
         * spins up a fresh one when `@Config` actually differs between
         * methods) — without this, a later test's [getInstance] call would
         * silently return an earlier test's instance, pointed at a
         * `DownloadConfig.downloadDir` that test's own cleanup already deleted.
         */
        internal fun resetForTesting() {
            instance = null
        }

        /**
         * [config]/[client]/[notifier] are only consulted the *first* time this
         * is called for the process — same "first caller wins" contract as
         * `WorkManager.getInstance`. A consumer that needs a specific
         * configuration should call this once, early (e.g. from
         * `Application.onCreate`), before any other call site can race it with
         * defaults. For an independent instance instead, use the public
         * `Downloader(context, config, …)` constructor.
         */
        fun getInstance(
            context: Context,
            config: DownloadConfig = DownloadConfig.default(context),
            client: OkHttpClient = downloadOkHttpClient(HttpClientFactory.okHttpClient()),
            notifier: DownloadNotifier? = null,
        ): Downloader =
            instance ?: synchronized(this) {
                instance ?: Downloader(context.applicationContext, config, client, notifier).also { instance = it }
            }

        private fun newQueue(
            context: Context,
            config: DownloadConfig,
            client: OkHttpClient,
        ): DownloadQueue {
            // External storage is readable by other apps on API 24-28, so a
            // sidecar there may not carry the request's credential headers.
            val store =
                TaskStore(
                    downloadDir = config.downloadDir,
                    redactCredentialHeaders = DownloadConfig.isOnExternalStorage(context, config.downloadDir),
                )
            val engine = OkHttpDownloadEngine(client, allowedRedirectHosts = { config.allowedRedirectHosts })
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
            return DownloadQueue(
                scope = scope,
                config = config,
                store = store,
                engine = engine,
                initialTasks = store.loadAll(),
            )
        }

        /**
         * `:core-net`'s [HttpClientFactory.okHttpClient] sets `callTimeout(30s)`
         * / `readTimeout(15s)` — both fatal to any transfer larger than a few
         * seconds. Same derivation pattern as `ws.WebSocketFactory.webSocketOkHttpClient`:
         * never hand `HttpClientFactory`'s client directly to [Downloader],
         * always derive through this first. [RetryInterceptor]'s blocking
         * `Thread.sleep` retries are also removed — `queue.DownloadQueue` has
         * its own attempt/backoff policy ([DownloadRetryPolicy]); stacking both
         * would multiply retries and hold an OkHttp dispatcher thread hostage
         * for the interceptor's own sleep on top of it.
         */
        fun downloadOkHttpClient(base: OkHttpClient): OkHttpClient {
            val builder =
                base
                    .newBuilder()
                    .callTimeout(Duration.ZERO)
                    .readTimeout(Duration.ZERO)
            builder.interceptors().removeAll { it is RetryInterceptor }
            return builder.build()
        }
    }
}
