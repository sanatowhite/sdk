package io.sanato.apptemplate.demo

import android.content.Context

/**
 * `:debug-tools` is a `debugImplementation` dependency — this build has none of its symbols, so
 * the row is SKIPPED with the reason instead of disappearing. The `debug` flavour of this file
 * runs the real probe.
 */
internal fun debugToolsProbe(context: Context): ProbeResult {
    require(context.packageName.isNotEmpty())
    throw CapabilitySkipped("debug builds only (:debug-tools is debugImplementation)")
}
