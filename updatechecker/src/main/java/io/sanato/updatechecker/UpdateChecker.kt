package io.sanato.updatechecker

import android.content.Context
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

class UpdateChecker internal constructor(
    private val context: Context,
    private val configUrl: String,
    private val fetcher: ConfigFetcher,
) {
    constructor(context: Context, configUrl: String) : this(
        context.applicationContext,
        configUrl,
        HttpConfigFetcher(),
    )

    suspend fun check(): UpdateResult =
        withContext(Dispatchers.IO) {
            val result: UpdateResult =
                try {
                    // Both URLs must be https — see UpdateUrlPolicy. A plain-http update source can
                    // be rewritten in transit together with the sha256/versionCode it ships, so it
                    // is refused rather than fetched. This is a behaviour change: a host debugging
                    // against a local http:// server has to serve over TLS now.
                    if (!UpdateUrlPolicy.isHttps(configUrl)) {
                        UpdateResult.Error(UpdateUrlPolicy.rejection("configUrl", configUrl))
                    } else {
                        val json = fetcher.fetch(configUrl)
                        val info = UpdateConfigParser.parse(json)
                        if (!UpdateUrlPolicy.isHttps(info.apkUrl)) {
                            UpdateResult.Error(UpdateUrlPolicy.rejection("apkUrl", info.apkUrl))
                        } else {
                            val currentVersionCode = CurrentVersionReader.read(context)
                            val skippedVersionCode = UpdateCheckPrefs.skippedVersionCode(context)
                            val isSkipped =
                                skippedVersionCode != null &&
                                    !VersionCompare.isNewerVersion(info.versionCode, skippedVersionCode)
                            if (VersionCompare.isNewerVersion(info.versionCode, currentVersionCode) && !isSkipped) {
                                UpdateResult.Available(info)
                            } else {
                                UpdateResult.UpToDate
                            }
                        }
                    }
                } catch (e: Exception) {
                    UpdateResult.Error(e.message ?: "Unknown error")
                }
            // The attempt counts even when it failed. Leaving the day's budget unspent would make
            // a broken endpoint cost one request per launch instead of one per day; whether to
            // retry earlier than that is the host's call, not a side effect of a thrown exception.
            UpdateCheckPrefs.markChecked(context)
            result
        }

    /**
     * Suppress the update prompt for [versionCode] and anything not newer than it.
     * A later [check] whose remote version is strictly newer than [versionCode]
     * shows the prompt again — this is "skip this version", not "stop checking".
     */
    fun skipVersion(versionCode: Long) {
        UpdateCheckPrefs.skipVersion(context, versionCode)
    }

    companion object {
        /**
         * `true` when the once-a-day rule still allows an automatic check. Delegates to the
         * default [AutoCheckPolicy]; a host that needs to drive the day boundary should construct
         * a policy with an injected clock instead.
         */
        fun shouldAutoCheck(context: Context): Boolean = UpdateCheckPrefs.shouldAutoCheck(context)

        /**
         * Spend today's automatic-check budget without running [check]. For hosts that perform
         * their own request and only want the throttle to stay honest — including after a failed
         * attempt, which is why [check] calls it on the error path too.
         */
        fun markAutoChecked(context: Context) = UpdateCheckPrefs.markChecked(context)

        fun showUpdateDialog(
            activity: android.app.Activity,
            info: UpdateInfo,
        ) {
            UpdateDialogPresenter.show(activity, info)
        }
    }
}
