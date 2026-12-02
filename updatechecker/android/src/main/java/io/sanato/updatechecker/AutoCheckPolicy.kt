package io.sanato.updatechecker

import android.content.Context
import java.text.SimpleDateFormat
import java.util.Locale
import java.util.TimeZone

/**
 * Where the auto-check budget and the skipped version are remembered.
 *
 * Public so a host can supply its own storage (or a test one) and so the two facts a settings
 * screen wants to show — "which version did the user skip" and "when did we last look" — have a
 * name instead of living in an `object` nobody outside the module can see. The Swift twin
 * (`AppKitUpdateChecker.AutoCheckPolicy`) names the same thing `AutoCheckStore`.
 */
interface AutoCheckStore {
    /** Calendar day (`yyyy-MM-dd`, local time) of the last automatic check, or `null` if none. */
    var lastAutoCheckDay: String?

    /** The newest version code the user chose to skip, or `null` if they never skipped one. */
    var skippedVersionCode: Long?
}

/**
 * The default store: the SDK's own `SharedPreferences`, with the same file and key names that
 * previous versions used — an app that upgrades keeps its throttle and its skipped version.
 *
 * Not private, because a host that needs to read or clear those facts without guessing the
 * preference file name should be able to do it through a supported type.
 */
class SharedPreferencesAutoCheckStore(
    context: Context,
    prefsName: String = DEFAULT_PREFS_NAME,
) : AutoCheckStore {
    private val prefs = context.applicationContext.getSharedPreferences(prefsName, Context.MODE_PRIVATE)

    override var lastAutoCheckDay: String?
        get() = prefs.getString(KEY_LAST_CHECK_DATE, null)
        set(value) {
            prefs.edit().apply {
                if (value == null) remove(KEY_LAST_CHECK_DATE) else putString(KEY_LAST_CHECK_DATE, value)
            }.apply()
        }

    override var skippedVersionCode: Long?
        get() = prefs.getLong(KEY_SKIPPED_VERSION_CODE, NO_SKIPPED_VERSION).takeIf { it != NO_SKIPPED_VERSION }
        set(value) {
            prefs.edit().apply {
                if (value == null) remove(KEY_SKIPPED_VERSION_CODE) else putLong(KEY_SKIPPED_VERSION_CODE, value)
            }.apply()
        }

    companion object {
        /** Kept at the pre-public value on purpose: renaming it would silently reset every app. */
        const val DEFAULT_PREFS_NAME = "io.sanato.updatechecker.prefs"

        private const val KEY_LAST_CHECK_DATE = "last_auto_check_date"
        private const val KEY_SKIPPED_VERSION_CODE = "skipped_version_code"
        private const val NO_SKIPPED_VERSION = -1L
    }
}

/** A store that keeps nothing but this process's values — for tests and for hosts with their own storage. */
class InMemoryAutoCheckStore(
    override var lastAutoCheckDay: String? = null,
    override var skippedVersionCode: Long? = null,
) : AutoCheckStore

/**
 * The two rules that decide *whether* an automatic update check happens, split out from the
 * check itself so both can be driven without a network, an `Activity` or the wall clock.
 *
 * 1. **One automatic check per local calendar day.** The stored fact is a `yyyy-MM-dd` string,
 *    not a timestamp, and that is the whole point: a user who opens the app at 23:59 and again
 *    at 00:01 gets a check on both sides of midnight, and a device clock that moves backwards
 *    only produces a *different* day key — never "locked out until tomorrow" or, worse, a
 *    throttle that silently disables itself for the rest of the day.
 * 2. **Skip a version** means "this version and anything older", not "stop checking": a strictly
 *    newer remote version is offered again.
 *
 * Both only gate the *automatic* check. A manual check is the host's decision — it may call
 * [UpdateChecker.check] whenever it likes; this class neither knows nor cares who asked.
 *
 * @param store where the two facts live; [SharedPreferencesAutoCheckStore] in production.
 * @param now wall-clock milliseconds. Injectable so the day boundary is testable; never cached.
 */
class AutoCheckPolicy(
    private val store: AutoCheckStore,
    private val now: () -> Long = System::currentTimeMillis,
) {
    /** Convenience for the production wiring: the SDK's own `SharedPreferences`. */
    constructor(context: Context) : this(SharedPreferencesAutoCheckStore(context))

    /** Same, with an injected clock — the shape a test (or the demo) needs for the day boundary. */
    constructor(
        context: Context,
        now: () -> Long,
    ) : this(SharedPreferencesAutoCheckStore(context), now)

    /** The calendar day of the last automatic check, or `null` if it has never run. */
    val lastAutoCheckDay: String?
        get() = store.lastAutoCheckDay

    /** The version code the user chose to skip, or `null`. Read it to show "skipped v…" in settings. */
    val skippedVersionCode: Long?
        get() = store.skippedVersionCode

    /**
     * `true` when no automatic check has run yet today. Consumes nothing — only [markAutoChecked]
     * does, so a launch that decides not to check cannot burn the day's budget.
     */
    fun shouldAutoCheck(): Boolean {
        val last = store.lastAutoCheckDay ?: return true
        return last != dayKey(now())
    }

    /**
     * Records that an automatic check ran today, whether it succeeded or not. A failed attempt
     * is still an attempt: leaving the budget unspent turns a dead endpoint into one network
     * request per launch.
     */
    fun markAutoChecked() {
        store.lastAutoCheckDay = dayKey(now())
    }

    /** Suppress [versionCode] and anything not newer than it. */
    fun skipVersion(versionCode: Long) {
        store.skippedVersionCode = versionCode
    }

    /**
     * `yyyy-MM-dd` for [millis] in the device's current time zone, zero-padded.
     *
     * Deliberately built per call from the *current* default zone rather than a formatter cached
     * at construction: a device that changes time zone while the app is alive must compare days
     * in the zone it is in now.
     */
    private fun dayKey(millis: Long): String =
        SimpleDateFormat("yyyy-MM-dd", Locale.US)
            .apply { timeZone = TimeZone.getDefault() }
            .format(millis)
}
