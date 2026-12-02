package io.sanato.appkit.integrity

import android.content.Context
import android.content.pm.PackageInfo
import android.content.pm.Signature
import android.content.pm.SigningInfo
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadow.api.Shadow
import org.robolectric.shadows.ShadowSigningInfo
import java.security.MessageDigest

/**
 * The signature half against a real `PackageManager` (Robolectric's `ShadowPackageManager` supplies
 * the installed `PackageInfo`), not a hand-rolled seam — the same technique `updatechecker`'s
 * `ApkVerifierTest` uses, because the thing that is easy to get wrong here *is* the platform
 * read (flag per API level, multi-signer sets, v3 rotation).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SignatureInspectorTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val release = cert("release")
    private val rotated = cert("rotated")
    private val attacker = cert("attacker")

    @Test
    fun `the expected certificate is a Match`() {
        install(signers = arrayOf(release))

        assertEquals(SignatureState.Match, inspect(setOf(digest(release))))
    }

    @Test
    fun `a different certificate is a Mismatch that names both sides`() {
        install(signers = arrayOf(attacker))

        val state = inspect(setOf(digest(release)))

        assertEquals(
            SignatureState.Mismatch(actual = setOf(digest(attacker)), expected = setOf(digest(release))),
            state,
        )
    }

    @Test
    fun `a multi-signer app matches only when every expected certificate is present`() {
        install(signers = arrayOf(release, rotated))

        assertEquals(SignatureState.Match, inspect(setOf(digest(release), digest(rotated))))

        val subset = inspect(setOf(digest(release)))
        assertTrue("one of two signers is not the same identity: $subset", subset is SignatureState.Mismatch)
    }

    @Test
    fun `a rotated certificate whose lineage contains the expected one is a Match`() {
        // v3 rotation: the app now carries `rotated`, its history still names `release`, and the
        // host was built when `release` was the certificate. Strict equality would call a
        // legitimately rotated app repackaged.
        install(signers = arrayOf(rotated), history = arrayOf(rotated, release))

        assertEquals(SignatureState.Match, inspect(setOf(digest(release))))
    }

    @Test
    fun `a certificate that is in neither the signers nor the lineage is a Mismatch`() {
        install(signers = arrayOf(rotated), history = arrayOf(rotated))

        val state = inspect(setOf(digest(release)))

        assertTrue("$state should be a Mismatch", state is SignatureState.Mismatch)
    }

    @Test
    fun `one lineage entry does not cover a multi-certificate expectation`() {
        // Rotation is a single-signer feature: it can explain "the current cert replaced the
        // expected one", never "the current cert replaced one of the two we expect". An `any`
        // check here would let one old certificate vouch for a set that is not ours.
        install(signers = arrayOf(attacker), history = arrayOf(attacker, release))

        val state = inspect(setOf(digest(release), digest(rotated)))

        assertTrue("$state should be a Mismatch", state is SignatureState.Mismatch)
    }

    @Test
    fun `an empty expected set is Unknown, never a Match`() {
        install(signers = arrayOf(release))

        val state = inspect(emptySet())

        assertTrue("an unconfigured digest must not pass: $state", state is SignatureState.Unknown)
    }

    @Test
    fun `an unreadable signature is Unknown, never a Match and never a Mismatch`() {
        // The package is not installed in this shadow at all, so getPackageInfo throws — the same
        // shape as a `PackageManager` refusing the read on a device.
        shadowOf(context.packageManager).removePackage(context.packageName)

        val state = inspect(setOf(digest(release)))

        assertTrue("$state should be Unknown", state is SignatureState.Unknown)
    }

    @Test
    fun `digests are lowercase hex sha-256 of the certificate bytes`() {
        // A host is told to paste the digest it reads out of `keytool`/`apksigner`, which is
        // lowercase hex. Uppercase input must still match rather than become a permanent Mismatch.
        install(signers = arrayOf(release))

        assertEquals(SignatureState.Match, inspect(setOf(digest(release).uppercase())))
    }

    private fun inspect(expected: Set<String>): SignatureState = SignatureInspector.inspect(context, expected)

    private fun install(
        signers: Array<Signature>,
        history: Array<Signature>? = null,
    ) {
        shadowOf(context.packageManager).installPackage(
            PackageInfo().apply {
                packageName = context.packageName
                signingInfo =
                    SigningInfo().also { info ->
                        Shadow.extract<ShadowSigningInfo>(info).apply {
                            setSignatures(signers)
                            if (history != null) setPastSigningCertificates(history)
                        }
                    }
            },
        )
    }

    private fun digest(signature: Signature): String =
        MessageDigest.getInstance("SHA-256").digest(signature.toByteArray()).joinToString("") { "%02x".format(it) }

    private fun cert(label: String): Signature = Signature(label.toByteArray())
}

/**
 * minSdk is 24 and `PackageInfo.signingInfo` only exists from API 28: on 24–27 the deprecated
 * `signatures` array is the only source. Running the same assertion on a real API 24 framework
 * class is the only way to prove that branch is reachable instead of crashing.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [24])
class SignatureInspectorLegacySdkTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val release = Signature("release".toByteArray())

    @Test
    fun `reads the deprecated signatures array on api 24`() {
        @Suppress("DEPRECATION")
        shadowOf(context.packageManager).installPackage(
            PackageInfo().apply {
                packageName = context.packageName
                signatures = arrayOf(release)
            },
        )

        val state = SignatureInspector.inspect(context, setOf(digest(release)))

        assertEquals(SignatureState.Match, state)
    }

    private fun digest(signature: Signature): String =
        MessageDigest.getInstance("SHA-256").digest(signature.toByteArray()).joinToString("") { "%02x".format(it) }
}
