# IM SDK — iOS 接入（现状：未实现，本文是契约与移植清单）

> **一句话**：iOS 目前**没有** `AppKitIM*` target，宿主无法在 iOS 上通过本 SDK 收发 IM。
> 本文说明为什么、缺什么、以及要做的时候必须遵守的契约。不要把它当成"已可用"来接。
>
> Android 接入见 [`im-usage-android.md`](im-usage-android.md)；服务端接入见
> [`im-usage-server.md`](im-usage-server.md)。

---

## 0. 现状表

| Android | iOS target（规划名） | 状态 |
|---|---|---|
| `:core-im-crypto` | `AppKitIMCrypto` | ❌ 未创建 |
| `:core-im` | `AppKitIM` | ❌ 未创建 |
| `:im-transport-feishu` | `AppKitIMTransportFeishu` | ❌ 未创建 |
| `:im-transport-slack` | `AppKitIMTransportSlack` | ❌ 未创建 |
| `:im-transport-firebase` | `AppKitIMTransportFirebase` | ❌ 未创建（只能 REST + SSE） |
| `:im-hilt` | 不需要 | iOS 没有 DI 框架，组合根在 `docs/examples/ios/` |

`Package.swift` 当前 `dependencies: []`（ADR 0017 的零三方依赖取向）。**Firebase iOS SDK 会破坏这一条**，
所以 `AppKitIMTransportFirebase` 必须走 **RTDB REST + SSE**，和 Android 的实现同一条路。

## 1. 为什么现在不补

1. **协议已冻结、但实现没有经过真实闭环。** `IME1`/`transcript` 的字节契约与 fixtures 都在
   （`core-im-crypto/fixtures/`），Android 端有 43+ 单测；iOS 如果现在照抄一遍，会得到"两个都还没跑过真
   服务端"的实现——一旦协议要修，两边一起返工。
2. **信任模型依赖 `:core-auth` 的配对结果（DIK）**，iOS 侧对应能力（`AppKitAuth`）也尚未落地。
3. **验收标准写不出来**：没有服务端 + 没有 Slack/飞书凭据时，iOS 只能到 fixtures 级别，和 Android 现状
   一样，不如先把 Android 的真实闭环打通。

## 2. 迁移时必须逐字节对齐的东西（normative）

做 iOS 时**不要重新发明**，直接读：

| 契约 | 位置 |
|---|---|
| `IME1` 容器布局（94B 头 + 密文 + tag） | `docs/im-sdk-architecture.md` §5.4–§5.5；实现参考 `Ime1Codec.kt` |
| `AAD` / `AAD_wrap` 的 `lp()` 编码 | 同上 §5.5；`Ime1Lp` 是唯一编码器 |
| 三种签名 transcript（**V2，含 `hostId`**） | §5.3、§5.3.1；`Ime1Transcript.kt`；fixtures `transcript-session-v2.json` / `transcript-request-v2.json` |
| HKDF / DSK 派生 | §5.3；fixtures `hkdf-dsk.json` |
| 控制帧 `im.control.v1` 的 9 个 op 与 `body` 字段 | §5.3.1；`ImControl.kt` |
| 外层信封 JSON 与 `payload_mac` | `docs/im-server-interaction.md` §3 |
| 各承载路径/限流/幂等钩子 | §7.3（Slack）、§7.5（飞书）、§7.6（Firebase） |

**跨端测试的唯一证明**：iOS 的测试必须读 `core-im-crypto/fixtures/*.json` 的**同一份文件**，并断言
`sealed_hex` / `transcript_hex` 字节一致。改写出逻辑而不重生成 fixtures，Android 的测试会红——这是机制。

## 3. 移植清单（按顺序做，每步带验收）

### 3.1 `AppKitIMCrypto`（Tier 0，零依赖）

- `IME1` seal/open/parseHeader；`lp`；HKDF-SHA256；P-256 签名/验签/ECDH。
- iOS 最低 27，**没有 API 24–30 的 RSA 回退**：`keyAgreement` 永远可用，`rsaWrapPublicKey` 返回 `null`。
- 私钥放 `SecureEnclave.P256.KeyAgreement` / `SecureEnclave.P256.Signing`；`SecKey` 不进公开签名。
- 验收：fixtures 全绿；`IME1` 头布局、截断/篡改/未知算法与 Android 行为一致。

### 3.2 `AppKitIM`（Tier 1）

- 模型对齐 `ImMessage`/`ImConversation`/`ImDraft`/`ImCapabilities`/`ImError`（`class` + Builder 不是
  Kotlin 专属：Swift 用 `struct` + `init` 也可以，但**字段语义**必须一致）。
- 四个接缝：`ImTransport`、`ImStore`、`ImSealer`、`ImSessionProvider` → Swift `protocol`。
- `ImHandshake` 只实现一份（在 `AppKitIM`），`hostId` 从 pin 住的 SIK 公钥算，不新增配置项。
- `DefaultImClient` 的语义必须照抄：串行 outbox、`clientMessageId` 幂等、只 ack 连续 `syncSeq`、
  `events` 只发瞬态信号。
- 验收：与 Android 相同的状态机单测；V2 transcript 与 fixtures 一致。

### 3.3 承载（Tier 3）

- **飞书 / Slack**：`URLSession` + 轮询；接口模型直接照 Android 的 `FeishuApi`/`SlackApi`。
  - 游标：飞书 `start_time` 秒级（含边界）+ `message_id` 去重；Slack `ts` 字符串比较（不要转 `Double`）。
  - 幂等：飞书 `uuid`；Slack 只能 metadata + 历史回查。
- **Firebase**：只做 RTDB **REST + SSE**（`URLSession` + `URLSessionDataDelegate` 流式），零 Firebase SDK。
- 验收：MockURLProtocol / 本地 SSE 桩，断言分页、429、重连与"不按 bot 过滤"。

### 3.4 组合根

- 在 `docs/examples/ios/` 里给一个宿主装配示例（协议 + 手动注入），不要引入 DI 框架。
- 每个新 target 必须带 `<module>/ios/README.md`，否则 `tools/check-module-graph.swift` 红。

## 4. 现在能做 / 不能做

- ✅ 可以：先在 Android 与服务端把**真实闭环**跑通；把 iOS 需要的字节契约以 fixtures 形式锁死。
- ✅ 可以：让 iOS 端先做 UI / 本地草稿层（不接 transport），等 `AppKitIMCrypto` 落地再接。
- ❌ 不可以：声称 iOS 已支持；把 Firebase iOS SDK 加进 `Package.swift`；改 fixtures 而不跑 Android 的
  fixtures 测试。

## 5. 什么时候补

建议顺序（与 §0.4 的实现状态一致）：

1. Android 真实 Slack/飞书闭环跑通（需要 workspace / 自建应用凭据 + 最小 gateway）。
2. 补 `:feature-im` 页面并完成 demo 能力矩阵。
3. 再起 `AppKitIMCrypto` → `AppKitIM` → 一条 transport，按 §3 的验收逐步推进。

在此之前，iOS 侧唯一承诺的东西是：**契约不变，fixtures 是唯一权威**。
