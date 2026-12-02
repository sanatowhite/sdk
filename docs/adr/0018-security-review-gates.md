# 0018 — 一次全仓安全审计之后：把承诺变成机制

- 状态：已采纳
- 日期：2026-12-02
- 相关：[0008](0008-sdk-publishing-architecture.md)（发布架构）、[0009](0009-api-vs-implementation-judgment-rule.md)（只增不减的 API）、[0010](0010-logkit-pipeline-vs-apm-detection.md)（`:logkit` 的职责边界）、[0011](0011-vendor-backed-backend-modules.md)（vendor 后端）、[0015](0015-safemodekit.md)（安全模式）

## 背景

对 32 个模块（Android）加 23 个 Swift target 做了一次全量安全审计。密码学实现经查是扎实的：手写 HKDF 逐字节符合 RFC 5869、AES-GCM 每文件新 key 且 nonce 由严格递增的 `frameIndex` 派生、帧 AAD 覆盖读方信任的每一个字段、SBK1 的 MAC 覆盖 header 且先验后解、加解密失败绝不回落成明文、两端 fixture 双向锁死格式。

问题几乎全部落在**实现之外**：默认值、文档与代码互相矛盾、发布流水线、以及"iOS 有 / Android 没有"和反过来的能力断层。共同点是同一类：**一条写在 README 里的规则，代码并不阻止违反它。**

本 ADR 记录哪些规则被升级成机制、哪些被明确留作文档约定（附理由）、以及为什么是这些而不是别的。

## 决定

### 1. 三条"安全规则"从散文变成可执行检查

| 规则 | 之前 | 现在 |
|---|---|---|
| 发布包必须真签名 | `Signing.kt` 找不到 keystore 就 warn 并回落到 debug 签名 | `-PrequireReleaseSigning` 硬失败，并指名缺哪个输入；`release.yml` 再断言签名证书不是 `CN=Android Debug` |
| 用户日志的收件方密钥必须换掉 | TEMPLATE.md 第 8 步的一段话 | `-PrequireRecipientKeyRotation` → `:app:verifyRecipientKeyRotation`，解析 `BuiltInRecipientKey.kt` 的字面量并比对 `SHA-256(SPKI)[0..3]` |
| release 包不能使用本地 flag 覆盖 | "release 传 `false`"，纯约定 | `Flags.isDebugBuild` 是闸的第二个独立半边；默认 `{ false }`，漏配立刻在开发期失效而不是静默留在生产 |

后两条刻意做成**属性/新增方法**而不是构造参数：给已发布的 `FlagsConfig`（data class）加参数会删掉旧的 JVM 构造器并改变 `copy` 的签名，`apiCheck` 会（正确地）拒绝。这条例子在 0018 之后应当被当成通用做法：**给已发布的 Kotlin 类型加能力，优先加成员，不要加构造参数。**

同样的坑在 `:auth-net-hilt` 上又出现一次：带默认值的构造参数**不会**保留原 arity 的 JVM 构造器，只生成 mask 构造器。那里的解法是 `@JvmOverloads` + 次要构造器。

### 2. 秘密扫描必须有 CI 版本

`lefthook.yml` 声称 pre-commit 是"第一道防线、CI 是最终防线"。实际情况：本机没装 lefthook、`.git/hooks` 是空的、CI 没有扫描 job —— 两道防线都不存在。`ios/Tests/Fixtures/golden-p256-private-key.pem`（真实 P-256 私钥）就是这样进库的，而且它甚至不在 allowlist 里。

现在 `pr-check.yml` 有一个 `secret-scan` job 跑 `gitleaks detect` 全历史。

allowlist 的粒度也随之改变：原来是**路径**正则（`app/google-services.json`、`logkit/keys/debug-private-key.pem`、`app/proguard-rules.pro`），含义是"这个位置下的任何内容都不检查"。把一份真 service-account JSON 存成 `google-services.json`、或把生产私钥覆盖进那个 throwaway 文件，都扫不到。现在每条都 `^…$` 锚定到单个文件的**已知内容**，并关掉了误报率最高的 `generic-api-key` 规则（它命中的是形参名、`Sec-WebSocket-Key:` header、markdown 表格）。关掉它不降低真实覆盖：PEM 私钥由 `private-key` 规则命中。

