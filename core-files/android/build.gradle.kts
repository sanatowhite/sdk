plugins {
    alias(libs.plugins.sanato.android.library)
    alias(libs.plugins.sanato.android.library.published)
    alias(libs.plugins.sanato.api.check)
}

android {
    namespace = "io.sanato.appkit.core.files"
}

dependencies {
    // AppResult<T> 出现在公开签名里（读写失败要能被宿主分类处理）。
    api(project(":core-common"))

    // Atomic write 走协程（`suspend` + 可注入的 IO dispatcher）。
    api(libs.kotlinx.coroutines.android)

    // `ObjectStore` 的构造函数签名里直接出现 `Json` / `KSerializer`，所以这里必须是 `api()`：
    // 用 `implementation()` 的话消费方拿到 AAR 后无法编译 "the class Json is not on the compile classpath"。
    api(libs.kotlinx.serialization.json)

    // JUnit4 由 sanato.android.library 统一注入；这里只补协程测试需要的 runTest。
    testImplementation(libs.kotlinx.coroutines.test)
}
