package io.sanato.apptemplate.demo

/**
 * The row table: `id` → Gradle coordinate. Ordering lives in [runCapabilityProbes] (Tier 1, Tier 0,
 * Tier 2, Tier 3, tools), because the spec fixes the section order and the row ids are shared with
 * the iOS demo.
 *
 * The `sdk-bom` row exists on this side only: the BOM is a constraint-only artifact with no
 * runtime behaviour, so its row asserts a build fact (see `ProbesTiers.kt`).
 */
internal val ROW_MODULES: Map<String, String> =
    mapOf(
        "common" to ":core-common",
        "init" to ":core-init",
        "ui" to ":core-ui",
        "net" to ":core-net",
        "data" to ":core-data",
        "telemetry" to ":core-telemetry",
        "auth" to ":core-auth",
        "files" to ":core-files",
        "flags" to ":core-flags",
        "i18n" to ":core-i18n",
        "update" to ":updatechecker",
        "log" to ":logkit",
        "backup" to ":backupkit",
        "download" to ":downloadkit",
        "safemode" to ":safemodekit",
        "permissions" to ":permissionkit",
        "integrity" to ":integritykit",
        "sdk-bom" to ":sdk-bom",
        "feature-settings" to ":feature-settings",
        "feature-feedback" to ":feature-feedback",
        "feature-licenses" to ":feature-licenses",
        "feature-update" to ":feature-update",
        "feature-auth" to ":feature-auth",
        "bridge-auth-net" to ":auth-net-hilt",
        "bridge-net-telemetry" to ":net-telemetry-hilt",
        "core-common-hilt" to ":core-common-hilt",
        "core-init-hilt" to ":core-init-hilt",
        "core-data-hilt" to ":core-data-hilt",
        "core-telemetry-hilt" to ":core-telemetry-hilt",
        "net-telemetry-hilt" to ":net-telemetry-hilt",
        "auth-net-hilt" to ":auth-net-hilt",
        "downloadkit-hilt" to ":downloadkit-hilt",
        "telemetry-firebase" to ":telemetry-firebase",
        "auth-firebase" to ":auth-firebase",
        "backupkit-drive" to ":backupkit-drive",
        "debug-tools" to ":debug-tools",
        "tool-logkit-decrypt" to ":logkit-decrypt",
    )

/** Section membership per row, in the exact order the spec fixes for the `Capabilities` tab. */
internal val ROW_SECTIONS: Map<CapabilitySection, List<String>> =
    linkedMapOf(
        CapabilitySection.TIER_1 to
            listOf("common", "init", "ui", "net", "data", "telemetry", "auth", "files", "flags", "i18n"),
        CapabilitySection.TIER_0 to
            listOf("update", "log", "backup", "download", "safemode", "permissions", "integrity", "sdk-bom"),
        CapabilitySection.TIER_2 to
            listOf("feature-settings", "feature-feedback", "feature-licenses", "feature-update", "feature-auth"),
        CapabilitySection.TIER_3 to
            listOf(
                "bridge-auth-net",
                "bridge-net-telemetry",
                "core-common-hilt",
                "core-init-hilt",
                "core-data-hilt",
                "core-telemetry-hilt",
                "net-telemetry-hilt",
                "auth-net-hilt",
                "downloadkit-hilt",
                "telemetry-firebase",
                "auth-firebase",
                "backupkit-drive",
                "debug-tools",
            ),
        CapabilitySection.TOOLS to listOf("tool-logkit-decrypt"),
    )

internal fun rowOf(
    id: String,
    result: ProbeResult,
): CapabilityRow {
    val module = ROW_MODULES.getValue(id)
    return CapabilityRow(
        id = id,
        module = module,
        androidModule = module,
        status = result.status.label,
        detail = result.detail,
    )
}

/**
 * Runs every probe in spec order and returns the finished rows. A probe that throws becomes a
 * FAIL row with the exception in its detail — one broken module never hides the rest of the table.
 */
internal suspend fun runCapabilityProbes(deps: DemoDeps): List<CapabilityRow> =
    buildList {
        addAll(deps.tier1Probes())
        addAll(deps.tier0Probes())
        addAll(deps.tier2Probes())
        addAll(deps.tier3Probes())
        addAll(deps.toolProbes())
    }
