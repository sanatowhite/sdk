# Architecture Decision Records

> **Layout note (2026-12).** The repository is now **module-first**: one top-level directory per
> capability, with each module's platform halves underneath it (`<module>/android/`,
> `<module>/ios/`), and both build roots at the repository root — `gradlew`, `settings.gradle.kts`,
> `build.gradle.kts`, `build-logic/` and `Package.swift` all live there. Cross-module scripts moved to
> `tools/`, the demo to `demo/ios/`, and the cross-platform `LKF1` fixtures to `logkit/fixtures/`.
>
> Before that it was platform-first (`android/` + `ios/` side by side), and before *that* everything
> Android lived at the repo root. The ADRs below were written across all three eras, so **paths in
> their prose are the layout of the time they were written** (`gradle/version.properties` is now
> `version.properties`; `android/checks/consumer-smoke` is now `checks/consumer-smoke`; a bare
> `./gradlew` now runs from the repo root, with no `cd`). The decisions themselves are unchanged; the
> ADRs are historical records and are deliberately not rewritten.

Lightweight ADRs (context / decision / consequences) for the choices made while turning `version-check-sdk` into `android-app-template`, and later while turning its `core-*`/`feature-*` modules into real published SDK artifacts. These record *why*, not *what* — the code and per-module READMEs already show what was built.

- [0001 — Monorepo template, SDK mirrored out via `git subtree`](0001-monorepo-with-subtree-sdk-mirror.md) — ⚠️ superseded by 0008
- [0002 — AGP 9 built-in Kotlin, with Kotlin/KSP versions overridden via `buildscript`](0002-agp9-built-in-kotlin-override.md)
- [0003 — Module topology, enforced by a real Gradle task, not just convention](0003-module-topology-and-verify-module-graph.md)
- [0004 — Hilt + KSP for `:app`, `javax.inject` only in `core-*`](0004-hilt-ksp-di-boundary.md) — ⚠️ partially superseded by 0008
- [0005 — `version.properties` as the single source of truth for app versioning](0005-version-properties-not-git-tags.md)
- [0006 — Pluggable `Telemetry` abstraction with Firebase as an optional, off-by-default backend](0006-telemetry-abstraction-optional-firebase.md) — ⚠️ partially superseded by 0008
- [0007 — What the template deliberately does not ship (Room, auth, in-app review)](0007-deliberately-excluded-capabilities.md) — ⚠️ "No authentication" bullet superseded by 0012
- [0008 — Turn `core-*`/`feature-*` into real published SDK modules, not fork-and-copy](0008-sdk-publishing-architecture.md)
- [0009 — The `api()` vs `implementation()` judgment rule for published modules](0009-api-vs-implementation-judgment-rule.md)
- [0010 — `:logkit` is a log pipeline, not a detector; `:core-telemetry` still does the detecting](0010-logkit-pipeline-vs-apm-detection.md)
- [0011 — When a published module may carry a heavyweight vendor dependency](0011-vendor-backed-backend-modules.md)
- [0012 — Firebase-hosted auth + WebSocket-in-`:core-net`, supersedes 0007's "No authentication"](0012-firebase-auth-and-websocket.md)
- [0013 — `:downloadkit` depends on `:core-net`, breaking the zero-dependency `*kit` pattern](0013-downloadkit-depends-on-core-net.md)
- [0014 — Device-bound request signing (`:core-security`/`:security-net-hilt`), design only — implementation not started](0014-request-signing-and-device-enrollment.md)
- [0015 — `:safemodekit`: app disguise as a zero-dependency `*kit` module](0015-safemodekit.md)
- [0016 — Android 17 (API 37) 升级：compileSdk 37.1 + targetSdk 37，以及行为变更审计](0016-android-17-api-37-upgrade.md)
- [0017 — iOS 侧镜像：`ios/` 里的 Swift Package 复刻同一套模块图](0017-ios-scaffold-mirroring-the-android-module-graph.md)
- [0018 — 一次全仓安全审计之后：把承诺变成机制（发布签名、收件方密钥、flag 覆盖、秘密扫描、API 快照对 base 校验）](0018-security-review-gates.md)
- [spike 0000 — Hilt library-module `@Module` aggregation (empirical spike behind 0008)](spike-0000-hilt-library-module-aggregation.md)
