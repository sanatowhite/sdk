package io.sanato.appkit.integrity

/**
 * Everything one [Integrity.check] observed. A plain value object: no Android types, no behaviour
 * beyond [isCompromised], so a host can log it, persist it, or forward it to telemetry unchanged.
 *
 * [signals] is a flat list of observations and mixes two families (root ids from [RootDetector],
 * `signature_*`/`probe_incomplete` from [Integrity]); [rootConfidence] is derived from the root
 * subset only, and signature signals never influence it.
 *
 * [isDebuggable] and [installerPackageName] are context, not verdicts: a debuggable build or a
 * sideloaded install is a normal thing on a dev device and says nothing about tampering on its
 * own. They are reported because "the app that says it is compromised is also debuggable and was
 * installed by `com.android.vending`" is the difference between a real report and a false alarm.
 */
public data class IntegrityReport(
    val signature: SignatureState,
    val isDebuggable: Boolean,
    val installerPackageName: String?,
    val rootConfidence: RootConfidence,
    val signals: List<IntegritySignal>,
) {
    /**
     * Only a definite [SignatureState.Mismatch] or [RootConfidence.Strong] counts.
     *
     * [SignatureState.Unknown] does not, and neither does [RootConfidence.Suspicious] — this is the
     * one place where the module deliberately lets a *possible* problem through, because the
     * caller's next step is a report (or, at most, an in-product notice), and a heuristic that can
     * be wrong must not be allowed to make a truthful app look tampered with.
     */
    public val isCompromised: Boolean
        get() = signature is SignatureState.Mismatch || rootConfidence == RootConfidence.Strong
}
