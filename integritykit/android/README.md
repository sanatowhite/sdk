# :integritykit

## What this is — read this section before using it

A **runtime self-check** that answers two questions about the app that is currently running:

1. **Is this binary still signed with the certificate I signed it with?**
   (`SignatureState` — `Match` / `Mismatch` / `Unknown`)
2. **Does this device look rooted?** (`RootConfidence` — `None` / `Suspicious` / `Strong`)

And one thing this module deliberately does **not** do: act on the answer.

Published coordinate `com.github.sanatowhite.sdk:integritykit:<version>` (repo-wide SDK version).
**Tier 0**: zero internal module dependencies, zero third-party runtime dependencies, AndroidX-free
(minSdk 24). No Hilt, no `-hilt` companion, no Compose compiler plugin, no DI framework.

### This is not a security boundary

Say it plainly, because the failure mode of modules like this one is a team treating the number it
returns as an enforcement point:

- **Root detection is a pile of heuristics, not a detector.** Every signal this module reads — a `su`
  binary, `ro.debuggable`, `/proc/self/maps` contents, a Magisk path — is something a root-hiding
  tool (Magisk + Shamiko, Zygisk modules, a patched kernel) can and routinely does make invisible to
  an ordinary app process. A `RootConfidence.None` therefore means "I saw nothing", never "this
  device is clean". A determined attacker with physical access wins in minutes.
- **Signature verification stops exactly one attack: re-signing.** It catches an APK that was
  unpacked, modified, and re-signed with a different key. It does **not** catch code injected into
  a process that is already running under the legitimate signature (frida-gadget, an Xposed module,
  a debugger on a debuggable build), because from inside the process the *binary* really is still
  yours.
- **Both halves run inside the attacker's blast radius.** This module is ordinary app code: whoever
  can rewrite the app can delete the call, stub the result, or patch `PackageManager` back. Its value
  is against the honest majority of repackaging and against answering "how often does this happen in
  the field", not against a targeted attacker.
- **It is also not an attestation.** It proves nothing to a *server*, because everything it reports
  is produced by the client. Play Integrity API / DeviceCheck exist for that, and they are a different
  (server-side, Google/Microsoft-signed) primitive.

### Default policy: report, do not block

The module's whole design assumes this shape:

```
check → report a signal → keep working
```

- The kind of response it is built for is a telemetry event, a support-desk note, or (at most) an
  in-product notice — not a kill switch.
- **Never** make "detected" mean "exit / wipe data / disable a paid feature" by default. Every root
  signal here can be a false positive on a legitimate device (a factory `userdebug` unit, a device
  with a stale `su` in `/data/local/tmp`, an emulator reporting `test-keys`). Handing availability to
  a heuristic is how a false positive becomes an outage or a support ticket you cannot answer.
- Nothing in this module calls `System.exit`, `Runtime.halt`, `killProcess`, or deletes anything. If
  a host decides to take a stronger action, that is a product decision made in the host, with its own
  evidence and its own appeal path.

### Unknown is a value, not a pass and not a failure

Every judgement here can answer "I could not tell":

| Situation | Answer | Why not the other two |
|---|---|---|
| `expected` is empty | `SignatureState.Unknown` | A `Match` would turn "forgot to configure the digest" into "always passes" |
| `PackageManager` refused the read | `SignatureState.Unknown` | Falling back to `Match` is a bypass; `Mismatch` would accuse a device of tampering for a platform refusal |
| `/proc/self/maps` or the property table unreadable | `probe_incomplete` signal → `Suspicious` | An unreadable source is not a clean bill of health either |

`Unknown` never counts as `isCompromised`. That is the direction this module points: a **possible**
problem is reported, a **definite** one is flagged, and neither one is allowed to silently become the
other.

## Install

```groovy
// settings.gradle: JitPack
dependencyResolutionManagement { repositories { maven { url 'https://jitpack.io' } } }

// module — <version> is the repo-wide SDK version (version.properties: sdkVersion)
dependencies { implementation 'com.github.sanatowhite.sdk:integritykit:<version>' }
```

No manifest entries, no provider, no activity, no service is contributed. Nothing is read at class
load: `Integrity.check` runs nothing until you call it.

## Wiring (copy-paste)

### 1. Put your certificate digest in the build

`expected` is the SHA-256 of the **certificate DER** (not of the APK, not of the public key), as
lowercase hex. Three ways to get it, all correct:

```bash
# a) from the keystore you sign with (release), needs the store password
keytool -list -v -keystore release.keystore -alias <alias> | grep -A1 'SHA256:'
#    → "SHA256: 3f:2a:...:9c"  → strip the colons, lowercase: 3f2a...9c

# b) from a built APK you trust
apksigner verify --print-certs app-release.apk | grep 'SHA-256 digest'
# or: keytool -printcert -jarfile app-release.apk

# c) from inside the app, once, at debug time
#    (the demo row in this repo does exactly this — see app/.../ProbesTier0.kt)
```

Then feed it to the build, so it is not a literal in source:

