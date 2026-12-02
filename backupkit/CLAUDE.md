<!-- 与 backupkit/AGENTS.md 内容一致（Claude Code 自动加载目录内的 CLAUDE.md；两份要保持成对，改一处就改另一处）。 -->

# :backupkit — module notes for AI sessions

Repo-wide rules (JDK 17, spotless, apiCheck, PR gates) live in the root `AGENTS.md`. This file only
carries what is specific to this module. The format spec, the public API list and the "why" of every
design decision are in `README.md` — read that first; this is the short list of traps.

## What this module may depend on

- **Zero third-party deps beyond `kotlinx-coroutines-android`** (and that one is `api` because
  `CoroutineDispatcher` is in a public signature). No OkHttp, no Tink, no BouncyCastle, no jsoup.
  Crypto is `javax.crypto` + `java.security` only.
- **No `sanato.android.library` convention plugin** — only the two additive mix-ins
  (`sanato.android.library.published`, `sanato.api.check`). Anything else silently changes the
  published artifact. `verifyModuleGraph` maps this module to `emptySet()`: no project deps at all.
- `:backupkit-drive` is where a vendor SDK is allowed to live; nothing vendor-shaped belongs here.

## The three "one implementation, one caller" rules

Each of these exists because the same policy had drifted into two copies and one of them was wrong.
If you touch one, look for the other side before you change the behaviour.

1. **Media/entry names → `archive/ArchiveEntryNames`.** Both `ArchiveReader` (zip entry names) and
   `BackupOrchestrator` (names out of the *decrypted* manifest) must call
   `ArchiveEntryNames.resolveWithin(dir, name)`. Do not re-implement the checks at a call site, and
   do not let a `File(mediaDir, name)` exist without passing through it. An unsafe name is dropped
   with a `warn` — the record's text still imports.
2. **Header parameters → `ContainerHeaderCodec.decode`.** `kdfIterations`/`saltLength`/`ivLength`/
   `macLength`/`keyLength`/`headerLength` are unauthenticated and are consumed *before* the MAC
   exists. They are hard-validated against the constants in `BackupAlgorithms` before any PBKDF2 or
   `IvParameterSpec` sees them; violations throw `BackupFormatException.InvalidHeaderParameter`.
   Never move that validation after a derivation.
3. **Temp files → `resetScratchDir()` only.** `workDir` is the SDK's own scratch space: it is wiped
   whole on entry to every public operation and the SDK writes only under
   `workDir/backupkit-work/`. There is deliberately **no filename whitelist** any more (the old
   `sweepWorkDir()` cleaned three prefixes while the real files were named `snapshot_*.zip`,
   `bundle_*.zip`, `*_seal_*.sdb`, `audit_*`). Do not add one back; put new temp files in the
   scratch dir and they are covered. Consequence: one `workDir` cannot serve two concurrent ops.

## Legacy formats

- `LegacySdbCodec` is **read-only history, replicated byte for byte** from the pre-migration app
  (including its oddities: the `toInt().toChar()` passphrase mapping, an HMAC that covers only
  `salt‖iv‖ciphertext`). Never "improve" it — a reformatted derivation just stops reading real
  users' old files.
- Bare zip (`PLAIN_ZIP`) is **rejected by default** (`Sbk1BackupCodec()`). It is unauthenticated:
  the passphrase does not participate, and the legacy manifest skips the `payloadSchema` check. Only
  `Sbk1BackupCodec(allowUnauthenticatedLegacyRestore = true)` — an explicit host decision — may read
  it. Do not "restore compatibility" by flipping that default.

## Building / testing

```bash
./gradlew :backupkit:testDebugUnitTest :backupkit:apiCheck          # after touching this module
./gradlew :backupkit-drive:testDebugUnitTest :backupkit-drive:apiCheck
./gradlew spotlessCheck verifyModuleGraph                          # formatting + module graph
./gradlew :backupkit:apiDump                                        # ONLY for additive API changes
```

- Unit tests run on the mockable `android.jar`, so `org.json` methods throw unless the real
  implementation is on the test classpath — that is why `testImplementation("org.json:json:…")`
  exists. Don't remove it because "nothing imports it".
- `:backupkit` has `apiCheck`: adding a **constructor parameter** to a published class removes the
  old JVM signature and fails. Keep the old constructor as a secondary constructor with defaults
  pointing at the safe side (see `Sbk1BackupCodec`).
- Security-relevant tests must contain a positive control next to every "this is rejected" case
  (a legitimate container still restores / a legitimate media name still resolves), otherwise the
  suite can go green by rejecting everything.
