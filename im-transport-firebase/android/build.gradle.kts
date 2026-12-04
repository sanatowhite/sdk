plugins {
    alias(libs.plugins.sanato.android.library)
    alias(libs.plugins.sanato.android.library.published)
    alias(libs.plugins.sanato.api.check)
}

android {
    namespace = "io.sanato.appkit.im.transport.firebase"

    testFixtures.enable = false

    testOptions {
        unitTests.isReturnDefaultValues = true
    }
}

dependencies {
    // ImTransport/ImEnvelope/ImError are the module's own public surface.
    api(project(":core-im"))

    // The RTDB driver is REST + SSE over plain OkHttp — no Firebase SDK on the
    // classpath at all. That keeps the module usable on iOS (REST is the only
    // RTDB path there, Package.swift stays zero-dependency) and keeps
    // `com.google.firebase.*` out of the published POM. See README's
    // "为什么这里没有 firebase-database 依赖".
    implementation(project(":core-net"))
    implementation(libs.okhttp)
    implementation(libs.kotlinx.serialization.json)

    testImplementation(libs.okhttp.mockwebserver)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.turbine)
}