```kotlin
// app/android/build.gradle.kts
android {
    defaultConfig {
        // e.g. from gradle.properties / CI secret, comma-separated for a multi-signer app
        buildConfigField("String", "INTEGRITY_CERT_SHA256", "\"${project.findProperty("certSha256") ?: ""}\"")
    }
    buildFeatures { buildConfig = true }
}
```

```kotlin
// the digest set for this variant (a set, because a multi-signer app must list all of them)
val expected =
    BuildConfig.INTEGRITY_CERT_SHA256
        .split(',')
        .map(String::trim)
        .filter(String::isNotEmpty)
        .toSet()
```

An empty set is allowed and means `Unknown` — which is what you get if CI forgets the property.
That is intentional and observable (see "Report it" below); it is not a silent pass.

### 2. Run it once per launch, off the main thread

```kotlin
// In a ViewModel / initializer / worker — NOT in Activity.onCreate on the main thread:
// check() reads files, /proc and the property table, and may spawn `getprop` and `su`.
val report = withContext(Dispatchers.IO) { Integrity.check(context, expected) }
when (val signature = report.signature) {
    SignatureState.Match -> Unit
    is SignatureState.Mismatch -> {
        // The binary is not signed by us: report it. Do not, by default, do anything else.
        Log.e("integrity", "signed by ${signature.actual}, expected ${signature.expected}")
    }
    is SignatureState.Unknown -> Log.w("integrity", "could not verify signature: ${signature.reason}")
}
if (report.rootConfidence == RootConfidence.Strong) {
    Log.w("integrity", "strong root signals: ${report.signals.map { it.id }}")
}
```

`isCompromised` is the convenience predicate for "a definite problem" — `Mismatch` or
`RootConfidence.Strong`. `Suspicious` and `Unknown` never set it.

### 3. Report it (this is the part that makes the module useful)

`:integritykit` does not depend on `:core-telemetry` (Tier 0 stays zero-dependency), so the host
forwards it. `IntegrityReport` is a plain value object with no Android types inside, and the ids are
a closed vocabulary, so the event has bounded cardinality:

```kotlin
// e.g. in your startup initializer, behind your existing consent switch
private fun reportIntegrity(telemetry: Telemetry, report: IntegrityReport) {
    telemetry.eventIfEnabled("integrity_check") {
        mapOf(
            "signature" to when (val s = report.signature) {
                SignatureState.Match -> "match"
                is SignatureState.Mismatch -> "mismatch"
                is SignatureState.Unknown -> "unknown"
            },
            // Deliberately the *verdict*, not each signal: `root` has three values, and the ids
            // below are already grouped into it. Sending every id as its own event multiplies
            // your event volume by the device count with no extra information.
            "root" to report.rootConfidence.name.lowercase(),
            "debuggable" to report.isDebuggable,
            // Bounded: an id is either in integritykit/README.md's table or it is not.
            "signals" to report.signals.joinToString(",") { it.id },
            // Only interesting when it is not null, and already a package name the platform gave us.
            "installer" to (report.installerPackageName ?: "none"),
        )
    }
}
```

Two rules for this event:

- **Do not send `detail`** on the `integrity_check` event. It is for logs and support tickets; it
  contains paths and digests and it is per-device unique.
- **Group by id, never by detail.** See the signal table below for why the ids exist at all.

Firebase/analytics note: `signature=mismatch` is rare and worth an alert; `root=strong` on an
emulator fleet is normal — filter by `debuggable=false` before drawing conclusions.

## What it reads, and what each reading means

### Signature half

| Input | Rule |
|---|---|
| `expected` empty | `Unknown("no expected certificate digests were configured")` |
| `GET_SIGNING_CERTIFICATES` (API 28+) | compares `signingInfo.apkContentsSigners` |
| `GET_SIGNATURES` (API 24–27) | compares the deprecated `PackageInfo.signatures`; the flag and the field always agree |
| current set == expected set | `Match` (order-insensitive, **all** signers) |
| one signer, every expected digest in `signingCertificateHistory` | `Match` — a v3 rotation is a legitimate change |
| anything else | `Mismatch(actual, expected)`, both sides lowercase-hex SHA-256 of the certificate DER |
| `PackageManager` threw / returned null | `Unknown` |

Two subtleties that are the reason this half is a module and not three lines:

- **A multi-signer app is a set.** One matching certificate out of two is *not* the same identity —
  the sets must be equal. "Any one of them matches" is how an attacker's extra signer rides along.
- **v3 rotation moves the current certificate legitimately.** After a rotation the binary carries
  the new certificate and the old one is only in `signingCertificateHistory`. Strict equality would
  call a correctly rotated app repackaged — so a single-signer current set whose *every* expected
  digest appears in the lineage is a `Match`, and nothing more lenient than that.

### Root half

`RootConfidence` is derived from the signals by one rule: any `Strong` → `Strong`; else any
`Suspicious` → `Suspicious`; else `None`. An unknown id contributes nothing (a new signal cannot
silently raise a verdict nobody reviewed).

