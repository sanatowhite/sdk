# :im-transport-feishu

## 这是什么 / 不是什么

把 **飞书（Lark）自建应用当纯管道**：app 与我们的服务器用同一个租户里的自建应用 bot，在专用会话里交换
`IME1` **密文**；app 侧 `POST /im/v1/messages` 上行、`GET /im/v1/messages` 轮询下行，另有一个专用控制会话
做 enrollment / DSK 握手。飞书只看到 base64。

发布坐标 `com.github.sanatowhite.sdk:im-transport-feishu:<version>`。依赖 `:core-im`（api）与 `:core-net`
（implementation，OkHttp）。

**不是**：

- **不是飞书官方客户端参与。** 飞书客户端进这个会话只会看到 base64；让真人参与是 Phase 4 的桥接（§3.5），v1 不做。
- **不是对外可分发的产品形态。** `app_secret` 打进 APK 反编译即失守整个租户的 bot——只允许单人/内部自用。
- **不是实时。** 轮询下限 `pollIntervalMillis >= 1000`（默认 5000）；要毫秒级请用 `:im-transport-firebase`。
- **不是事件订阅。** 长连接 / Webhook 需要公网入口或 `lark-oapi` 的 WS 客户端，只能放服务端；客户端永远只用
  历史消息轮询。

## 独立引入

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-im:1.0.0")
    implementation("com.github.sanatowhite.sdk:im-transport-feishu:1.0.0")
}
```

**不需要** `:core-net` 显式声明——它是 `implementation`，只在本模块内部用。公开构造器只接受
`FeishuTransportConfig` / `FeishuCredentialProvider` / `FeishuApi`（自有类型），不出现 `OkHttpClient`/`Retrofit`
（ADR 0009/0011）。

## 最小可用接入（可直接照抄）

```kotlin
// 1. 凭据：只在 debug/personal 变体里，从 local.properties 注入，绝不进 release
val credentials = StaticFeishuCredentialProvider(
    FeishuCredentials.TenantApp(appId = buildConfigFeishuAppId, appSecret = buildConfigFeishuSecret),
)
// 或者宿主自己换 token（2h TTL，没有 refresh token）：
// FeishuCredentials.AccessToken(accessToken = tenantAccessToken, expiresAtMillis = expiresAt)

// 2. 配置：消息会话与控制会话必须分开（控制帧是明文）
val config = FeishuTransportConfig.Builder(
    messageChatId = "oc_msg...",
    controlChatId = "oc_ctl...",
    selfDeviceId = deviceId,
).setPollIntervalMillis(5_000).build()

// 3. transport + 控制通道
val transport = FeishuTransport(config, credentials)      // 内部构造 FeishuOpenApi
val control = FeishuControlChannel(config, credentials)   // 测试可换成注入 FeishuApi 的重载

