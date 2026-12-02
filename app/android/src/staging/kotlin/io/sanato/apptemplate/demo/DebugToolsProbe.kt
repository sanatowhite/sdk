package io.sanato.apptemplate.demo

import android.content.Context

/**
 * Staging is a release-like build with no `:debug-tools` dependency, so this row is SKIPPED here
 * for the same reason as in `release`.
 */
internal fun debugToolsProbe(context: Context): ProbeResult {
    require(context.packageName.isNotEmpty())
    throw CapabilitySkipped("debug builds only (:debug-tools is debugImplementation)")
}
