# :core-im

## 这是什么 / 不是什么

**与具体 IM 平台无关的客户端契约 + 引擎**：会话/消息模型、`ImTransport` / `ImStore` / `ImSealer` / `ImSessionProvider` 四个接缝、outbox（乐观发送 + `clientMessageId` 幂等重试）、inbox 去重、`syncSeq` 缺口水位、能力矩阵、错误层级。

发布坐标 `com.github.sanatowhite.sdk:core-im:<version>`。依赖 `:core-common`（`AppResult`/`Flow`）和 `:core-im-crypto`（默认 `IME1` 实现）。
**不认识任何 transport**（Slack/Feishu/Firebase/Relay 都在 `:im-transport-*`），也不认识 Slack/飞书的任何概念。

**不是**：

- **不带网络能力。** 只引 `:core-im` 不会有任何 I/O——你必须再加一个 `:im-transport-*`。
- **不是持久化实现。** v1 自带 `InMemoryImStore`（进程内、重启即丢）。生产要用宿主的 `LSK` 加密实现（见 `ImStore` KDoc）。
- **不是 E2EE。** 服务端是解密端点（L2）。
- **不做群聊/多设备/线程/已读回执。** v1 单用户、单设备、1:1、文本（§0.3）。

## 独立引入

```kotlin
dependencies {
    // 最小集合：引擎 + 加密带 + 一个 transport
    implementation("com.github.sanatowhite.sdk:core-im:1.0.0")
    implementation("com.github.sanatowhite.sdk:im-transport-slack:1.0.0") // 或 im-transport-firebase
    // Hilt 装配（可选，手写组合根也行）
    implementation("com.github.sanatowhite.sdk:im-hilt:1.0.0")
}
```

## 最小可用接入（可直接照抄）

```kotlin
val context = ImClientContext.Builder(
    deviceId = deviceId,
    userId = "owner",
    channel = ImChannel.Builder("ch_slack_main", "slack", ImCapabilities.slackTransport())
        .setHealth(ImChannelHealth.Ok)
        .build(),
).build()

val store = InMemoryImStore()                       // 生产换成 LSK 加密实现
val sealer = Ime1Sealer()
val transport = SlackTransport(slackConfig, credentialProvider)

// 握手只做一次：register（带 enrollment code）或 establish（冷启动）
val handshake = ImHandshake(controlChannel, deviceKeyStore, ImServerTrust.pinned(SIK_KEY_ID, SIK_PUBLIC_KEY))
val sessions = MutableImSessionProvider { forceRefresh ->
    handshake.establish(deviceId, previousDskId = /* 上一次的 dskId */ 0)
}

val client = DefaultImClient(
    context = context,
    transport = transport,
    store = store,
    sealer = sealer,
    sessions = sessions,
    scope = appScope,                               // 应用级，不是 viewModelScope
)

client.connect()

client.send(
    ImDraft.Builder(
        clientMessageId = ImIds.clientMessageId(),
        conversationId = "slack:T024BE91L:C024BE92M",
        content = ImContent.Text("hello"),
        sentAtMillis = System.currentTimeMillis(),
    ).build(),
)
```

`send()` 返回 `Success` 只代表**进了本地 outbox**。真正的投递状态通过 `store`/`events` 回来——UI 不要把它画成"已送达"。

## 四个接缝（扩展点）

| 接缝 | 谁实现 | 什么时候换 |
|---|---|---|
| `ImTransport` | `:im-transport-slack` / `:im-transport-feishu` / `:im-transport-firebase` / 以后的 relay | 换承载不改上层 |
| `ImStore` | `InMemoryImStore`（v1）/ 宿主的 `LSK` 加密库 | 要离线可读时 |
| `ImSealer` | `Ime1Sealer`（默认） | 基本不要换；`IME1` 是跨端格式契约 |
| `ImSessionProvider` | `MutableImSessionProvider` + `ImHandshake` | 接账号体系时（用 `:core-auth` 的 uid 替换 `owner`） |

## 三条最容易踩的语义

