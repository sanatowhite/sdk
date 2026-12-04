# :updatechecker — AI notes

Read the root `AGENTS.md` first (JDK 17, the four gates, the four `:updatechecker` rules). This
file only holds what is specific to this module. `AGENTS.md` and `CLAUDE.md` in this directory are
the same document — change both together.

## What this module is

In-app update check + APK download + verification + install hand-off, published as
`com.github.sanatowhite.sdk:updatechecker`. No UI, no auth, no HTTP client beyond
`HttpURLConnection`/`org.json`, no project dependencies, no third-party dependencies beyond
`androidx.core:core-ktx` (`implementation`) and `kotlinx-coroutines-android` (`api`). Public API is
additive-only (`sanato.api.check` enforces what javap can see; see root `AGENTS.md`'s caveat that
javap cannot see Kotlin `internal`).

`AndroidManifest.xml` declares the SDK's own `FileProvider` subclass
(`${applicationId}.versioncheck.fileprovider`) — never swap it for `androidx…FileProvider`
directly, and never change the authority (see README's 经验教训).

## The delivery chain, and why each step is shaped that way

`check()` → `showUpdateDialog()`/`download()` → DownloadManager → receiver → `ApkVerifier` →
`ApkInstaller` (stage in private storage → installer intent).

Rules that are load-bearing; each one has a test that goes red if it is reverted:

1. **`ApkVerifier` compares the APK against the installed app, not against the config.** Package
   name, signer-certificate SHA-256 set, and the APK's real `longVersionCode` vs the announced one.
   `sha256` alone is worthless here — the digest and `apkUrl` arrive in the same document.
   - API 28+: `GET_SIGNING_CERTIFICATES` + `signingInfo.apkContentsSigners`.
   - API 24–27 (minSdk 24): `GET_SIGNATURES` + `PackageInfo.signatures`. Flag and field are read
     behind the same `SDK_INT` branch on purpose.
   - Multi-signer: the full set must match (set comparison, order-insensitive). Key rotation
     (v3 lineage) is allowed only in the single-signer shape, via the installed app's
     `signingCertificateHistory`; otherwise a legitimate rotation locks itself out.
   - Everything fails closed: unreadable archive / no signer / unreadable installed identity =
     rejection with a human-readable reason.
2. **A rejected APK is deleted, and its DownloadManager task is removed.** The download is
   `VISIBILITY_HIDDEN` + `setVisibleInDownloadsUi(false)`: no system "download complete"
   notification, no Downloads-app entry. That notification was a full bypass — tap it and the
   installer opens the very file this SDK refused. **Because it is hidden, the library manifest
   must declare `android.permission.DOWNLOAD_WITHOUT_NOTIFICATION`:** Android 14+ checks that
   permission for hidden downloads, and without it `DownloadManager.enqueue()` throws
   `SecurityException("Invalid value for visibility: 2")` and crashes the host (regression fixed
   in this module's manifest, guarded by `ManifestPermissionsTest`).
3. **Verification never runs on the main thread.** `BroadcastReceiver.onReceive` runs on the main
   thread, so it calls `goAsync()` and verifies on `Dispatchers.IO`; `download()` does
   `withContext(Dispatchers.IO)`. The caller of `download()` is `viewModelScope`.
4. **`install(file)` re-verifies.** Its public signature is frozen (`Unit` return), so the
   expectation is remembered by `VerifiedApkStore` when the bytes passed verification; without a
   record it still checks package + signers. It then copies the verified bytes into
   `filesDir/apk_updates` and installs *that* copy — external storage is writable by other apps on
   API ≤ 29, so the original is a TOCTOU target.
5. **Both URLs must be https** (`UpdateUrlPolicy`). A rejected URL is `UpdateResult.Error`, never
   an exception. This is a documented behaviour change (local `http://` debugging now fails).

## Testing quirks (Robolectric)

- The real `PackageManager` is used in tests: `ShadowPackageManager.setPackageArchiveInfo()` +
  `installPackage()` supply the archive/installed `PackageInfo`, and `ShadowSigningInfo`
  (`setSignatures` / `setPastSigningCertificates`) supplies the signer sets. **No test-only seam is
  needed**, so don't add one. API 24 is covered by a separate `@Config(sdk = [24])` class because
  `signingInfo` does not exist there (the android-all jar for 24 is in the local cache).
- `ShadowPackageManager.installPackage()` replaces the whole `PackageInfo` and therefore drops the
  manifest-derived `<provider>` declarations; `ApkFixtures.installApp()` carries them back over,
  otherwise `FileProvider.getUriForFile` throws "Couldn't find meta-data".
- androidx `FileProvider` caches one `PathStrategy` per authority in a *static* map that survives
  between tests while each test gets a fresh temp `filesDir` → "Failed to find configured root".
  `ApkFixtures.resetFileProviderCache()` in `@Before` clears it.
- The main thread in Robolectric is named `SDK 34 Main Thread`, not `main`: assert thread affinity
  by comparing against `Looper.getMainLooper().thread`, never by name.
- `mockkObject(Sha256Verifier)` is how a test observes *which thread* hashes (and how it makes
  hashing slow/fail); it is the only reason `io.mockk` is a test dependency here, together with
  `DownloadManager` needing a cursor the real shadow cannot express.
- `enqueue()` deletes a stale destination first (DownloadManager fails permanently with
  `ERROR_FILE_ALREADY_EXISTS`), so a fake DownloadManager must write the bytes *inside* the
  `enqueue` answer, not before it.
- Wait for off-thread work with `ApkFixtures.awaitUntil { … }` (drains the main looper each turn)
  rather than `Thread.sleep`.

## Commands

```bash
./gradlew :updatechecker:test          # all unit tests (Robolectric, API 34 + 24)
./gradlew :updatechecker:apiCheck      # fails on any removed/changed signature
./gradlew :updatechecker:apiDump       # only after reviewing the diff: additions only
```

Featured tests: `ApkVerifierTest` (identity/downgrade/rotation, 11 cases),
`UpdateDownloadReceiverTest` (delete + remove + off-main-thread + install from private copy),
`UpdateDownloaderTest` (rejection, off-collector-thread, install re-verification, TOCTOU),
`ApkDownloaderTest` (notification invisibility) + `ManifestPermissionsTest` (hidden downloads
declare `DOWNLOAD_WITHOUT_NOTIFICATION`), `UpdateDialogPresenterTest` (forced update
survives the settings detour), `UpdateCheckerTest` (https-only).
