plugins {
    alias(libs.plugins.sanato.android.library)
    alias(libs.plugins.sanato.android.library.published)
    alias(libs.plugins.sanato.api.check)
}

android {
    namespace = "io.sanato.appkit.core.i18n"
}

dependencies {
    // AppResult<T> 出现在公开签名里。
    api(project(":core-common"))

    // Flow 是 LanguagePreference.observe() 的返回类型。
    api(libs.kotlinx.coroutines.android)

    testImplementation(libs.kotlinx.coroutines.test)

    // FrameworkLocaleApplierTest has to run on a real Android runtime to prove the
    // `SDK_INT < 33` guard: a plain JVM unit test sees SDK_INT == 0, which passes the
    // guard for the wrong reason. Robolectric at the module's own minSdk (24) is the
    // only way to assert "this is a pre-LocaleManager device".
    testImplementation(libs.robolectric)
    testImplementation(libs.androidx.test.core)
    testImplementation(libs.androidx.test.ext.junit)
}