1. **`seq` 只用于同步/去重，不用于显示排序。** Slack 历史回填会晚到，显示用 `sentAtMillis`。
2. **只 ack 连续水位。** 收到 `syncSeq=12` 而 `11` 缺失时，消息会落库但**不 ack 12**——ack 过去会让服务端 GC 掉 11（§4.5）。
3. **`clientMessageId` 重试时绝不重新生成。** 这是重复消息的唯一常见来源；`retry()` 复用原 id。

## 能力矩阵与校验

`ImCapabilities` 是公开模型（普通 `class` + Builder），v1 有三个工厂：`slackTransport()`（≤3,500 字符、无附件、无已读）、`feishuBot()`（≤30,000 字符、无附件、无已读）
和 `firebaseRtdb()`。`ImClient.send()` 会在入队前用 `maxTextLength` / `supportsAttachments` 拦截，返回
`ImError.ContentTooLarge` / `ImError.UnsupportedContent`。**不要**在 UI 里再写一遍 vendor 上限。

## AI 接入指南（可直接执行）

```bash
./gradlew :core-im:test        # outbox / 去重 / 缺口 / 能力校验
./gradlew :core-im:apiCheck    # 公开 API 只增不减
```

**不要做**：

1. 不要在 `:core-im` 里 import `com.google.firebase.*` / `okhttp3.*` / `io.sanato.appkit.core.im.transport.*`。
   `verifyModuleGraph` 会红，而且会让"换 transport 不改上层"失效。
2. 不要给公开模型加构造参数（`ImMessage`/`ImConversation`/`ImCapabilities`/`ImDraft`/`ImEnvelope` 都是有 `Builder` 的普通 `class`）。
   加字段只加属性 + Builder setter。
3. 不要把 `ImError` 的子类塞进 `AppError`。`AppError` 在 `:core-net`，桥接只有 `:im-hilt` 里的 `ImError.toAppError()` 一个方向。
4. 不要在主线程上跑 `drainAndClear()` 或在在途请求没取消时清库——那会把旧用户的消息写进新用户的库（§9.2）。
5. 不要把 `DSK` 持久化到任何地方。

## 公开 API

| 类型 | 用途 |
|---|---|
| `ImClient` | `connect/send/retry/history/markRead/update/delete/resync/close` + 三个 `Flow` |
| `DefaultImClient` | 唯一实现（可换 `ImStore`/`ImSealer`/`ImTransport`） |
| `ImTransport` | `state` / `incoming` / `send` / `ack` / `connect` / `close` |
| `ImTransportState` / `ImConnectionState` | 连接状态机 |
| `ImEnvelope` + `ImEnvelopeCodec` | 外层路由 JSON（所有 transport 共用同一个序列化器） |
| `ImStore` / `InMemoryImStore` | 本地持久化接缝 |
| `ImSealer` / `Ime1Sealer` | 封/解接缝与默认实现 |
| `ImSession` / `ImSessionProvider` / `MutableImSessionProvider` | 会话与握手结果 |
| `ImHandshake` / `ImServerTrust` / `ImControlChannel` / `ImControlFrame` / `ImControlCodec` | 无 App Auth 的异步注册/握手 |
| `ImSessionCoordinator` | 登出/撤销的串行清理（epoch → close → zeroize → clear） |
| `ImMessage` / `ImDraft` / `ImConversation` / `ImCapabilities` / `ImSender` / `ImContent` | 模型 |
| `ImError` | 错误层级（`retryable` + `codeName`） |
| `ImEvent` | 瞬态事件（typing / channel_status / gap / warning） |
| `ImIds` | ULID（字典序 = 时间序） |
| `ImLogger` | 诊断接缝，默认 `None`；**不许带正文** |

## 已知限制 / 不要做的事

- **v1 没有本地持久化**：`InMemoryImStore` 冷启动后从承载层重新拉取（Slack 用 `oldest=lastTs`，Firebase 用 `startAt`）。离线体验差是已知代价。
- **`setTyping()` 是 no-op**：SPI 里没有 typing 帧，v1 明确不做。
- **`history()` 读本地 store**：更早的历史由 transport 重连补拉，不是这里翻页。
- **不带附件**：`ImContent.Media` 能建模，但 v1 的 transport 都会拒绝（`supportsAttachments=false`）。
- **没有多设备 fan-out**：一个 `tenant/user` 一台 active 设备；新注册踢旧设备。
