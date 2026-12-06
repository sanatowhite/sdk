plugins {
    alias(libs.plugins.sanato.android.library)
    alias(libs.plugins.sanato.android.library.published)
    alias(libs.plugins.sanato.api.check)
}

android {
    namespace = "io.sanato.appkit.im.transport.relay"

    testFixtures.enable = false

    testOptions {
        unitTests.isReturnDefaultValues = true
    }
}

dependencies {
    // ImTransport/ImEnvelope/ImError are this module's own public surface.
    api(project(":core-im"))

    // The device key and the V2 transcripts come from the crypto band: the relay transport signs its
    // own HTTP calls, unlike the carrier transports which just post opaque bytes.
    implementation(project(":core-im-crypto"))
    implementation(project(":core-net"))
    implementation(libs.okhttp)
    implementation(libs.kotlinx.serialization.json)

    testImplementation(libs.okhttp.mockwebserver)
    testImplementation("junit:junit:4.13.2")
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.turbine)
}
