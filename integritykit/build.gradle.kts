plugins {
    alias(libs.plugins.sanato.android.library)
    alias(libs.plugins.sanato.android.library.published)
    alias(libs.plugins.sanato.api.check)
}

android {
    namespace = "io.sanato.appkit.integrity"

    // 没有 src/testFixtures 源码，关掉避免发布出一个空的 -test-fixtures.aar
    // （同 :downloadkit / :core-net 的理由）。
    testFixtures.enable = false

    testOptions {
        unitTests {
            // 签名那一半必须跑真实 PackageManager 的语义（Robolectric 的
            // ShadowPackageManager 提供 signatures/signingInfo），所以既要资源
            // 也要真实的 framework 返回值，而不是全 mock。
            isIncludeAndroidResources = true
            isReturnDefaultValues = true
        }
    }
}

dependencies {
    // Tier 0：零内部模块依赖、零三方运行时依赖。整套判定（哪些信号 → 哪个 confidence、
    // 读取的证书集合怎么比对）是纯 Kotlin，平台读取全部走注入的 seam，所以整模块能在纯 JVM
    // 上测。见 CLAUDE.md 的"零依赖"一节。

    testImplementation(libs.robolectric)
    testImplementation(libs.androidx.test.core)
    testImplementation(libs.androidx.test.ext.junit)
}
