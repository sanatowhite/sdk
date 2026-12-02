package io.sanato.appkit.core.data

import android.content.Context
import android.util.Log
import androidx.datastore.core.DataStore
import androidx.datastore.core.handlers.ReplaceFileCorruptionHandler
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.emptyPreferences
import androidx.datastore.preferences.preferencesDataStore

private const val USER_SETTINGS_DATASTORE_NAME = "user_settings"
private const val LOG_TAG = "UserSettingsDataStore"

/**
 * "设置文件损坏 -> 整套设置被重置"的留痕出口。
 *
 * 为什么需要它:`corruptionHandler` 是**进程级**的顶层委托,`:core-data` 又刻意不依赖
 * 任何日志 SDK(它连 `:core-telemetry` 都不依赖),所以这里没法直接把 Reset 事件投递进
 * 宿主的诊断管线。宿主在启动早期设置一次 [`onReset`] 就能把这件事送进自己的日志/遥测
 * (模板里由 `:app` 的 `DiagnosticsWiringModule` 接到 `:logkit`);
 * 不设置也不会崩:同一条信息仍然会以 `Log.e` 落进 Logcat。
 *
 * ⚠️ 用户在这一刻**丢了**主题/语言/同意版本等偏好。静默重置等于让用户以为"我的设置自己
 * 变回去了",必须留痕——这条不是可选的便利,是这次修复的一部分。
 */
object UserSettingsDataStoreCorruption {
    /** 宿主可以设置一次;回调里抛异常不会影响 DataStore 的恢复流程(内部已 runCatching)。 */
    @Volatile
    var onReset: ((Throwable) -> Unit)? = null
}

/**
 * `ReplaceFileCorruptionHandler` 的实例化被单独暴露出来,因为它是这次修复里唯一
 * 能在纯 JVM 测试中断言的部分:损坏文件的端到端复现需要真实 `Context`(见
 * `UserSettingsDataStoreCorruptionTest`),而"重置成什么""有没有留痕"不需要。
 */
fun userSettingsCorruptionHandler(): ReplaceFileCorruptionHandler<Preferences> =
    ReplaceFileCorruptionHandler { cause ->
        // 顺序有意义:先留痕再决定数据,留痕本身失败(比如超长堆栈、Log 被关)也不能
        // 让恢复变成异常——那就退化成修复前的状态了。
        runCatching { Log.e(LOG_TAG, "user_settings is corrupt; resetting to defaults", cause) }
        runCatching { UserSettingsDataStoreCorruption.onReset?.invoke(cause) }
        emptyPreferences()
    }

/**
 * 顶层 `val` + `preferencesDataStore` 委托——保证每个进程只有一个 DataStore 实例。
 * `:app` 的 Hilt Module 里 `@Provides fun DataStore<Preferences> = context.userSettingsDataStore`
 * 就够了,不需要在这里再手写单例管理。
 *
 * `corruptionHandler` 是必需的:没有它,损坏的 `user_settings.preferences_pb`(写到一半
 * 被杀、闪存坏块、系统升级换了格式)会让 `data` 每次收集都抛 `CorruptionException`。
 * 只读取一次 `first()` 的宿主可能看不出来,但只要有人把 `settings: Flow` 直接收进 UI
 * 状态,就是**每次启动都崩、只能清应用数据**。`ReplaceFileCorruptionHandler` 让"坏文件"
 * 退化成"回到默认设置",并把这次重置通过 [`UserSettingsDataStoreCorruption.onReset`]
 * 和 Logcat 报出去。
 */
val Context.userSettingsDataStore: DataStore<Preferences> by preferencesDataStore(
    name = USER_SETTINGS_DATASTORE_NAME,
    corruptionHandler = userSettingsCorruptionHandler(),
)
