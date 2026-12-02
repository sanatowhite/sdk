# AGENTS.md — `:integritykit`

Directory-scoped guidance for AI agents working inside this module. Only what is specific to this
module — JDK version, spotless, the gate commands live in the root `AGENTS.md`/`CLAUDE.md`.
`CLAUDE.md` in this directory is the same text (the repo keeps the two in sync).

## What this module is, and its boundary

A runtime self-check with exactly two judgements: **is the running binary still signed by us**
(`SignatureState`) and **does the device look rooted** (`RootConfidence`), merged into one
`IntegrityReport` by `Integrity.check(context, expected)`. The host-facing story, the signal table
and the "this is not a security boundary" argument live in [`README.md`](README.md) — do not
duplicate them here.

## Rules

1. **Tier 0 — zero internal module dependencies, zero third-party runtime dependencies.**
   `verifyModuleGraph` maps `:integritykit` to `emptySet()`. Nothing from `:core-common`,
   `:core-telemetry` or `:core-files`; the module has its own small value types so a consumer can
   take it without the assembly layer. AndroidX is not needed at all — adding it for a convenience
   helper is the change to refuse.
2. **The judgement is pure Kotlin and must stay that way.** "Given these observations, what should
   happen" belongs in `RootDetector` / `SignatureInspector.decide`; `AndroidSystemProber` is allowed
   to do nothing but read and report. That split is the only reason the root half is testable on a
   machine that is not rooted (which is every machine, including CI).
3. **`SystemProber` is the seam, and `null` means unreadable.** Never widen it into "returns the
   answer" — a method that returns `false` for both "no" and "could not read" destroys the
   `probe_incomplete` signal, which is the module's whole fail-closed story. When adding a probe:
   `null` for "could not read", a boolean for a definitive answer.
4. **A signal id is a public constant.** The ids in `RootDetector.SIGNAL_CONFIDENCE` are what hosts
   put in telemetry; a rename changes dashboards and alert rules. Adding a probe means two edits in
   the same commit (the probe call and the table entry) plus the README table row. A signal whose id
   is missing from the table contributes **no** confidence by design, so a half-done addition is
   silently inert rather than silently alarming.
5. **Additive-only public API**, snapshotted in `api/integritykit.api`. The snapshot is javap-based,
   so `internal` types (`SignatureInspector`, `Certificates`) and the private companion constants of
   `AndroidSystemProber` appear in it. That is expected — see the root `AGENTS.md`.
6. **No `@Composable`, no Hilt, no `-hilt` companion.** Same shape as `:permissionkit` /
   `:safemodekit`: there is nothing to inject and nothing to render. `sanato.android.library` (not
   `.library.compose`) keeps the consumer's minimum compileSdk at 37.0.
7. **Nothing in here may act on the verdict.** No `System.exit`, no `killProcess`, no data deletion,
   no "disable the feature" default. `IntegrityReport.isCompromised` is a value; what a host does
   with it is the host's decision, documented as a product decision. A PR that makes the module
   self-enforce is a design change, not a bug fix.

## Behaviour that looks wrong but isn't

- **`RootConfidence.None` does not mean "unrooted".** There is no Android API that certifies a
  device is clean, and a device running Shamiko looks exactly like a stock one. `None` means "no
  signal fired". The unreadable-source case is handled separately (`probe_incomplete`), so "could
  not read" cannot masquerade as "clean".
- **`build_tags_test_keys` is `Strong`, so every emulator reports `Strong`.** That is correct: an
  emulator build is genuinely signed with AOSP test keys. Tests must not assert `None` on the
  emulator, and the demo row only asserts that detection completed and landed in one of the three
  buckets.
- **A `su` binary is only `Suspicious` while executing `su` is `Strong`.** A binary on disk can be a
  leftover from a factory/dev image and proves no privilege was ever granted; a successful
  `su -c id` does.
- **A lineage match is a `Match` — but only for a single-signer app and only when *every* expected
  digest is in the lineage.** APK Signature Scheme v3 rotation leaves the old certificate in
  `signingCertificateHistory`, so strict equality would call a correctly rotated app repackaged.
  Loosening it to "any expected digest in the lineage" is how one old certificate would vouch for a
  set that is not ours.
- **The flag and the field must agree.** `GET_SIGNING_CERTIFICATES` + `signingInfo` on API 28+, the
  deprecated `GET_SIGNATURES` + `PackageInfo.signatures` below it. Mismatching them returns an empty
  set, which reads as `Unknown` — indistinguishable from a tampered app in a dashboard.
- **An empty `expected` set is `Unknown`, never `Match`.** A `Match` there turns "someone forgot to
  configure the digest" into "verification is off and says it passed".
- **`installerPackageName` falls back from `getInstallSourceInfo()` to `getInstallerPackageName()`.**
  Both are the same fact; a sideloaded install legitimately has neither, and the field is context,
  not a verdict.
- **Signature signals are merged first, then root signals** (in detection order). The order is
  asserted by a test because it is what makes a log readable; it is not part of the telemetry
  contract.

## Coverage gaps (deliberate, stated rather than faked)

- **`AndroidSystemProber`'s real reads are not unit-tested** — `File(...).canWrite()`, a real
  `getprop` process, a real `su` invocation. Robolectric cannot supply any of them meaningfully, and
  asserting what a particular emulator reports would encode that emulator's build as the spec. The
  judgement they feed *is* covered exhaustively through a fake `SystemProber`.
- **No test proves a hidden root is detected** — by construction nothing can; that is the boundary
  in the README, not a gap to close.
- **`probe_incomplete` for `/proc/self/mounts`** is covered only indirectly (the fake returns the
  same "unreadable" for both proc files); a device where `maps` is readable and `mounts` is not was
  not reproduced.

## The one command after touching this module

```bash
./gradlew :integritykit:testDebugUnitTest :integritykit:apiCheck
```
