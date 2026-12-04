# :im-transport-slack

## 这是什么 / 不是什么

把 **Slack 官方 app 当纯管道**：自建 app 与我们的服务器用同一个人私有 workspace 的 `xoxb-`，在专用频道里交换
`IME1` **密文**；app 侧 `chat.postMessage` 上行、`conversations.history` 轮询下行，另有一个专用控制频道做
enrollment / DSK 握手。Slack 只看到 base64。

发布坐标 `com.github.sanatowhite.sdk:im-transport-slack:<version>`。依赖 `:core-im`（api）与 `:core-net`（implementation，OkHttp）。

**不是**：

- **不是 Slack 官方 app 用户参与。** Slack 官方客户端进这个频道只会看到 base64；让真人参与是 Phase 4 的桥接（§3.5），v1 不做。
- **不是对外可分发的产品形态。** APK 里的 `xoxb-` 反编译即失守整个 workspace——只允许单人/内部自用。
- **不是实时。** 轮询下限 `pollIntervalMillis >= 1000`（默认 5000）；要毫秒级请用 `:im-transport-firebase`。
- **不是 Socket Mode。** 那需要 `xapp-`，只能放服务端；客户端永远只用 `conversations.history`。

## 独立引入

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-im:1.0.0")
    implementation("com.github.sanatowhite.sdk:im-transport-slack:1.0.0")
}
```

**不需要** `:core-net` 显式声明——它是 `implementation`，只在本模块内部用。公开构造器只接受
`SlackTransportConfig` / `SlackCredentialProvider` / `SlackApi`（自有类型），不出现 `OkHttpClient`/`Retrofit`（ADR 0009/0011）。

## 最小可用接入（可直接照抄）

```kotlin
// 1. 凭据：只在 debug/personal 变体里，从 local.properties 注入，绝不进 release
val credentials = StaticSlackCredentialProvider(
    SlackCredentials.BotToken(accessToken = buildConfigXoxb, teamId = "T024BE91L", botUserId = "B0..."),
)

// 2. 配置：消息频道与控制频道必须分开（控制帧是明文）
val config = SlackTransportConfig.Builder(
    messageChannelId = "C0MSG...",
    controlChannelId = "C0CTL...",
    selfDeviceId = deviceId,
).setPollIntervalMillis(5_000).build()

// 3. transport + 控制通道
val transport = SlackTransport(config, credentials)      // 内部构造 SlackWebApi
val control = SlackControlChannel(config, credentials)   // 测试可换成注入 SlackApi 的重载

