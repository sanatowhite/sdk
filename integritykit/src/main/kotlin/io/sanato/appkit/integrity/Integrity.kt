package io.sanato.appkit.integrity

import android.content.Context
import android.content.pm.ApplicationInfo
import android.os.Build

/**
 * One-call self-check: is this binary still signed by us, and does this device look rooted?
 *
 * ```
 * val report = Integrity.check(context, expected = setOf(BuildConfig.CERT_SHA256))
 * if (report.isCompromised) telemetry.event("integrity_check", …)
 * ```
 *
 * **This is not a security boundary.** See `integritykit/README.md` — it raises cost and produces
 * a signal; it does not, and cannot, stop a determined attacker.
 *
 * The default policy this module's design assumes is **report, not block**: nothing here kills the
 * process, wipes data, or disables a feature. That is deliberate — the root half is heuristic and
 * can be wrong, and handing availability of a working app to a heuristic is how a false positive
 * becomes an outage. What the host does with [IntegrityReport.isCompromised] is the host's call.
 */
public object Integrity {
    /**
     * Runs both halves and never throws: every failure mode is a value in the report
     * ([SignatureState.Unknown], `probe_incomplete`) rather than an exception a host would have to
     * wrap — a crash here would be indistinguishable from a crash worth reporting.
     *
     * [`expected`] is the set of lowercase-hex SHA-256 digests of the certificate DER the app is
     * supposed to be signed with (all of them, for a multi-signer app). An empty set is
     * [SignatureState.Unknown], not a pass.
     *
     * Does file, `/proc` and property reads, and may spawn `getprop`/`su`: call it off the main
     * thread, once per launch (or on a deliberate re-check), not on a timer.
     */
    public fun check(
        context: Context,
        expected: Set<String>,
    ): IntegrityReport = check(context, expected, AndroidSystemProber())

    internal fun check(
        context: Context,
        expected: Set<String>,
        prober: SystemProber,
    ): IntegrityReport {
        val signature =
            runCatching { SignatureInspector.inspect(context, expected) }.getOrElse { failure ->
                SignatureState.Unknown("signature read failed: ${failure.javaClass.simpleName}")
            }

        val verdict =
            runCatching { RootDetector.detect(prober) }.getOrElse { failure ->
                val signal =
                    IntegritySignal(
                        RootDetector.PROBE_INCOMPLETE,
                        "root probe failed: ${failure.javaClass.simpleName}",
                    )
                RootVerdict(RootDetector.confidenceOf(listOf(signal)), listOf(signal))
            }

        return IntegrityReport(
            signature = signature,
            isDebuggable = isDebuggable(context),
            installerPackageName = installerOf(context),
            rootConfidence = verdict.confidence,
            // Signature first: it is the definite fact. Root evidence follows in detection order.
            signals = signatureSignals(signature) + verdict.signals,
        )
    }

    /**
     * A `Match` produces nothing (there is no news), a `Mismatch` produces the one id that should
     * page someone, and an `Unknown` produces a signal too — otherwise "we could not read it" would
     * be invisible in the very list of observations the host reports on.
     */
    private fun signatureSignals(state: SignatureState): List<IntegritySignal> =
        when (state) {
            SignatureState.Match -> {
                emptyList()
            }

            is SignatureState.Mismatch -> {
                listOf(
                    IntegritySignal(
                        "signature_mismatch",
                        "signed by ${state.actual.joinToString()} expected ${state.expected.joinToString()}",
                    ),
                )
            }

            is SignatureState.Unknown -> {
                listOf(IntegritySignal("signature_unknown", state.reason))
            }
        }

    private fun isDebuggable(context: Context): Boolean =
        runCatching {
            (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        }.getOrDefault(false)

    /**
     * `getInstallSourceInfo` from API 30; the deprecated `getInstallerPackageName` below and as the
     * fallback when the newer call answers `null` (a sideloaded install legitimately has no
     * installing package, and the two APIs agree on that).
     */
    private fun installerOf(context: Context): String? {
        val manager = context.packageManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            runCatching { manager.getInstallSourceInfo(context.packageName).installingPackageName }
                .getOrNull()
                ?.let { return it }
        }
        @Suppress("DEPRECATION")
        return runCatching { manager.getInstallerPackageName(context.packageName) }.getOrNull()
    }
}
