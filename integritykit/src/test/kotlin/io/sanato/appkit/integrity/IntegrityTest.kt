package io.sanato.appkit.integrity

import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.Signature
import android.content.pm.SigningInfo
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
 * The wiring of `Integrity.check`: does it merge the two halves, report the two context fields, and
 * — the property the whole module exists for — never throw and never turn "could not read" into a
 * pass.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class IntegrityTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val release = Signature("release".toByteArray())
    private val attacker = Signature("attacker".toByteArray())

    @Test
    fun `a matching signature on a clean device is not compromised`() {
        install(signers = arrayOf(release))

        val report = Integrity.check(context, setOf(digest(release)), Device())

        assertEquals(SignatureState.Match, report.signature)
        assertEquals(RootConfidence.None, report.rootConfidence)
        assertFalse("nothing fired, so nothing is compromised: $report", report.isCompromised)
        assertTrue("a Match must not emit a signature signal: ${report.signals}", report.signals.isEmpty())
    }

    @Test
    fun `a repackaged signature is compromised and names both digests`() {
        // Signed by somebody else, while the host still expects the release certificate.
        install(signers = arrayOf(attacker))

        val report = Integrity.check(context, setOf(digest(release)), Device())

        assertTrue("$report should be compromised", report.isCompromised)
        assertEquals(listOf("signature_mismatch"), report.signals.map { it.id })
        assertTrue(
            "the detail should be greppable in a log: ${report.signals.single().detail}",
            report.signals
                .single()
                .detail
                .contains(digest(attacker).take(16)),
        )
    }

    @Test
    fun `an unconfigured expected set is Unknown and never compromised on its own`() {
        install(signers = arrayOf(release))

        val report = Integrity.check(context, emptySet<String>(), Device())

        assertTrue(
            "an empty expected set must be Unknown: ${report.signature}",
            report.signature is SignatureState.Unknown,
        )
        assertFalse("Unknown is not evidence of tampering: $report", report.isCompromised)
        assertEquals(listOf("signature_unknown"), report.signals.map { it.id })
    }

    @Test
    fun `an unreadable signature is Unknown rather than a crash`() {
        shadowOf(context.packageManager).removePackage(context.packageName)

        val report = Integrity.check(context, setOf(digest(release)), Device())

        assertTrue("$report", report.signature is SignatureState.Unknown)
        assertFalse(report.isCompromised)
    }

    @Test
    fun `root signals are merged into the same report without affecting the signature`() {
        install(signers = arrayOf(release))

        val report = Integrity.check(context, setOf(digest(release)), Device(props = mapOf("ro.debuggable" to "1")))

        assertEquals(SignatureState.Match, report.signature)
        assertEquals(RootConfidence.Strong, report.rootConfidence)
        assertEquals(listOf("debuggable_property"), report.signals.map { it.id })
        assertTrue("a Strong root signal alone is enough: $report", report.isCompromised)
    }

    @Test
    fun `the report carries the two context fields`() {
        install(signers = arrayOf(release), installer = "com.android.vending")

        val report = Integrity.check(context, setOf(digest(release)), Device())

        assertEquals("com.android.vending", report.installerPackageName)
        // Robolectric's app is debuggable; the assertion is that the flag is read from the platform
        // rather than hardcoded either way.
        val debuggable = (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        assertEquals(debuggable, report.isDebuggable)
    }

    @Test
    fun `a Suspicious device is not compromised`() {
        install(signers = arrayOf(release))

        val report =
            Integrity.check(
                context,
                setOf(digest(release)),
                Device(existing = mutableSetOf("/data/adb/magisk")),
            )

        assertEquals(RootConfidence.Suspicious, report.rootConfidence)
        assertFalse("a hideable hint must not brand a truthful app: $report", report.isCompromised)
    }

    @Test
    fun `signals from both halves are reported together in a stable order`() {
        install(signers = arrayOf(attacker))

        val report =
            Integrity.check(
                context,
                setOf(digest(release)),
                Device(existing = mutableSetOf("/system/xbin/su"), runsAsRoot = true),
            )

        // Signature first (the definite fact), then the root evidence in detection order.
        assertEquals(listOf("signature_mismatch", "su_binary", "su_executable"), report.signals.map { it.id })
    }

    @Test
    fun `a clean device with an unreadable property table still reports the reason`() {
        install(signers = arrayOf(release))

        val report = Integrity.check(context, setOf(digest(release)), Device(props = null))

        assertEquals(RootConfidence.Suspicious, report.rootConfidence)
        assertEquals(listOf("probe_incomplete"), report.signals.map { it.id })
    }

    @Suppress("DEPRECATION")
    private fun install(
        signers: Array<Signature>,
        installer: String? = null,
    ) {
        shadowOf(context.packageManager).installPackage(
            PackageInfo().apply {
                packageName = context.packageName
                signingInfo =
                    SigningInfo().also { info ->
                        Shadow.extract<ShadowSigningInfo>(info).setSignatures(signers)
                    }
            },
        )
        // Declares the install source the way the OS publishes it (API 30+ shape). The fifth
        // parameter is the *installing* package; production reads it through
        // `getInstallSourceInfo` on 30+ and `getInstallerPackageName` below.
        if (installer != null) {
            shadowOf(context.packageManager)
                .setInstallSourceInfo(context.packageName, null, null, null, installer, null, 0)
        }
    }

    private fun digest(signature: Signature): String =
        MessageDigest.getInstance("SHA-256").digest(signature.toByteArray()).joinToString("") { "%02x".format(it) }
}
