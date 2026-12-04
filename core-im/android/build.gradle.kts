plugins {
    alias(libs.plugins.sanato.android.library)
    alias(libs.plugins.sanato.android.library.published)
    alias(libs.plugins.sanato.api.check)
}

android {
    namespace = "io.sanato.appkit.core.im"

    // No src/testFixtures sources yet — leaving the convention default on would
    // publish an empty -test-fixtures.aar (same reasoning as :core-common).
    testFixtures.enable = false
}

dependencies {
    // AppResult<T> + Flow are on every public signature.
    api(project(":core-common"))
    api(libs.kotlinx.coroutines.android)
    // IME1/DSK/HKDF live one layer below this module (docs/im-sdk-architecture.md §2).
    // They are part of the public contract here: ImSealer's default implementation
    // and ImSessionManager expose Ime1Routing/Ime1SessionKeys through their own types.
    api(project(":core-im-crypto"))

    // Wire-envelope JSON is an implementation detail: no kotlinx.serialization
    // type may appear in a published signature.
    implementation(libs.kotlinx.serialization.json)

    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.turbine)
    testImplementation(libs.org.json)
}