### 3. "只增不减"要对 base 分支校验

`:<module>:apiCheck` 把当前 API 与**PR 自己树里**的快照比对。于是"改签名 + 同一个 commit 里 `apiDump`"全绿——恰好是它存在的意义所对应的那种情况。

新增 `api-snapshot-guard` job：对 `*/api/*.api` 与 base 分支做 diff，出现删除行就拒绝，除非 PR 带 `api-change` 标签（有意破坏需要被 review，静默破坏不行）。

### 4. 凭据的落点与生命周期

- `keystore.properties` / `release.keystore` / `*.jks` / `*.keystore` 之前**完全不在 `.gitignore` 里**，而 `release.yml`、`Signing.kt`、`bootstrap.sh` 的 `git add -A` 三者都指向仓库根。
- GitHub Actions 全部显式 `permissions:`（顶层 `contents: read`，只有真正 push/上传的 job 给 write）。之前 `pull_request` 对同仓库分支给的是仓库默认 token，而 PR 会跑任意 Gradle。
- `renovate.json` 打开 `pinDigests`，第三方 action 钉 SHA。

### 5. 隐私开关必须真的关掉东西

`UserSettings.telemetryEnabled`（UI 文案 "Share diagnostics"）写进 DataStore 后**没有任何后端读它**，`FirebaseTelemetry`/`LogKitTelemetry` 的 `isEnabled` 都硬编码 `true`。一个能关、关了没用、界面还显示"已取消勾选"的开关，比没有开关更糟。

## 明确**不**做的（附理由）

| 项 | 为什么不 |
|---|---|
| 给 `:core-ui` + 5 个 `feature-*` 补 API 快照 | javap 看不见 Compose 稳定性契约；补一个 javap 快照只会得到半真半假的门禁，并且每次 Compose 升级都会被它挡住。真正要的是 metalava 这类 Compose-aware 检查器 |
| 给 `logkit` 的 API 快照加 Kotlin 可见性断言 | 有可行做法（`safemodekit` 用 `kotlin-reflect` 做了），但 `:logkit` 的规则是"不引入任何非 JDK/android 依赖"，连测试依赖也不进 AAR 才符合它的镜像发布路径。留作覆盖缺口并写明 |
| 更新配置的 Ed25519 验签 | 需要新增公开重载（`UpdateChecker(context, configUrl, publicKey)`）+ 配置 schema 变更，属独立立项。已先行落地的是不需要改 API 的那部分：APK 包名/签名/versionCode 三重比对、https-only、失败即删文件 |
| 日志文件头的认证 | 文件头只有无密钥 CRC32，帧 AAD 不覆盖 header。改成 HMAC 会改磁盘格式，需要两端 fixture 同步重生成。`logkit` 尚未发布，所以这条路是可行的，但要单独立项 |
| iOS 备份容器 `SBKI` ↔ Android `SBK1` 对齐 | 与本次审计无关的既有一致性债务，见 ADR 0017 |

## 后果

- 发布路径上多了两个**只在 CI 生效**的硬闸。本地/fork 的"clone 下来就能 `assembleRelease`"没有改变——这是 0008 的一条既有红线。
- 秘密扫描从"某台机器上可能装了的钩子"变成 required check。代价是 `generic-api-key` 那一类误报不再有人看，因此新增真实密钥类型时要靠 provider 规则或主动补规则，而不是靠通用规则兜底。
- API 的"只增不减"第一次对 base 分支生效。带真实破坏性变更的 PR 现在必须打 `api-change` 标签，多一步人工动作。
- `Flags` 的 gate 是可变属性，理论上可以在运行时被改。这是"不改构造器"的代价，已写进 KDoc（构造后、首次读取前设置一次）。
