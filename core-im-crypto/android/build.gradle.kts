plugins {
    id("com.android.library")
    // Deliberately no `sanato.android.library`: that convention plugin injects
    // androidx-core-ktx / coroutines-android / javax.inject into the published
    // AAR, which would break this module's "zero runtime dependencies" rule
    // (docs/im-sdk-architecture.md §10.3). The two plugins below are pure
    // publishing/API mix-ins — they cannot add a dependency or touch
    // defaultConfig (see SanatoPublishedLibraryConventionPlugin's KDoc).
    alias(libs.plugins.sanato.android.library.published)
    alias(libs.plugins.sanato.api.check)
}

android {
    namespace = "io.sanato.appkit.core.im.crypto"
    compileSdk = 37

    defaultConfig {
        minSdk = 24
        // targetSdk is deliberately not set (AGP 9 deprecated it for libraries).
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }

    // Java 11 — the repo-wide rule for every published module: consumers may
    // still be on older AGP/JDK. No kotlinOptions {} — built-in Kotlin follows
    // compileOptions.targetCompatibility.
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }
}

dependencies {
    // Intentionally empty: JDK only (javax.crypto / java.security /
    // java.util.zip). The whole point of this module is that it can be audited
    // and mirrored on its own — see docs/im-sdk-architecture.md §10.3.
    //
    // Test-only: fixtures are JSON, parsed with org.json so the same files can
    // be read by the iOS/server fixture tests without pulling kotlinx-serialization
    // into a "zero dependency" module's production classpath.
    testImplementation(libs.junit4)
    testImplementation(libs.org.json)
}
