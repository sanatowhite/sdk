package io.sanato.apptemplate.di

import android.app.Application
import dagger.Module
import dagger.Provides
import dagger.hilt.InstallIn
import dagger.hilt.components.SingletonComponent
import dagger.multibindings.IntoSet
import io.sanato.appkit.core.data.UserSettingsRepository
import io.sanato.appkit.core.init.AppInitializer
import io.sanato.appkit.core.init.Eager
import io.sanato.appkit.core.telemetry.Telemetry
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.plus
import javax.inject.Singleton

/**
 * 把"用户到底同不同意"这件事从设置页接到遥测装配上。
 *
 * 缺陷回顾:设置页的 "Share diagnostics" 开关把偏好写进 DataStore,而
 * `FirebaseTelemetry`/`LogKitTelemetry` 各自写死 `isEnabled = true`、`CompositeTelemetry`
 * 无条件扇出——**没有任何一个类读过这个偏好**。承诺有一个开关,实际没有,比没有开关更糟。
 *
 * 三个模块各管一段,`:` `:app` 是唯一同时知道两边的:
 *  - `:core-data` 拥有偏好(`UserSettings.telemetryEnabled`,默认 **true**，即 opt-out);
 *  - `:core-telemetry` 拥有开关契约(`Telemetry.setCollectionEnabled`,`CompositeTelemetry`
 *    负责扇出与短路);
 *  - `:telemetry-firebase` / `LogKitTelemetry` 在收到开关时真的关掉自己的采集。
 *
 * 接上这条线之后,偏好变化在**同一次进程里**就生效,不需要重启(用户关掉开关的下一秒
 * 不再有事件离开设备)。
 */
@Module
@InstallIn(SingletonComponent::class)
object TelemetryConsentModule {
    /**
     * `@Eager` 不是随手选的:
     *  - `StartupTrackerInitializer` 也是 `@Eager`,它在首帧上报 TTID;
     *  - `CrashReportingInitializer` 是 `@Deferred`,会把上次崩溃的遗留文件补报出去。
     *
     * 两者都可能在 `@Deferred` 组跑批之后/之中发生,所以"读到偏好"必须和它们同组、且
     * 越早启动越好。读取本身是 IO(`Dispatchers.IO`),不阻塞 `Application.onCreate`。
     *
     * 后端在**构造时是关闭的**,由这条线读盘后再打开。默认偏好是 `true`(opt-out),所以
     * "打开"是常态;但读失败或读得比首帧还慢时,方向仍然是安全的:丢几条事件,而不是在没有
     * 依据的情况下开始上报。
     */
    @Provides
    @IntoSet
    @Eager
    fun provideTelemetryConsentInitializer(
        telemetry: Telemetry,
        userSettingsRepository: UserSettingsRepository,
    ): AppInitializer =
        TelemetryConsentInitializer(
            telemetry = telemetry,
            telemetryEnabled = userSettingsRepository.settings.map { it.telemetryEnabled },
        )
}

/**
 * 把持久化的同意偏好持续喂给 [Telemetry]。
 *
 * [scope] 可注入只为了可测:生产用构造参数默认值(应用级 `SupervisorJob`,子协程失败
 * 不会连坐),测试传 `TestScope`。
 */
class TelemetryConsentInitializer(
    private val telemetry: Telemetry,
    private val telemetryEnabled: Flow<Boolean>,
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
) : AppInitializer {
    override fun init(application: Application) {
        scope.launch {
            telemetryEnabled
                .distinctUntilChanged()
                // 读 DataStore 失败(磁盘错误等)绝不能把进程带走:`viewModelScope` 之外的
                // 裸 `launch` 里抛出去的异常会一路走到 `Thread.uncaughtExceptionHandler`
                // -> `CrashRecorder` -> 每次启动都崩。这里选择 fail-closed:什么都不应用,
                // 后端保持构造时的"关闭"状态(见 FirebaseTelemetry)。
                .catch { error ->
                    runCatching {
                        // 有意用 Log 而不是 LogKit:此刻 LogKit 可能还没装好,而这条线本身
                        // 就是"诊断没准备好"的兜底,不能再依赖诊断。
                        android.util.Log.w("TelemetryConsent", "could not read telemetry consent", error)
                    }
                }.collect { enabled -> telemetry.setCollectionEnabled(enabled) }
        }
    }
}
