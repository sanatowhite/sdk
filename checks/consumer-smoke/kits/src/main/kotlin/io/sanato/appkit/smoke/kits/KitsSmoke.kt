package io.sanato.appkit.smoke.kits

import io.sanato.appkit.core.auth.AuthUser
import io.sanato.appkit.core.common.AppBuildInfo
import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.common.map
import io.sanato.appkit.core.net.AppError
import io.sanato.appkit.core.telemetry.NoOpTelemetry
import io.sanato.appkit.core.telemetry.Telemetry
import io.sanato.appkit.safemode.SafeModeConfig
import io.sanato.updatechecker.UpdateInfo

/**
 * 只引用 compose-free 模块的公开类型。
 *
 * 存在意义不是"跑起来"，而是让这些坐标真的进入 compile classpath 并**被真实引用**：
 * `checkDebugAarMetadata` 只检查被解析进来的依赖，而这些引用同时兼作 `api()` /
 * `implementation` 判定的回归断言（判定写错会在这里 unresolved reference）。
 */
internal object KitsSmoke {
    fun describe(
        buildInfo: AppBuildInfo,
        telemetry: Telemetry,
    ): String {
        val mapped: AppResult<String> = AppResult.Success(buildInfo).map { it.applicationId }
        telemetry.event("kits_smoke", mapOf("applicationId" to buildInfo.applicationId))
        return mapped.toString()
    }

    fun errorKind(): String = AppError.Http(code = 503, body = null).message.orEmpty()

    fun userTitle(user: AuthUser?): String = user?.displayName ?: user?.email.orEmpty()

    fun updateTitle(info: UpdateInfo): String = "${info.versionName} (${info.versionCode})"

    fun decoyUrl(config: SafeModeConfig): String = config.decoyUrl

    val noOp: Telemetry = NoOpTelemetry
}
