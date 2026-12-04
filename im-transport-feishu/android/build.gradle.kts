plugins {
    alias(libs.plugins.sanato.android.library)
    alias(libs.plugins.sanato.android.library.published)
    alias(libs.plugins.sanato.api.check)
}

android {
    namespace = "io.sanato.appkit.im.transport.feishu"

    testFixtures.enable = false

    testOptions {
        // MockWebServer is a real socket on localhost; nothing here touches
        // android.*, but keeping the switch on makes `Log`-style helpers usable
        // from tests without surprises.
        unitTests.isReturnDefaultValues = true
    }
}

dependencies {
    // ImTransport/ImEnvelope/ImError are the module's own public surface.
    api(project(":core-im"))

    // OkHttp + :core-net are an implementation detail: the public constructors
    // take a FeishuApi / FeishuCredentialProvider (our types), never OkHttpClient
    // or Retrofit (ADR 0009 / ADR 0011 — a vendor type in a published signature
    // would force the dependency onto every consumer).
    implementation(project(":core-net"))
    implementation(libs.okhttp)
    implementation(libs.kotlinx.serialization.json)

    testImplementation(libs.okhttp.mockwebserver)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.turbine)
}
