plugins {
    alias(libs.plugins.sanato.android.library)
    alias(libs.plugins.sanato.android.hilt)
    alias(libs.plugins.sanato.android.library.published)
    alias(libs.plugins.sanato.api.check)
}

android {
    namespace = "io.sanato.appkit.im.hilt"

    testFixtures.enable = false
}

dependencies {
    // ImClient/ImStore/ImSealer/ImEnvelope are on the provider return types.
    api(project(":core-im"))
    // Ime1Codec/ImDeviceKeyStore are the concrete defaults this module wires.
    api(project(":core-im-crypto"))
    // ImError.toAppError() returns :core-net's AppError, which is therefore part
    // of this module's published signature.
    api(project(":core-net"))
    // javax.inject + Hilt come from sanato.android.library / sanato.android.hilt.
    //
    // Deliberately no transport dependency: the host picks Slack/Firebase/Relay
    // with one `@Binds` (docs/im-sdk-architecture.md §9.6), and deliberately no
    // :core-auth dependency (avoiding the three-way bridge documented in §9.2 —
    // the SessionScopedStore binding lives in :app).
}