// 4. 握手（首次带 enrollment code；之后 establish）
val handshake = ImHandshake(control, deviceKeyStore, ImServerTrust.pinned("sik_1", sikPublicKeySpki))
val session = handshake.register(deviceId, enrollmentCode = "K7QF-2M9X", platform = "android", appVersion = "1.0.0")
```

## 飞书侧一次性配置

1. 在 [飞书开放平台](https://open.feishu.cn/app) 建 **自建应用**，拿 `app_id` / `app_secret`。
2. 开启 **机器人** 能力；权限只开最小集：`im:message:send_as_bot`（发消息）、`im:message:readonly`
   （读历史）、`im:message.group_msg`（群聊消息，私聊不需要）、`im:chat:readonly`（校验 `chat_id`）。
3. 发布应用版本，把可用范围收到自己一个人。
4. 建两个**群**（或与自己 bot 的单聊）：消息会话 `oc_msg…`、控制会话 `oc_ctl…`，把 bot 拉进群；
   `chat_id` 用 `GET /open-apis/im/v1/chats` 或开放平台调试台查。
5. 服务端用同一个 `app_id`/`app_secret` 换 `tenant_access_token` 读同一个消息会话；控制会话同样读。

> **为什么不是 `open_id`**：`chat_id` 是会话的稳定 id，两个群天然把「消息」和「控制」分开；`open_id` 是
> 用户维度、每个 app 不同，做成管道会让服务端和 app 的身份映射漂移。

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

transcript 的字节规则见 `:core-im-crypto` 的 README（`lp()` + 固定前缀）。控制帧走**独立会话**，
`text` 就是控制帧 JSON 本身（飞书消息没有 metadata 字段可挂）。

## 消息会话的行为

- **上行**：`text = ImEnvelopeCodec.encode(envelope)`（compact JSON，`dir="c2s"`），
  `POST /open-apis/im/v1/messages?receive_id_type=chat_id`，body
  `{"receive_id":"oc_…","msg_type":"text","content":"{\"text\":…}","uuid":"<clientMessageId>"}`。
  飞书的 `uuid` **真的**做幂等：1 小时内同一 `uuid` 只落一条，上限 50 字符（我们的 `cli_` + ULID = 30）。
- **下行**：`GET /open-apis/im/v1/messages?container_id_type=chat&container_id=oc_…&sort_type=ByCreateTimeAsc&start_time=<秒>&page_size=50`，
  跟 `page_token` 翻页；只 emit `dir=="s2c"` 且 `to_did` 是当前设备（或空）的信封；`from.did == self` 的自己的回声丢弃。
- **绝不按 `sender_type` 过滤**：app 与服务端共用同一个 bot，按 `sender_type == "app"` 过滤会让双方互聋。
- **`start_time` 是秒、且包含边界**：游标取最后一条 `create_time / 1000`，同一秒内的重复由 `message_id` 去重。
  编辑旧消息不会出现在增量轮询里——v1 明确只保证新消息；`resetCursor()` 是显式重拉动作。
- **30,000 字符上限**：超过直接 `ImError.ContentTooLarge`，不做拆条（拆条会切断 base64）。

## 与 Slack transport 的差异（别照抄 Slack 的假设）

| 维度 | Slack | 飞书 |
|---|---|---|
| 幂等 | `chat.postMessage` **忽略** `client_msg_id`，只能 metadata + 历史回查 | `uuid` 由服务端判重，1 小时窗口 |
| 控制帧载具 | 专用频道 + `metadata.event_type=im_sdk_control` | 专用会话，`text` 就是控制帧 JSON |
| 游标单位 | `ts`（秒.微秒字符串） | `start_time`（秒）+ `message_id` 去重 |
| 鉴权 | `xoxb-` 静态 bot token | `app_id`/`app_secret` 换 2h `tenant_access_token`，本模块缓存并提前 5 分钟刷新 |
| 单条上限 | 3,500 字符（安全口径 2,200 明文） | 30,000 字符（安全口径 20,000 明文） |

## AI 接入指南（可直接执行）

```bash
./gradlew :im-transport-feishu:test        # transport/control/token/错误映射
./gradlew :im-transport-feishu:apiCheck
```

**不要做**：

1. 不要把 `app_secret` 放进 release 构建、仓库、日志或 telemetry。`FeishuCredentials.toString()` 已脱敏。
2. 不要在 `text` 里放正文、作者名、附件名——管道里只有 `IME1` 密文与控制帧。
3. 不要把消息会话和控制会话配成同一个（`Builder` 会直接抛）。
4. 不要把 `pollIntervalMillis` 降到 1000 以下（Builder 拒绝）；生产用 5000 或更高。
5. 不要用 `sender_type`/`sender.id` 过滤回环，也不要假设编辑会触发增量轮询。
6. 不要用 `tenant_access_token` 之外的 token 类型（`app_access_token` 不能发消息；`user_access_token` 需要用户授权，v1 没有）。

## 公开 API

| 类型 | 用途 |
|---|---|
| `FeishuTransport` | `ImTransport` 实现（发送 + 轮询接收） |
| `FeishuTransportConfig` | 会话、`selfDeviceId`、轮询参数、文本上限（Builder） |
| `FeishuControlChannel` | `ImControlChannel` 实现（控制会话 + nonce 关联） |
| `FeishuApi` | 可注入的飞书调用接缝（`sendText`/`history`/`botInfo`） |
| `FeishuMessage` / `FeishuBot` | 最小飞书模型（`create_time` 毫秒、`start_time` 秒，互不混用） |
| `FeishuCredentials` / `FeishuCredentialProvider` / `StaticFeishuCredentialProvider` | 凭据与刷新接缝（`toString` 脱敏） |

## 已知限制 / 不要做的事

- **轮询延迟 5–30 s**：飞书 `im/v1/messages` 是「拉历史」，不是推送；实时请用 `:im-transport-firebase`。
- **应用可用范围**：bot 不在会话里 / 可用范围不含该用户会得到 `230002` / `230013`，本模块映射为 `ChannelUnavailable`。
- **token 只在内存**：进程重启后重新换一次（2h TTL，提前 5 分钟刷新）；不做磁盘缓存，避免把租户凭据落盘。
- **不支持编辑检测 / 反应 / 文件 / 线程**：v1 只有文本 + 顶层消息。
- **`ack()` 是 no-op**：轮询位置就是游标，没有额外的服务端水位。
- **中国大陆可用**：与 Slack/Firebase 不同，飞书在国内可直连；但 `.feishu.cn` 租户与海外 Lark 租户的域名不同
  （海外是 `open.larksuite.com`），v1 的 base URL 固定为 `open.feishu.cn`，海外租户需要派生一个实现。
