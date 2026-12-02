package io.sanato.updatechecker

import android.content.Context
import android.content.pm.PackageInfo
import android.content.pm.Signature
import android.content.pm.SigningInfo
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadow.api.Shadow
import org.robolectric.shadows.ShadowSigningInfo
import java.io.File
import java.security.MessageDigest

/**
 * The APK that arrives at the installer has to be *this* app: same package, same signer, the
 * version the config announced. SHA-256 alone cannot answer that — the digest and the URL that
 * served the bytes come from the same document, so whoever can rewrite the config rewrites the
 * digest with it. These tests drive a real `PackageManager` (Robolectric's shadows supply the
 * archive/installed `PackageInfo`s) instead of a hand-rolled seam.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ApkVerifierTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val releaseCert = cert("release")
    private val otherCert = cert("attacker")
    private val apkBytes = "the bytes of an apk".toByteArray()

    private lateinit var apk: File

    @Before
    fun setUp() {
        apk = File(context.getExternalFilesDir("apk_updates"), "update-8.apk").apply {
            parentFile?.mkdirs()
            writeBytes(apkBytes)
        }
    }

    @Test
    fun `accepts an apk whose package, signer and version match`() {
        installApp(versionCode = 7, signers = arrayOf(releaseCert))
        archiveSays(packageName = context.packageName, versionCode = 8, signers = arrayOf(releaseCert))

        assertEquals(ApkVerification.Ok, ApkVerifier.verify(context, apk, info(versionCode = 8)))
    }

    @Test
    fun `rejects an apk built under a different package name`() {
        installApp(versionCode = 7, signers = arrayOf(releaseCert))
        archiveSays(packageName = "ai.plaud.impostor", versionCode = 8, signers = arrayOf(releaseCert))

        val verdict = ApkVerifier.verify(context, apk, info(versionCode = 8))

        assertRejected(verdict, "package")
    }

    @Test
    fun `rejects an apk signed by a different certificate`() {
        installApp(versionCode = 7, signers = arrayOf(releaseCert))
        archiveSays(packageName = context.packageName, versionCode = 8, signers = arrayOf(otherCert))

        val verdict = ApkVerifier.verify(context, apk, info(versionCode = 8))

        assertRejected(verdict, "signer")
    }

    @Test
    fun `rejects an apk that is signed by only one of the installed signers`() {
        // A multi-signer app is only updatable from an APK that carries *every* signer: one
        // matching certificate out of a set is not "the same identity".
        installApp(versionCode = 7, signers = arrayOf(releaseCert, otherCert))
        archiveSays(packageName = context.packageName, versionCode = 8, signers = arrayOf(releaseCert))

        assertRejected(ApkVerifier.verify(context, apk, info(versionCode = 8)), "signer")
    }

    @Test
    fun `accepts the same signer set in a different order`() {
        installApp(versionCode = 7, signers = arrayOf(releaseCert, otherCert))
        archiveSays(packageName = context.packageName, versionCode = 8, signers = arrayOf(otherCert, releaseCert))

        assertEquals(ApkVerification.Ok, ApkVerifier.verify(context, apk, info(versionCode = 8)))
    }

    @Test
    fun `accepts a rotated signing certificate that is part of the installed lineage`() {
        // APK Signature Scheme v3 rotation: the installed app was signed by `releaseCert` and
        // has since been rotated to `rotatedCert`; the new APK carries only `rotatedCert` but the
        // installed app's signing history names it. A strict equality check would reject a
        // legitimate update here, so the history is part of the comparison.
        val rotatedCert = cert("rotated")
        installApp(versionCode = 7, signers = arrayOf(releaseCert), history = arrayOf(rotatedCert, releaseCert))
        archiveSays(packageName = context.packageName, versionCode = 8, signers = arrayOf(rotatedCert))

        assertEquals(ApkVerification.Ok, ApkVerifier.verify(context, apk, info(versionCode = 8)))
    }

    @Test
    fun `rejects an apk that carries no signing certificates`() {
        installApp(versionCode = 7, signers = arrayOf(releaseCert))
        archiveSays(packageName = context.packageName, versionCode = 8, signers = emptyArray())

        assertRejected(ApkVerifier.verify(context, apk, info(versionCode = 8)), "signing")
    }

    @Test
    fun `rejects an apk whose real version code is not the announced one`() {
        // Also the downgrade guard: the config may claim 8 while the bytes are the 7 build (a
        // signed-by-us, older, vulnerable APK), and the digest of those bytes is what the same
        // tampered config carries.
        installApp(versionCode = 6, signers = arrayOf(releaseCert))
        archiveSays(packageName = context.packageName, versionCode = 7, signers = arrayOf(releaseCert))

        assertRejected(ApkVerifier.verify(context, apk, info(versionCode = 8)), "version")
    }

    @Test
    fun `rejects a file that is not an apk at all`() {
        installApp(versionCode = 7, signers = arrayOf(releaseCert))
        // No archive PackageInfo registered: PackageManager.getPackageArchiveInfo() returns null,
        // which is exactly what a text file (or a truncated download) produces.

        assertRejected(ApkVerifier.verify(context, apk, info(versionCode = 8)), "could not be read")
    }

    @Test
    fun `rejects bytes that no longer match the announced sha256`() {
        installApp(versionCode = 7, signers = arrayOf(releaseCert))
        archiveSays(packageName = context.packageName, versionCode = 8, signers = arrayOf(releaseCert))

        val verdict = ApkVerifier.verify(context, apk, info(versionCode = 8, sha256 = "0".repeat(64)))

        assertRejected(verdict, "SHA-256")
    }

    private fun assertRejected(
        verdict: ApkVerification,
        expectedFragment: String,
    ) {
        assertTrue("expected a rejection, got $verdict", verdict is ApkVerification.Rejected)
        val reason = (verdict as ApkVerification.Rejected).reason
        assertTrue("reason '$reason' should explain '$expectedFragment'", reason.contains(expectedFragment))
    }

    private fun info(
        versionCode: Long,
        sha256: String = MessageDigest.getInstance("SHA-256").digest(apkBytes).joinToString("") { "%02x".format(it) },
    ) = UpdateInfo(
        versionCode = versionCode,
        versionName = "1.1.0",
        apkUrl = "https://example.com/app.apk",
        sha256 = sha256,
        releaseNotes = "",
        force = false,
    )

    private fun installApp(
        versionCode: Long,
        signers: Array<Signature>,
        history: Array<Signature>? = null,
    ) {
        val packageInfo =
            PackageInfo().apply {
                packageName = context.packageName
                setLongVersionCode(versionCode)
                signingInfo = signingInfo(signers, history)
            }
        shadowOf(context.packageManager).installPackage(packageInfo)
    }

    private fun archiveSays(
        packageName: String,
        versionCode: Long,
        signers: Array<Signature>,
        history: Array<Signature>? = null,
    ) {
        val packageInfo =
            PackageInfo().apply {
                this.packageName = packageName
                setLongVersionCode(versionCode)
                signingInfo = signingInfo(signers, history)
            }
        shadowOf(context.packageManager).setPackageArchiveInfo(apk.absolutePath, packageInfo)
    }

    private fun signingInfo(
        signers: Array<Signature>,
        history: Array<Signature>?,
    ): SigningInfo =
        SigningInfo().also { info ->
            Shadow.extract<ShadowSigningInfo>(info).apply {
                setSignatures(signers)
                if (history != null) setPastSigningCertificates(history)
            }
        }

    private fun cert(label: String): Signature = Signature(label.toByteArray())
}

/**
 * minSdk is 24 and `PackageInfo.signingInfo` only exists from 28: the pre-28 path reads the
 * deprecated `signatures` field instead. Robolectric can run the same assertion against a real
 * API 24 framework class, which is the only way to prove the fallback is reached rather than
 * crashing on a device that old.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [24])
class ApkVerifierLegacySdkTest {
    private val context: Context = ApplicationProvider.getApplicationContext()
    private val releaseCert = Signature("release".toByteArray())

    @Test
    fun `accepts a matching apk on api 24 where signingInfo does not exist`() {
        val bytes = "legacy apk".toByteArray()
        val apk = File(context.getExternalFilesDir("apk_updates"), "update-8.apk").apply {
            parentFile?.mkdirs()
            writeBytes(bytes)
        }
        @Suppress("DEPRECATION")
        shadowOf(context.packageManager).installPackage(
            PackageInfo().apply {
                packageName = context.packageName
                versionCode = 7
                signatures = arrayOf(releaseCert)
            },
        )
        @Suppress("DEPRECATION")
        shadowOf(context.packageManager).setPackageArchiveInfo(
            apk.absolutePath,
            PackageInfo().apply {
                packageName = context.packageName
                versionCode = 8
                signatures = arrayOf(releaseCert)
            },
        )
        val sha256 = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

        val verdict =
            ApkVerifier.verify(
                context,
                apk,
                UpdateInfo(8, "1.1.0", "https://example.com/app.apk", sha256, "", false),
            )

        assertEquals(ApkVerification.Ok, verdict)
    }
}
