# LKF1 golden vectors — cross-toolchain fixtures

These files are the proof that `logkit/ios/Sources/AppKitLogKit` and Android `:logkit` read each other's
files. Both write the **same** on-disk format (`LKF1`); "the two implementations look the same" is
not evidence, so each platform owns one committed archive here and the *other* platform's test
decodes it and asserts every field.

| File | Written by | Read and asserted by |
|---|---|---|
| `android-written-lkf1.logkit` | `logkit/android/src/test/.../GoldenVectors.kt` via the real `LogWriter` pipeline | `logkit/ios/Tests/AppKitLogKitTests/LogFormatGoldenVectorTests.swift` |
| `ios-written-lkf1.logkit` | `LogFormatGoldenVectorTests.swift` via the real `LogStore`/`LogFrameCodec` path | `logkit/android/src/test/.../GoldenVectorInteropTest.kt` (independent decoder, same code path as `tools/logkit-decrypt`) |

Golden content, identical on both sides (`GoldenVectors.kt` is the canonical definition):

- `keyId` = `0x4eff3ddc` = SHA-256(SPKI DER)[0,4), `fileSeq` = 0, `pid` = 4242,
  `processTag` = `golden`, `createdAtWallMillis` = 1700000000000,
  `createdAtElapsedNanos` = 1000000000
- `metadata` = `app=logkit-golden`, `producer=<android|ios>`, `spec=lkf1-v1`
- Frame 0 holds records 0–1, frame 1 holds record 2
- Record 0: seq 0, DEBUG, `golden`/`main`, `hello from LKF1`
- Record 1: seq 1, WARN, `checkout`/`worker-1`, `unicode ✓ 中文 émoji 🚀`
- Record 2: seq 2, ERROR, empty tag / empty thread / empty message (the awkward-but-legal case)

## The key pair (TEST ONLY)

`golden-p256-private-key.pem` is a throwaway P-256 key generated once with
`openssl ecparam -name prime256v1 -genkey`. It exists only so both toolchains can decrypt these
fixtures. **It is not the recipient key of either module** and must never be used as one — the
production keys are `BuiltInRecipientKey` on each platform, whose private halves are deliberately
absent from the repository.

Three representations of the same pair, because each toolchain wants a different one — the Swift
test cross-checks them (raw scalar → public key → SPKI → `keyId`) so they cannot drift silently:

- `golden-p256-private-key.pem` — PKCS#8 PEM, what Kotlin's `KeyFactory`/`PemKeyLoader` reads
- `golden-p256-scalar.hex` — the 32-byte private scalar, what `CryptoKit`'s
  `P256.KeyAgreement.PrivateKey(rawRepresentation:)` needs
- `golden-p256-public-key.b64` — base64 SubjectPublicKeyInfo DER, what `LogKitConfig` takes

## Regenerating

Only after an **intentional** format change, and both sides must be regenerated together:

Both commands run from the repository root (the Swift package's root is the repo root):

```bash
LOGKIT_GOLDEN_WRITE=1 ./gradlew :logkit:testDebugUnitTest --tests "io.sanato.logkit.GoldenVectorInteropTest"
LOGKIT_GOLDEN_WRITE=1 swift test    # then grep the output for "Test Suite 'LogFormatGoldenVectorTests'"
```

⚠️ Do **not** narrow the Swift run with `--filter`: on the host toolchain it matches nothing and
exits 0 with "Executed 0 tests", which looks like a pass while having regenerated nothing.

These fixtures live in the `logkit` **module** directory (`logkit/fixtures/`), deliberately outside
both SPM target directories — Android's `:logkit` tests and iOS's `AppKitLogKitTests` read the same
two files, so they cannot belong to either platform's tree. That is the whole reason they moved here
when the repository became module-first.

Without the environment variable both tests assert instead of write: the Kotlin one compares the
committed Android archive with freshly-produced bytes, and the Swift one does the same for the iOS
archive. A writer change without regenerating fails loudly, which is the point.

Note that the two archives are *not* byte-identical to each other — they are written by two
different implementations with their own random material. What must match is the layout, the
parameters, and the decoded content.