| id | confidence | probe | why that confidence |
|---|---|---|---|
| `su_executable` | `Strong` | `su -c id` exits 0 and prints `uid=0(root)` | executing `su` and getting a root shell is not something a stock, locked-down device does |
| `system_writable` | `Strong` | `/system`, `/system/bin` or `/system/xbin` writable by this process | a read-only system partition is the whole point of a stock build |
| `debuggable_property` | `Strong` | `ro.debuggable=1` | retail builds ship `0`; with `1` any process can get a root adb shell |
| `insecure_boot` | `Strong` | `ro.secure=0` | same reasoning, older property |
| `build_tags_test_keys` | `Strong` | `Build.TAGS` contains `test-keys` | no OEM ships a production device signed with AOSP's test keys (emulators do — see below) |
| `maps_frida` | `Strong` | `/proc/self/maps` mentions `frida` (case-insensitive) | instrumentation code mapped into **our own** process; we never load it |
| `maps_xposed` | `Strong` | `/proc/self/maps` mentions `xposed` | same |
| `su_binary` | `Suspicious` | a `su` at one of 9 well-known paths | some OEM images and dev units ship one, and a stale binary proves nothing was granted |
| `magisk_path` | `Suspicious` | `/data/adb/magisk`, `/data/adb/modules`, `/sbin/.magisk`, `/debug_ramdisk/magisk`, … | real evidence, but trivially hideable — absence proves nothing and presence is one mount away from benign |
| `magisk_mount` | `Suspicious` | `/proc/self/mounts` mentions `magisk` | a mount name, not a privilege |
| `maps_magisk` | `Suspicious` | `/proc/self/maps` mentions `magisk` | says "rooted device", not "we are hooked" |
| `frida_path` | `Suspicious` | `/data/local/tmp/frida-server`, `re.frida.server`, `frida-gadget.so` | a stale artifact on disk that may never have been started |
| `xposed_path` | `Suspicious` | `XposedBridge.jar`, `libxposed_art.so`, `/data/adb/lspd` | same |
| `build_type_non_release` | `Suspicious` | `Build.TYPE` is `userdebug` or `eng` | developer units and some factory images legitimately report this |
| `probe_incomplete` | `Suspicious` | the property table, `/proc/self/maps` or `/proc/self/mounts` could not be read | an unreadable source must not look like a clean device (the "unknown ≠ trustworthy" rule) |

The split is not "how root-looking is this" but **"could a stock retail device show this on its
own"**. Note the asymmetry it produces, which is the honest one for a reporting signal: a *hidden*
root looks like `None`, never like a false accusation.

**Emulators** report `test-keys` and often `userdebug`, so a `Strong` verdict there is correct, not a
bug. Do not assert `None` in a test that runs on an emulator.

### Context fields (not verdicts)

| Field | Why it is reported |
|---|---|
| `isDebuggable` | a `Mismatch` on a debuggable build is very often the developer's own second keystore; a `Mismatch` on a non-debuggable build is the interesting one |
| `installerPackageName` | `com.android.vending` vs `null` (sideload) changes how you read a `Mismatch` |

## API at a glance

| Type | Purpose |
|---|---|
| `Integrity` | `check(context, expected)` — the one entry point, never throws |
| `IntegrityReport` | `signature`, `isDebuggable`, `installerPackageName`, `rootConfidence`, `signals`, `isCompromised` |
| `SignatureState` | `Match` / `Mismatch(actual, expected)` / `Unknown(reason)` |
| `RootConfidence` | `None` / `Suspicious` / `Strong` |
| `IntegritySignal` | `(id, detail)` — `id` is stable and low-cardinality, `detail` is for humans |
| `RootDetector` | `detect(prober): RootVerdict`, `confidenceOf(signals)` — the pure judgement, testable off-device |
| `SystemProber` | the six reads the judgement needs; production is `AndroidSystemProber`, tests fake it |
| `AndroidSystemProber` | the real implementation (`File`, `/proc`, `getprop`, `su`) |

iOS mirror (`AppKitIntegrity`): same `SignatureState` / `RootConfidence` / `IntegritySignal` /
`IntegrityReport` semantics and the same "report, do not block" default; the platform reads differ
(`SecCode`, `sysctl`, `canOpenURL("cydia://")`) but the three buckets mean the same thing.

## Maintenance

```bash
./gradlew :integritykit:testDebugUnitTest    # 40 rules, pure JVM + Robolectric, no device
./gradlew :integritykit:apiCheck             # public API frozen against api/integritykit.api
./gradlew verifyModuleGraph                  # Tier 0: zero internal module dependencies
```

The signature tests drive a real `PackageManager` through Robolectric's `ShadowPackageManager`
(the same technique as `updatechecker`'s `ApkVerifierTest`); the root tests drive `SystemProber`
directly, so no test needs a rooted device and no test asserts what a particular emulator reports.

After an intentional public-API addition: `./gradlew :integritykit:apiDump` and commit
`api/integritykit.api`. Adding a **signal** is two changes in one commit: the probe in
`RootDetector.detect` and its entry in `RootDetector`'s `SIGNAL_CONFIDENCE`, plus a row in the table
above. A signal whose id is not in the table contributes no confidence, on purpose.

Module-specific gotchas live in `AGENTS.md` / `CLAUDE.md` (same content).