// 4. 握手（首次带 enrollment code；之后 establish）
val handshake = ImHandshake(control, deviceKeyStore, ImServerTrust.pinned("sik_1", sikPublicKeySpki))
val session = handshake.register(deviceId, enrollmentCode = "K7QF-2M9X", platform = "android", appVersion = "1.0.0")
```

## Slack 侧一次性配置

1. 在 `api.slack.com/apps` 建 **internal app**，装进个人私有 workspace，拿 `xoxb-`。
2. Bot Token Scopes 只开需要的最小集：`chat:write`、`channels:history`（或 `groups:history`，私密频道）、`channels:read`、`team:read`。
3. 建两个频道：消息频道 `C0MSG...`、控制频道 `C0CTL...`，把 bot `/invite` 进去。
4. 服务端用 `conversations.history` 轮询（默认）或 Socket Mode（`xapp-`，opt-in）读同一个消息频道；控制频道同样读。

## 控制帧 `body` 字段（v1 契约，服务端必须一致）

外层固定为 `{"type":"im.control.v1","op":...,"deviceId":...,"targetDeviceId":...,"nonce":...,"ts":...,"body":{...},"sig":...}`，
`body` 是 `String -> String` 的扁平 map（二进制字段 base64，数字用十进制字符串）：

| op | 方向 | body keys | 签名覆盖 |
|---|---|---|---|
| `device.register` | app → server | `dikPub`, `rsaWrapPub`, `platform`, `appVersion`, `enrollmentCode` | `enroll` transcript（DIK 签） |
| `device.registered` | server → app | `uid`, `serverKeyId` | `deviceRegistered` transcript（SIK 签） |
| `session.request` | app → server | `serverKeyId`, `keyAgreement`, `clientEphPub` | `sessionRequest` transcript（DIK 签） |
| `session.response` | server → app | `sessionId`, `dskId`, `serverKeyId`, `keyAgreement`, `serverEphPub`/`wrappedMasterSecret`, `serverNonce`, `serverTimestamp`, `expiresAt` | `sessionResponse` transcript（SIK 签） |
| `session.expired` | server → app | `sessionId` | SIK 签 |
| `sync.pull` / `sync.page` | 双向 | `cid`, `beforeSeq`/`afterSyncSeq`/`limit` | DIK / SIK |

transcript 的字节规则见 `:core-im-crypto` 的 README（`lp()` + 固定前缀）。

## 消息频道的行为

- **上行**：`text = ImEnvelopeCodec.encode(envelope)`（compact JSON，`dir="c2s"`），并把
  `cmid`/`dir`/`did`/`to_did` 写进 Slack Message Metadata（`event_type="im_sdk_msg"`）。
  Slack Web API **忽略 `client_msg_id`**，metadata 是唯一的幂等钩子。
- **下行**：`conversations.history(oldest=lastTs, inclusive=false, include_all_metadata=true, limit=100)`，
  只 emit `dir=="s2c"` 且 `to_did` 是当前设备（或空）的信封；`from.did == self` 的自己的回声丢弃。
- **绝不按 `bot_id` 过滤**：app 与服务端共用同一个 bot，按 `bot_id` 过滤会让双方互聋。
- **编辑器缺口**：`oldest=lastTs` 是按消息**创建时间**过滤的，旧消息被编辑不会出现在增量轮询里。
  v1 明确只保证新消息；`resetCursor()` + 重新拉取是显式动作，Socket Mode 是 Phase 3 的正解。
- **3,500 字符上限**：超过直接 `ImError.ContentTooLarge`，不做拆条（拆条会切断 base64）。

## AI 接入指南（可直接执行）

```bash
./gradlew :im-transport-slack:test        # transport/control/ts/redaction
./gradlew :im-transport-slack:apiCheck
```

**不要做**：

1. 不要把 `xoxb-` 放进 release 构建、仓库、日志或 telemetry。`SlackCredentials.toString()` 已脱敏；别再新增打印。
2. 不要在 `text`/`blocks` 里放正文、作者名或附件名。
3. 不要把消息频道和控制频道配成同一个（`Builder` 会直接抛）。
4. 不要把 `pollIntervalMillis` 降到 1000 以下（Builder 拒绝）；生产用 5000 或更高。
5. 不要用 `bot_id` 过滤回环，也不要假设 `client_msg_id` 会生效。

## 公开 API

| 类型 | 用途 |
|---|---|
| `SlackTransport` | `ImTransport` 实现（发送 + 轮询接收） |
| `SlackTransportConfig` | 频道、`selfDeviceId`、轮询参数、文本上限（Builder） |
| `SlackControlChannel` | `ImControlChannel` 实现（控制频道 + nonce 关联） |
| `SlackApi` | 可注入的 Slack 调用接缝（`postMessage`/`history`/`authTest`） |
| `SlackMessage` / `SlackAuth` | 最小 Slack 模型（`ts` 保持 `String`） |
| `SlackCredentials` / `SlackCredentialProvider` / `StaticSlackCredentialProvider` | 凭据与刷新接缝（`toString` 脱敏） |

## 已知限制 / 不要做的事

- **轮询延迟 5–30 s**：`conversations.history` 对非 Marketplace 个人 App 限流极严，2 s 轮询会全 workspace 429。
- **免费版 90 天历史**：服务端必须自己持久化密文；app 的长期历史靠服务端或本地 `LSK` 加密库。
- **不支持编辑检测 / 反应 / 文件 / 线程**：v1 只有文本 + 顶层消息。
- **`ack()` 是 no-op**：轮询位置就是游标，没有额外的服务端水位。
