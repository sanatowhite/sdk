package buildlogic

import com.android.build.api.dsl.CommonExtension
import org.gradle.api.Project

/**
 * 只配置真正跨 Library/Application 共通、且直接挂在 CommonExtension 本身的字段。
 *
 * ⚠️ 实测发现（AGP 9.3.1）：`defaultConfig { }` / `compileOptions { }` / `packaging { }`
 * 这几个 block 级 DSL 已经不在 CommonExtension 这个共享基类上了——CommonExtension
 * 去掉泛型参数之后收得比预期更窄，这几个方法只在具体的 LibraryExtension /
 * ApplicationExtension 上才能解析到。所以 minSdk / compileOptions / packaging
 * 挪到各自的 convention plugin 里对具体类型直接配置，这里只留 compileSdk。
 *
 * `coreLibraryDesugaring` 依赖【不】放在这里——它曾经是共通的，但发布 SDK 之后
 * library 模块（`sanato.android.library`）刻意关掉了 desugaring（全仓零处使用
 * `java.time`/`java.util.stream`/`Optional`，开着是纯白开销，且给消费方留下隐性
 * 契约：库字节码一旦引用被 desugar 的 API，消费方不开同款开关就是运行期
 * `NoClassDefFoundError`）。只有 `:app`（`sanato.android.application`）还需要它，
 * 依赖声明挪到那个 convention plugin 里，和 `isCoreLibraryDesugaringEnabled` 的
 * 开关放在一起，避免两处独立漂移。
 */
internal fun Project.configureAndroidCommon(extension: CommonExtension) {
    extension.compileSdk = libs.ver("compileSdk").toInt()
    // Android 17 起 SDK 有小版本（37.0/37.1/37.2）。单独声明，别把 compileSdk
    // 写成字符串 "37.1"——那是 AGP 9 之前的写法。
    //
    // ⚠️ 这个值不是内部细节：AGP 会把它逐字写进 AAR 的
    // `minCompileMinorSdk`，接入方低于它直接编译失败。所以这里读的是**保守的默认值**，
    // 只有 compose 消费者才通过 [applyComposeCompileSdkFloor] 抬到 37.1。
    libs.findVersion("compileSdkMinor").orElse(null)?.requiredVersion?.toIntOrNull()?.let {
        extension.compileSdkMinor = it
    }
}

/**
 * 给"编译期吃 compose 的模块"抬 compileSdk 小版本。
 *
 * 为什么必须单独抬、而不是把全局默认设成 1：compose 1.13.0 的 AAR metadata 要求
 * 接入方 compileSdk ≥ 37.1，而**我们自己编译时**也受这条约束（我们是它的消费者）。
 * 但 AGP 默认会把"库自己的 compileSdk"写进库的 `minCompileSdk`/`minCompileMinorSdk`，
 * 所以全局抬到 1 等于顺手把 :updatechecker / :logkit / :backupkit 这些零依赖 SDK
 * 的接入门槛也抬到 37.1（实测过：接入方 compileSdkMinor=0 时，报错列表里就有
 * `core-common-hilt` 这类根本不含 compose 的模块）。只给真正需要的最小集合抬，
 * 接入方才不会被一套 UI 组件库拖着升级。
 */
internal fun Project.applyComposeCompileSdkFloor(extension: CommonExtension) {
    val floor =
        libs
            .findVersion("composeCompileSdkMinor")
            .orElse(null)
            ?.requiredVersion
            ?.toIntOrNull()
            ?: return
    val current = extension.compileSdkMinor ?: 0
    if (floor > current) extension.compileSdkMinor = floor
}
