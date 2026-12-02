package io.sanato.appkit.integrity

import android.content.Context
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.os.Build
import java.security.MessageDigest

/**
 * Reads the running app's signing certificates and compares them with [expected].
 *
 * Kept `internal` (it is not a host-facing concept, [Integrity.check] is) but it does appear in
 * `api/integritykit.api` because `javap` cannot see Kotlin visibility — a known, documented
 * property of the snapshot, same as `:safemodekit`'s internals.
 *
 * Three rules, each of them a bug that a naive `signatures[0] == expected` has:
 *
 * 1. **The flag and the field must agree.** `signingInfo` only exists from API 28; minSdk is 24, so
 *    below that the deprecated `signatures` array is the only source. Reading the wrong one on the
 *    wrong API level returns nothing at all, which would look like a tampered app.
 * 2. **A multi-signer app is a set.** One matching certificate out of two is not the same identity —
 *    the set must be equal, not intersect.
 * 3. **v3 rotation moves the current certificate legitimately.** After a rotation the binary carries
 *    the *new* certificate and the old one lives in `signingCertificateHistory`. Strict equality
 *    would report a correctly rotated app as repackaged, so a single-signer current set whose
 *    expected digests all appear in the lineage is a [SignatureState.Match] — and nothing more
 *    lenient than that, because "any one certificate in the lineage" would make an attacker's
 *    certificate a match as soon as it is appended to a history.
 */
internal object SignatureInspector {
    fun inspect(
        context: Context,
        expected: Set<String>,
    ): SignatureState {
        val wanted = expected.mapNotNullTo(mutableSetOf()) { it.trim().lowercase().ifEmpty { null } }
        if (wanted.isEmpty()) {
            // Not a Match on purpose: an empty expected set is almost always a wiring mistake, and
            // a Match here would turn "forgot to configure the digest" into "always passes".
            return SignatureState.Unknown("no expected certificate digests were configured")
        }

        val info =
            runCatching { context.packageManager.getPackageInfo(context.packageName, signingFlags()) }
                .getOrNull()
                ?: return SignatureState.Unknown("the platform refused to read this app's package info")

        return decide(readCertificates(info), wanted)
    }

    /** The pure half: two digest sets in, a verdict out. No Android, no I/O. */
    internal fun decide(
        certificates: Certificates,
        expected: Set<String>,
    ): SignatureState {
        if (expected.isEmpty()) return SignatureState.Unknown("no expected certificate digests were configured")
        if (certificates.current.isEmpty()) return SignatureState.Unknown("the app reports no signing certificates")
        if (certificates.current == expected) return SignatureState.Match
        if (certificates.current.size == 1 && expected.all { it in certificates.lineage }) return SignatureState.Match
        return SignatureState.Mismatch(actual = certificates.current, expected = expected)
    }

    /**
     * `GET_SIGNING_CERTIFICATES` only exists from API 28; below that the deprecated flag is the
     * only one that returns anything, and `PackageInfo.signingInfo` is null.
     */
    private fun signingFlags(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            @Suppress("DEPRECATION")
            PackageManager.GET_SIGNATURES
        }

    private fun readCertificates(info: PackageInfo): Certificates {
        val current: Array<Signature>
        val lineage: Array<Signature>
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signingInfo = info.signingInfo
            current = signingInfo?.apkContentsSigners ?: emptyArray()
            // Null for a multi-signer app (rotation is a single-signer feature); falling back to the
            // current set keeps a multi-signer comparison exact.
            lineage = signingInfo?.signingCertificateHistory ?: current
        } else {
            @Suppress("DEPRECATION")
            current = info.signatures ?: emptyArray()
            lineage = current
        }
        return Certificates(
            current = current.mapTo(mutableSetOf()) { sha256Hex(it.toByteArray()) },
            lineage = lineage.mapTo(mutableSetOf()) { sha256Hex(it.toByteArray()) },
        )
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
}

/** The two certificate facts a comparison needs, as lowercase-hex SHA-256 digests. */
internal data class Certificates(
    val current: Set<String>,
    val lineage: Set<String>,
)
