plugins {
    alias(libs.plugins.sanato.android.library.compose)
    alias(libs.plugins.sanato.android.hilt)
    alias(libs.plugins.sanato.android.library.published)
    // 刻意不 apply sanato.api.check：和 core-ui/feature-settings/feature-feedback
    // 同样的理由——UpdateDialog 是 @Composable 函数,Compose 编译器注入的参数会随
    // 版本漂移。API 稳定性改由 consumer-smoke(Phase 10)兜底。
}

android {
    namespace = "io.sanato.appkit.feature.update"

    // 见 feature-settings/android/build.gradle.kts 同一条注释。
    resourcePrefix = "appkit_"

    // 没有 src/testFixtures 源码,关掉避免发布出一个空的 -test-fixtures.aar。
    testFixtures.enable = false

    // UpdateDialog 的 Compose 测试跑在 Robolectric 上(JVM,无模拟器),要读真实的
    // 字符串资源表才能断言按钮文案——同 :core-ui 的截图测试。只在测试期生效,
    // 不影响发布出的 AAR。
    testOptions {
        unitTests {
            isIncludeAndroidResources = true
        }
    }
}

dependencies {
    // UpdateInfo 出现在 UpdateUiState.Available/UpdateDialog 的公开签名里——
    // :feature-update 和 :updatechecker 现在同属一个发布集/同一坐标 group,
    // 用 project() 依赖,不需要额外的坐标替换(见 CLAUDE.md 里 :updatechecker
    // 加入统一发布集那条决策)。
    api(project(":updatechecker"))
    // AppScaffold 等 Compose 类型/BOM 对齐——理由见 core-ui/android/build.gradle.kts。
    api(project(":core-ui"))

    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)

    // Robolectric + Compose UI test 只用于 UpdateDialog 的"下载中对话框可关闭"
    // 回归测试(见 UpdateDialogTest);不引入 roborazzi——这里不做截图,只断言
    // 节点与回调。也不需要 androidx.compose.ui:ui-test-manifest:那个 artifact 是给
    // instrumented 测试补 ComponentActivity 声明的,Robolectric 单测不需要它
    // (去掉它这条测试依然绿)。
    testImplementation(libs.junit4)
    testImplementation(libs.robolectric)
    testImplementation(libs.androidx.compose.ui.test.junit4)
}
