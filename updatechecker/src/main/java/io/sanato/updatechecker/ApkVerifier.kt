package io.sanato.updatechecker

import android.content.Context
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.pm.PackageInfoCompat
import java.io.File
import java.security.MessageDigest

/** The outcome of [ApkVerifier]: either the bytes are this app's next build, or they are not. */
internal sealed class ApkVerification {
    /** The APK is this app, signed by this app's signer, at exactly the announced version. */
    object Ok : ApkVerification()

    /** Refused, with a reason a human (and a test) can read. Never a silent `false`. */
    data class Rejected(
        val reason: String,
    ) : ApkVerification()
}

/**
 * Answers "is this file really *our* next build?" before anything hands it to the installer.
 *
 * `sha256` is not that answer and never was: the digest and `apkUrl` arrive in the same JSON
 * document, so an attacker who can rewrite the document rewrites the digest to match whatever
 * bytes they serve. The three facts that survive a compromised update source are the ones the
 * platform itself will enforce at install time — package name, signing certificate, version
 * code — and they can only be compared against the *installed* app:
 *
 * 1. `archive.packageName == context.packageName` (an APK for `ai.plaud.impostor` cannot be
 *    installed over us, but nothing stopped us from *starting* that installer).
 * 2. the archive's signer certificate digests == the installed app's signer certificate digests
 *    (see [signerDigests] for the multi-signer and rotation rules).
 * 3. `archive.longVersionCode == info.versionCode` — the bytes must be the build the config
 *    announced, which is also the only thing that rules out "signed by us, older, vulnerable".
 *    The installer separately refuses a downgrade of an installed app, but a same-or-older
 *    build would still be *offered* without this.
 *
 * Everything here fails closed: an unreadable archive, a missing signer set or an unreadable
 * installed identity is a rejection, never a pass.
 */
internal object ApkVerifier {
    /**
     * Full check: identity **and** the announced digest and version.
     *
     * Order matters for cost: identity first (parses the archive's manifest), the whole-file
     * digest last, because hashing is the only step that reads every byte.
     */
    fun verify(
        context: Context,
        file: File,
        info: UpdateInfo,
    ): ApkVerification {
        val identity = verifyIdentity(context, file)
        if (identity !is ApkVerification.Ok) return identity

        val archive = archiveIdentity(context, file) ?: return unreadable(file)
        if (archive.versionCode != info.versionCode) {
            return ApkVerification.Rejected(
                "APK is version code ${archive.versionCode} but the update config announced " +
                    "${info.versionCode}",
            )
        }
        if (!Sha256Verifier.matches(file, info.sha256)) {
            return ApkVerification.Rejected("APK SHA-256 does not match the update config")
        }
        return ApkVerification.Ok
    }

    /**
     * Package name + signer only — the check [UpdateDownloader.install] can still run when it
     * was handed a file it never verified itself (no announced digest or version to compare
     * against). This is the part that a tampered file cannot forge.
     */
    fun verifyIdentity(
        context: Context,
        file: File,
    ): ApkVerification {
        if (!file.exists()) return ApkVerification.Rejected("APK file is missing")

        val installed =
            installedIdentity(context)
                ?: return ApkVerification.Rejected("cannot read the installed app's signing identity")
        val archive = archiveIdentity(context, file) ?: return unreadable(file)

        if (archive.packageName != context.packageName) {
            return ApkVerification.Rejected(
                "APK package name is ${archive.packageName}, not ${context.packageName}",
            )
        }
        if (archive.signerDigests.isEmpty()) {
            return ApkVerification.Rejected("APK carries no signing certificates")
        }
        if (!archive.isSameSignerAs(installed)) {
            return ApkVerification.Rejected(
                "APK signer certificates do not match the installed app's",
            )
        }
        return ApkVerification.Ok
    }

    private fun unreadable(file: File) =
        ApkVerification.Rejected("APK could not be read as an Android package: ${file.name}")

    /**
     * [ApkIdentity.signerDigests] is the *current* signer set; [ApkIdentity.signerHistoryDigests]
     * is every certificate in the signing lineage. Key rotation is a single-signer feature, so a
     * plain install of a rotated app has the rotated certificate in its lineage and no longer in
     * [signerDigests] — exact equality alone would reject a legitimate update. The lineage
     * allowance is therefore restricted to the one shape rotation can take (one signer on each
     * side); a multi-signer app must match its full signer set, because "one of the two
     * certificates" is not the same identity. An attacker's certificate is in neither set.
     */
    private fun ApkIdentity.isSameSignerAs(installed: ApkIdentity): Boolean {
        if (signerDigests == installed.signerDigests) return true
        return signerDigests.size == 1 &&
            installed.signerDigests.size == 1 &&
            signerDigests.all { it in installed.signerHistoryDigests }
    }

    private fun installedIdentity(context: Context): ApkIdentity? {
        val packageInfo =
            runCatching { context.packageManager.getPackageInfo(context.packageName, signingFlags()) }
                .getOrNull() ?: return null
        return identityOf(packageInfo)
    }

    private fun archiveIdentity(
        context: Context,
        file: File,
    ): ApkIdentity? {
        // An absolute path is required: getPackageArchiveInfo() resolves relative paths against
        // the process working directory otherwise, which is not the directory the file lives in.
        val packageInfo =
            runCatching {
                context.packageManager.getPackageArchiveInfo(file.absolutePath, signingFlags())
            }.getOrNull() ?: return null
        return identityOf(packageInfo)
    }

    /**
     * `GET_SIGNING_CERTIFICATES` only exists from API 28; minSdk is 24, and on those devices the
     * archive/installed info carries the deprecated `signatures` array instead. Both are read in
     * [identityOf] behind the same API-level branch, so the flag and the field always agree.
     */
    private fun signingFlags(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            @Suppress("DEPRECATION")
            PackageManager.GET_SIGNATURES
        }

    private fun identityOf(packageInfo: PackageInfo): ApkIdentity {
        val signers: Array<android.content.pm.Signature>
        val history: Array<android.content.pm.Signature>
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val signingInfo = packageInfo.signingInfo
            signers = signingInfo?.apkContentsSigners ?: emptyArray()
            // `signingCertificateHistory` is only meaningful for a single-signer app (it is null
            // for multi-signer ones); falling back to the current set keeps the comparison exact.
            history = signingInfo?.signingCertificateHistory ?: signers
        } else {
            @Suppress("DEPRECATION")
            signers = packageInfo.signatures ?: emptyArray()
            history = signers
        }
        return ApkIdentity(
            packageName = packageInfo.packageName,
            signerDigests = signers.mapTo(mutableSetOf()) { sha256Hex(it.toByteArray()) },
            signerHistoryDigests = (signers.asSequence() + history.asSequence()).mapTo(mutableSetOf()) {
                sha256Hex(it.toByteArray())
            },
            versionCode = PackageInfoCompat.getLongVersionCode(packageInfo),
        )
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    /** What an APK (or the installed app) is, in the three terms the installer will enforce. */
    private data class ApkIdentity(
        val packageName: String?,
        val signerDigests: Set<String>,
        val signerHistoryDigests: Set<String>,
        val versionCode: Long,
    )
}
