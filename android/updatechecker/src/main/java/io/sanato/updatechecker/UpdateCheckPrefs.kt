package io.sanato.updatechecker

import android.content.Context

/**
 * Module-internal adapter over [AutoCheckPolicy], kept so the SDK's own call sites and the
 * published snapshot do not churn now that the policy is public.
 *
 * Hosts should use [AutoCheckPolicy] directly: it takes an injectable clock and a replaceable
 * store, whereas this object can only be told "today" as an argument.
 */
internal object UpdateCheckPrefs {
    fun shouldAutoCheck(
        context: Context,
        todayMillis: Long = System.currentTimeMillis(),
    ): Boolean = AutoCheckPolicy(context) { todayMillis }.shouldAutoCheck()

    fun markChecked(
        context: Context,
        todayMillis: Long = System.currentTimeMillis(),
    ) = AutoCheckPolicy(context) { todayMillis }.markAutoChecked()

    fun skippedVersionCode(context: Context): Long? = AutoCheckPolicy(context).skippedVersionCode

    fun skipVersion(
        context: Context,
        versionCode: Long,
    ) = AutoCheckPolicy(context).skipVersion(versionCode)
}
