import java.util.Properties

plugins {
    id("com.android.application")
}

// 与 :app 同一套版本解析逻辑(见 ../app/build.gradle.kts 的注释)。
val smokeVersion: String =
    providers.gradleProperty("smokeVersion").orNull
        ?: Properties()
            .apply { rootDir.resolve("../../version.properties").inputStream().use(::load) }
            .getProperty("sdkVersion")
        ?: error("version.properties is missing sdkVersion=")

/**
 * 这个模块存在的唯一理由：锁住"纯 Kotlin 的 SDK 模块必须能在 compileSdk 37.0 上被消费"
 * 这条不变量。
 *
 * 背景（2026-12 实测）：AGP 会把**库自己的 compileSdk 小版本**逐字写进 AAR 的
 * `aar-metadata.properties`（`minCompileMinorSdk`），接入方低于它直接编译失败。
 * compose 1.13 起要求 37.1，所以吃 compose 的模块（:core-ui / :debug-tools /
 * feature-* / :app）确实必须抬到 37.1；但那个要求**不该**泄漏给 :updatechecker /
 * :logkit / :backupkit 这种零依赖 SDK——它们是"丢进任何 app 就能用"的东西。
 *
 * 把这个 app 钉在 compileSdk**Minor 0**、只依赖不含 compose 的模块，就是把那条边界
 * 变成编译期断言：谁哪天把 compose 的 37.1 floor 提到全局默认（`compileSdkMinor`），
 * 或者让某个 *kit 意外吃上 compose，这里会立刻红。
 */
android {
    namespace = "io.sanato.appkit.smoke.kits"
    compileSdk = 37
    compileSdkMinor = 0

    defaultConfig {
        applicationId = "io.sanato.appkit.smoke.kits"
        minSdk = 24
        targetSdk = 37
        versionCode = 1
        versionName = "1.0"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    implementation(platform("com.github.sanatowhite.sdk:sdk-bom:$smokeVersion"))

    // 零内部依赖的 *kit + Tier-1 能力模块——全部必须是 compose-free 的。
    implementation("com.github.sanatowhite.sdk:updatechecker")
    implementation("com.github.sanatowhite.sdk:backupkit")
    implementation("com.github.sanatowhite.sdk:backupkit-drive")
    implementation("com.github.sanatowhite.sdk:safemodekit")
    implementation("com.github.sanatowhite.sdk:downloadkit")
    implementation("com.github.sanatowhite.sdk:core-common")
    implementation("com.github.sanatowhite.sdk:core-init")
    implementation("com.github.sanatowhite.sdk:core-data")
    implementation("com.github.sanatowhite.sdk:core-net")
    implementation("com.github.sanatowhite.sdk:core-telemetry")
    implementation("com.github.sanatowhite.sdk:core-auth")
    // IM：引擎 + 加密带 + 两条承载。全部 compose-free，且公开签名里不出现
    // OkHttp/Firebase 类型——这个 app 故意不声明 okhttp，能编译就证明 ABI 没漏。
    implementation("com.github.sanatowhite.sdk:core-im-crypto")
    implementation("com.github.sanatowhite.sdk:core-im")
    implementation("com.github.sanatowhite.sdk:im-transport-slack")
    implementation("com.github.sanatowhite.sdk:im-transport-feishu")
    implementation("com.github.sanatowhite.sdk:im-transport-firebase")
}
