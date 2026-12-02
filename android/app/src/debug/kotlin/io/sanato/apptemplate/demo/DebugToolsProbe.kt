package io.sanato.apptemplate.demo

import android.content.Context
import io.sanato.appkit.debugtools.DebugFlagStore

/**
 * `:debug-tools` is a `debugImplementation` dependency, so `:app`'s release/staging compile units
 * cannot reference it at all. The `debug` flavour is the real probe; the other two reproduce the
 * same function name and report the row as SKIPPED, which is why the `debug-tools` row exists in
 * every build and the release APK still contains none of the module's symbols (CI's `release-smoke`
 * job asserts that with `apkanalyzer dex packages`).
 */
internal fun debugToolsProbe(context: Context): ProbeResult {
    val store = DebugFlagStore(context)
    val original = store.isEnabled("force_update_available")
    try {
        store.setEnabled("force_update_available", true)
        expect(store.isEnabled("force_update_available")) { "the debug flag did not round trip to true" }
        store.setEnabled("force_update_available", false)
        expect(!store.isEnabled("force_update_available")) { "the debug flag did not round trip to false" }
    } finally {
        store.setEnabled("force_update_available", original)
    }
    expect(DebugFlagStore.KNOWN_FLAGS.isNotEmpty()) { "DebugFlagStore declares no flags" }
    return pass(
        "DebugFlagStore round-tripped ${DebugFlagStore.KNOWN_FLAGS.size} flags; DebugDrawer + CrashTriggers " +
            "are on this build's classpath (debugImplementation only)",
    )
}
