plugins {
    alias(libs.plugins.sanato.android.library)
    alias(libs.plugins.sanato.android.library.published)
    alias(libs.plugins.sanato.api.check)
}

android {
    namespace = "io.sanato.appkit.core.flags"

    // Same reasoning as :core-common — this module ships no src/testFixtures
    // source, so leaving the convention plugin's testFixtures.enable=true on
    // would add an empty, published -test-fixtures.aar to the JitPack index.
    testFixtures.enable = false
}

dependencies {
    // AppResult<T> is the return type of refresh()/refreshIfStale()/setLocalOverride().
    api(project(":core-common"))

    // Flow is the return type of Flags.observe()/Flags.diagnostics.
    api(libs.kotlinx.coroutines.android)

    // JUnit4 is injected by sanato.android.library; only the coroutine test
    // runtime for runTest is added here.
    testImplementation(libs.kotlinx.coroutines.test)
}
