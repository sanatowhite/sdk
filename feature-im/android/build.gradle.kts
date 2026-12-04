plugins {
    alias(libs.plugins.sanato.android.library.compose)
    alias(libs.plugins.sanato.android.hilt)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.sanato.android.library.published)
    // 刻意不 apply sanato.api.check：和 core-ui/feature-settings/feature-auth 同样的
    // 理由——ImConversationListScreen/ImThreadScreen 是 @Composable 函数，Compose
    // 编译器注入的 Composer/$$changed 参数会随编译器版本整体漂移，javap 快照对它们
    // 是噪音不是信号。API 稳定性改由 consumer-smoke 兜底。
}

android {
    namespace = "io.sanato.appkit.feature.im"

    // 见 feature-settings/android/build.gradle.kts 同一条注释：防的是消费方无意中
    // 声明同名字符串静默覆盖库的文案。
    resourcePrefix = "appkit_"

    // 没有 src/testFixtures 源码，关掉避免发布出一个空的 -test-fixtures.aar。
    testFixtures.enable = false
}

dependencies {
    // ImConversation/ImMessage/ImCapabilities/ImConnectionState 都出现在公开
    // @Composable 签名里。
    api(project(":core-im"))
    // UiState 出现在 ImConversationListScreen/ImThreadScreen 的参数里。
    api(project(":core-common"))
    // AppScaffold/TopAppBar 等 Compose 类型；core-ui 已经把这些声明成 api。
    api(project(":core-ui"))
    // NavGraphBuilder/NavController 出现在 imGraph() 的公开签名里。
    api(libs.androidx.navigation.compose)

    // 默认装配（ImClient 等）。宿主必须自己 @Binds 一条 ImTransport，见
    // im-hilt/android/README.md；这个模块刻意不认具体 transport。
    implementation(project(":im-hilt"))

    implementation(libs.hilt.navigation.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.kotlinx.serialization.json)

    testImplementation(libs.junit4)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.turbine)
}
