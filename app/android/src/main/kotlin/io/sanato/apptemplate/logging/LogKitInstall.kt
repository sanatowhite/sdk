package io.sanato.apptemplate.logging

import android.app.Application
import io.sanato.appkit.core.data.UserSettingsDataStoreCorruption
import io.sanato.apptemplate.BuildConfig
import io.sanato.logkit.LogKit
import io.sanato.logkit.LogKitConfig

/**
 * 配置集中在一处,而不是散在 `attachBaseContext` 里——`LogKit.install()` 必须
 * 在 Hilt 之前跑,这个类因此也刻意不用任何 DI。
 */
object LogKitInstall {
    fun install(application: Application) {
        val config =
            LogKitConfig
                .Builder()
                // debug/staging 镜像到 logcat 方便本地看,release 关掉省 CPU。
                .setMirrorToLogcat(BuildConfig.DEBUG)
                .putMetadata("appVersionName", BuildConfig.VERSION_NAME)
                .putMetadata("gitSha", BuildConfig.GIT_SHA)
                .build()
        LogKit.install(application, config)
        installUserSettingsCorruptionReporting()
    }

    /**
     * `:core-data` 在设置文件损坏时会把它重置成默认值(见 `UserSettingsDataStore` 的
     * `corruptionHandler`),用户那一刻丢掉的是主题/语言/同意版本。重置必须留痕,否则
     * 用户只会看到"我的设置自己变回去了"而没有任何解释。
     *
     * 注册时机很关键:`:core-data` 的 DataStore 是"读到坏文件那一刻"才发现的,而那份读取
     * 可能发生在任何一个 `@Eager` initializer 里(Dagger 的 `Set` 没有顺序保证)。所以这
     * 里放在 `LogKit.install()` 之后、**DI 组装之前**——那时还没有任何组件能读 DataStore。
     */
    internal fun installUserSettingsCorruptionReporting() {
        UserSettingsDataStoreCorruption.onReset = { cause ->
            // 这条线本身是"诊断出问题"的兜底:写日志失败不能反过来影响 DataStore 的恢复。
            runCatching { LogKit.e("Settings", "user_settings is corrupt; preferences were reset to defaults", cause) }
            Unit
        }
    }
}
