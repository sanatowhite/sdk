plugins {
    alias(libs.plugins.sanato.android.library)
    alias(libs.plugins.sanato.android.library.published)
    alias(libs.plugins.sanato.api.check)
}

android {
    namespace = "io.sanato.appkit.permissionkit"
}

dependencies {
    // Tier 0: zero internal module dependencies, AndroidX only (the same shape as
    // :safemodekit). The decision state machine is pure Kotlin and the platform call sits behind
    // an injected seam, so the module is unit-testable on the JVM.

    // The Compose entry point takes/returns the ActivityResult contract types, so they are part of
    // the public signature (ADR 0009: api, not implementation).
    api(libs.androidx.activity.compose)

    implementation(libs.androidx.compose.runtime)

    testImplementation(libs.kotlinx.coroutines.test)
}
