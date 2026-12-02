package io.sanato.apptemplate.demo

import android.app.Application
import android.content.Context
import io.sanato.appkit.core.auth.AuthRepository
import io.sanato.appkit.core.common.AppBuildInfo
import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.common.UiState
import io.sanato.appkit.core.data.UserSettingsRepository
import io.sanato.appkit.core.init.AppInitializer
import io.sanato.appkit.core.net.NetworkMetricsSink
import io.sanato.appkit.core.net.ws.WebSocketMetricsSink
import io.sanato.appkit.core.telemetry.RingLogBuffer
import io.sanato.appkit.core.telemetry.Telemetry
import io.sanato.appkit.core.telemetry.jank.ScreenJankReporter
import io.sanato.appkit.core.telemetry.memory.MemorySampler
import io.sanato.appkit.download.Downloader
import okhttp3.OkHttpClient
import java.io.File
import java.util.concurrent.atomic.AtomicInteger

/**
 * App-owned holder for everything a probe needs. Two responsibilities, both `:app`'s:
 *
 * 1. **Resolving the `-hilt` modules.** Every dependency below is bound by one of the seven
 *    `*-hilt` companion modules (or by a vendor module). A probe that reads one of them proves the
 *    binding resolves at runtime, which is the only way to demo a Hilt module — it has no
 *    behaviour of its own.
 * 2. **The demo's own scratch state** — a per-run directory, the loopback server and the
 *    recording telemetry, all reset per run so repeat runs are deterministic.
 */
class DemoDeps(
    val application: Application,
    val buildInfo: AppBuildInfo,
    val userSettingsRepository: UserSettingsRepository,
    val telemetry: Telemetry,
    val ringLogBuffer: RingLogBuffer,
    val memorySampler: MemorySampler,
    val networkMetricsSink: NetworkMetricsSink,
    val webSocketMetricsSink: WebSocketMetricsSink,
    val downloader: Downloader,
    val authRepository: AuthRepository,
    val authenticatedClient: OkHttpClient,
    val eagerInitializers: Set<AppInitializer>,
    val deferredInitializers: Set<AppInitializer>,
) {
    val context: Context get() = application

    val server: LoopbackServer = DemoEnvironment.loopback()

    val recording = RecordingTelemetry()

    val runId: Int = DemoEnvironment.nextRunId()

    /** Per-run scratch root; deleted and recreated so no earlier run can influence this one. */
    val workRoot: File =
        File(application.cacheDir, "demo/run-$runId").also { root ->
            root.deleteRecursively()
            root.mkdirs()
        }

    fun dir(name: String): File = File(workRoot, name).also { it.mkdirs() }
}

/** Wraps one probe: a thrown [CapabilitySkipped] is a SKIPPED row, anything else is a FAIL row. */
internal suspend fun probe(block: suspend () -> ProbeResult): ProbeResult =
    try {
        block()
    } catch (skip: CapabilitySkipped) {
        ProbeResult(CapabilityStatus.SKIPPED, skip.message ?: "skipped")
    } catch (error: Throwable) {
        ProbeResult(CapabilityStatus.FAIL, describeFailure(error))
    }

private fun describeFailure(error: Throwable): String {
    val text = "${error::class.java.simpleName}: ${error.message}"
    return if (text.length <= DETAIL_LIMIT) text else text.take(DETAIL_LIMIT - 3) + "..."
}

internal const val DETAIL_LIMIT: Int = 240

internal fun expect(
    condition: Boolean,
    message: () -> String,
) {
    if (!condition) throw AssertionError(message())
}

internal fun expect(
    condition: Boolean,
    message: String,
) = expect(condition) { message }

/** Unwraps a success, turning a module failure into a `FAIL` row detail instead of a crash. */
internal fun <T> AppResult<T>.requireSuccess(what: String): T =
    when (this) {
        is AppResult.Success -> data
        is AppResult.Failure -> throw AssertionError("$what failed: $error")
    }

/** Requires a failure and returns its error — used where the assertion is that something is rejected. */
internal fun AppResult<*>.requireFailure(what: String): Throwable =
    when (this) {
        is AppResult.Failure -> error
        is AppResult.Success -> throw AssertionError("$what was expected to be rejected but succeeded")
    }

/** `PASS` details are ≤2 lines on screen; the spec's row layout depends on that. */
internal fun detail(
    text: String,
    maxChars: Int = DETAIL_LIMIT,
): String = if (text.length <= maxChars) text else text.take(maxChars - 3) + "..."

/** Renders a `UiState` compactly for a row detail. */
internal fun <T> UiState<T>.describe(): String =
    "data=${data ?: "null"} loading=$isLoading error=${error?.message ?: "null"} empty=$isEmpty"

internal object DemoEnvironment {
    private val runCounter = AtomicInteger(0)
    private var loopback: LoopbackServer? = null
    private val rendered = LinkedHashSet<String>()

    /** The process-wide loopback server; the same port is reused for every row of a run. */
    @Synchronized
    fun loopback(): LoopbackServer = loopback ?: LoopbackServer().start().also { loopback = it }

    fun nextRunId(): Int = runCounter.incrementAndGet()

    /** Called by each demo screen as it is composed, so a row can report `rendered=yes`. */
    @Synchronized
    fun markRendered(id: String) {
        rendered += id
    }

    @Synchronized
    fun wasRendered(id: String): Boolean = id in rendered

    @Synchronized
    fun renderedScreens(): List<String> = rendered.toList()

    /** Set by `MainActivity`; the `telemetry` row drives the real jank reporter through it. */
    @Volatile
    var jankReporter: ScreenJankReporter? = null
}
