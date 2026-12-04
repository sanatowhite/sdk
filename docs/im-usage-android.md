# IM SDK — Android 接入（可直接照抄）

> 面向**宿主 App**。协议/字节格式是 normative，见
> [`im-sdk-architecture.md`](im-sdk-architecture.md)（§4 API、§5 加密、§7 承载）与
> [`im-server-interaction.md`](im-server-interaction.md)（服务端契约）；
> 本文只讲"怎么接到 app 里、按什么顺序调、哪些事不能做"。
>
> 每个模块自己的契约在 `<module>/android/README.md`。服务端接入见
> [`im-usage-server.md`](im-usage-server.md)；iOS 现状见 [`im-usage-ios.md`](im-usage-ios.md)。

---

## 0. 选型：三条承载，先选一条

| 承载 | 适用 | 需要什么 | 实时性 | 中国直连 |
|---|---|---|---|---|
| `:im-transport-slack` | 个人私有 workspace、原型 | `xoxb-` + 两个私有频道 | 5–30 s | 能访问 Slack 时 |
| `:im-transport-feishu` | 个人/内部、国内 | 自建应用 `app_id`/`app_secret` + 两个会话 | 5–30 s | ✅ |
| `:im-transport-firebase` | 海外、生产 | Firebase 项目 + RTDB Rules + 服务端 Admin SDK | 毫秒级 | ❌ 官方不支持 |
| `:im-transport-relay`（Phase 3） | 有自有域名/托管 | 自己的 HTTP + WSS | 毫秒级 | ✅ |

**宿主只 `@Binds` 一条**。换承载不改 `:core-im` / crypto / UI（ADR 0008 的分层）。
`xoxb-` 和 `app_secret` 打进 APK **只允许单人私有租户自用，严禁对外发版**——这是安全红线，不是建议。

## 1. 依赖

```kotlin
dependencies {
    implementation(platform("com.github.sanatowhite.sdk:sdk-bom:1.0.0"))

    implementation("com.github.sanatowhite.sdk:core-im")
    implementation("com.github.sanatowhite.sdk:im-hilt")            // 想用 Hilt 装配就加
    implementation("com.github.sanatowhite.sdk:im-transport-feishu") // 三选一（或 Slack/Firebase）
}
```

- `:core-im-crypto` 由 `:core-im` 以 `api` 传递，不需要显式声明。
- **不需要**声明 `:core-net` / OkHttp：transport 对它是 `implementation`，公开构造器只收自有类型。
- 发布 AAR 的字节码目标是 **Java 11**，消费方不需要 JDK 17；只有在本仓库内构建才要求 JDK 17（见根 `AGENTS.md`）。

## 2. 宿主必须提供的四样东西

| 东西 | 从哪来 | 说明 |
|---|---|---|
| `deviceId` | `:core-auth` 配对结果（ADR 0014） | 一次性 enrollment code 注册后由服务端分配，**不要**自己用设备指纹造 |
| `userId` | 同上 | 1:1 会话里就是"我" |
| `ImChannel` | 宿主配置 | `id`/`provider`/`ImCapabilities`，能力矩阵决定 UI 门控 |
| 凭据 | `local.properties` → debug/personal 变体 | 绝不进 release；见 §9 |

```kotlin
val channel =
    ImChannel
        .Builder(
            id = "ch_feishu_main",
            provider = "feishu",
            capabilities = ImCapabilities.feishuBot(),
        ).setDisplayName("IM")
        .build()

val clientContext =
    ImClientContext
        .Builder(deviceId = deviceId, userId = userId, channel = channel)
        .build()
```

## 3. 装配 A：不用 Hilt（最小可跑）

```kotlin
val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default) // IM 专用，绝不能是 viewModelScope

// 1) 凭据 + 配置 + transport（以飞书为例；Slack/Firebase 同名替换）
val credentials = StaticFeishuCredentialProvider(
    FeishuCredentials.TenantApp(appId = BuildConfig.FEISHU_APP_ID, appSecret = BuildConfig.FEISHU_SECRET),
)
val config = FeishuTransportConfig
    .Builder(messageChatId = "oc_msg...", controlChatId = "oc_ctl...", selfDeviceId = deviceId)
    .setPollIntervalMillis(5_000)
    .build()
val transport: ImTransport = FeishuTransport(config, credentials)
val control: ImControlChannel = FeishuControlChannel(config, credentials)

// 2) 设备身份：DIK 生产实现放 Keystore（见 §10）；这里先用心跳/测试实现打通链路
val deviceKeys: ImDeviceKeyStore = /* 你的 Keystore 实现 */ InMemoryImDeviceKeyStore.generate()

// 3) 握手 + 会话
val trust = ImServerTrust.pinned(serverKeyId = "sik_1", publicKeySpki = pinnedSikSpki)
val handshake = ImHandshake(control = control, keys = deviceKeys, trust = trust)
val sessions =
    MutableImSessionProvider(
        loader = { forceRefresh ->
            // 冷启动：establish；首次：register（见 §5）
            handshake.establish(deviceId = deviceId, previousDskId = 0, useRsaFallback = false)
        },
    )

// 4) 引擎
val store: ImStore = InMemoryImStore()          // 生产换成自己的加密持久化实现（§10）
val client =
    DefaultImClient(
        context = clientContext,
        transport = transport,
        store = store,
        sealer = Ime1Sealer(),
        sessions = sessions,
        scope = scope,
    )
val coordinator = ImSessionCoordinator(transport, store, sessions, scope)

// 5) 开始收消息
when (val result = client.connect()) {
    is AppResult.Success -> Unit
    is AppResult.Failure -> handle(result.error.asImError())
}
```

**一个容易踩的坑**：`send()` 返回 `Success` 只表示"进了本地 outbox"，**不是已送达**。送达状态看
`ImMessage.status`（`Sending → Sent → Delivered/Read`，或 `Failed`）。UI 不要把 `Success` 画成"已发送"。

## 4. 装配 B：Hilt（推荐）

```kotlin
@Module
@InstallIn(SingletonComponent::class)
object AppImModule {
    @Provides @Singleton @ImScope
    fun imScope(): CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    @Provides @Singleton
    fun transport(config: FeishuTransportConfig, credentials: FeishuCredentialProvider): ImTransport =
        FeishuTransport(config, credentials)          // 宿主一行选承载

    @Provides @Singleton
    fun control(config: FeishuTransportConfig, credentials: FeishuCredentialProvider): ImControlChannel =
        FeishuControlChannel(config, credentials)

    @Provides @Singleton
    fun clientContext(channel: ImChannel, deviceId: String): ImClientContext =
        ImClientContext.Builder(deviceId, userId, channel).build()

    @Provides @Singleton
    fun sessions(handshake: ImHandshake, deviceId: String): ImSessionProvider =
        MutableImSessionProvider { _ -> handshake.establish(deviceId, previousDskId = 0) }
}
```

`:im-hilt` 提供 `ImStore` / `ImSealer` / `ImLogger` / `ImClient` / `ImSessionCoordinator` 的默认绑定；
它**刻意不认识任何 transport、不依赖 `:core-auth`**。细节见 [`im-hilt/android/README.md`](../im-hilt/android/README.md)。

**登出/换账号必须按顺序清**，否则旧用户 A 的在途消息会写进刚清空的库被用户 B 读到：

```kotlin
@Provides @IntoSet @Singleton
fun imSessionScopedStore(coordinator: ImSessionCoordinator): SessionScopedStore =
    SessionScopedStore { coordinator.drainAndClear() }
```

`drainAndClear()` = `epoch++ → transport.close() + cancelChildren → sessions.invalidate()（销毁 DSK/LSK）→ store.clear()`，
内部 `Mutex` 串行。**不要在 main 上 `runBlocking { store.clear() }`。**

## 5. 首次注册与冷启动握手

```kotlin
// 首次：一次性 enrollment code（从 :core-auth 的配对流程拿，不落盘）
val session = handshake.register(
    deviceId = deviceId,
    enrollmentCode = enrollmentCode,
    platform = "android",
    appVersion = BuildConfig.VERSION_NAME,
)
```

- 成功返回 `ImSession`，同时完成 enrollment + 握手。
- 之后每次冷启动 / token 刷新 / 24h 过期走 `establish(...)`；`MutableImSessionProvider` 负责单飞与旧
  `dskId` 的 10 分钟宽限（离线在途消息还能解）。
- **Android API 24–30** 的 Keystore 不支持 ECDH：`keyAgreement` 返回 `null`，需要
  `establish(deviceId, previousDskId, useRsaFallback = true)`；服务端只在该模式下返回
  `wrappedMasterSecret`。不要在 ECDH 失败时静默降级——`ImHandshake` 会拒绝算法不一致的响应。
- `hostId` 由 `ImServerTrust` 从 pin 住的 SIK 公钥算出并校验；跨主机签名会被拒。

## 6. 收发消息

```kotlin
// 会话列表：store-backed Flow，不按次打网络
client.conversations(ImConversationQuery.default()).collect { list -> render(list) }

// 消息流
client.messages("feishu:oc_msg...", limit = 50).collect { messages -> render(messages) }

// 发送：clientMessageId 由 ImIds.clientMessageId() 生成；重试必须复用同一个
val draft = ImDraft
    .Builder(
        clientMessageId = ImIds.clientMessageId(),
        conversationId = conversationId,
        content = ImContent.Text("hello"),
        sentAtMillis = System.currentTimeMillis(),
    ).build()
client.send(draft)

// 失败重试（同一个 cmid；不要新生成）
client.retry(draft.clientMessageId)

// 已读 / 输入中
client.markRead(conversationId, upToSeq = message.seq)
client.setTyping(conversationId, typing = true)

// 编辑 / 撤回（先看能力矩阵）
client.update(messageId, ImContent.Text("fixed"))
client.delete(messageId)

// 向前翻页
val page = client.history(conversationId, before = ImCursor.of(lastSeq.toString()), limit = 50)
```

事件 `client.events` 只发**瞬态信号**（`MessageReceived`/`MessageUpdated`/`MessageDeleted`/`Typing`/
`ChannelStatus`/`GapDetected`/`Warning`），正文永远走 store 的 Flow。慢 UI 不会丢消息。

## 7. 能力矩阵：不要硬编码

```kotlin
val caps = client.channels.value.first().capabilities
if (caps.supportsEdit) showEdit()
if (caps.supportsReadReceipts) showRead()
if (!caps.supportsMentions) hideMentionPicker()
textField.maxLength = caps.maxTextLength
```

三个内置工厂：`ImCapabilities.slackTransport()`（2,200 明文）、`feishuBot()`（20,000）、
`firebaseRtdb()`（45,000）。服务端 `GET /v1/config` 是运行时权威；工厂只是启动默认值。

## 8. 错误处理

```kotlin
when (val e = error.asImError()) {
    is ImError.NotAuthenticated -> reEnroll()
    is ImError.DeviceRevoked -> coordinator.drainAndClear()
    is ImError.SessionExpired -> sessions.invalidate(); client.resync()
    is ImError.RateLimited -> delay(e.retryAfterMillis); retry()
    is ImError.ChannelUnavailable -> showChannelBroken(e.channelId, e.reason)
    is ImError.ContentTooLarge -> trimTo(e.maxBytes)
    is ImError.Conflict -> resolveByServerId(e.serverMessageId)
    is ImError.Network, is ImError.Unknown -> retryWithBackoff()
    else -> report(e.codeName)
}
```

`ImError` 是独立层级，不往 `:core-net` 的 `AppError` 里塞子类；需要统一时用单向桥
`ImError.toAppError()`（在 `:im-hilt`）。

## 9. 连接状态与重连

```kotlin
client.connection.collect { state ->
    when (state) {
        is ImConnectionState.Connecting -> showSpinner()
        is ImConnectionState.Connected -> showOnline()
        is ImConnectionState.Reconnecting -> showReconnecting(state.attempt, state.delayMillis)
        is ImConnectionState.Failed -> showOffline(state.error.codeName)
    }
}
```

- transport 自带指数退避 + 抖动；宿主不要自己再起一套轮询。
- `resync()` 会丢游标重拉，只用于"用户点了重新同步"或 `SessionExpired` 恢复，不要在每次前台切换时调用。
- 承载的 `incoming` 已经过滤 `dir`/`to_did`/自身回声；宿主不需要再按 `bot_id` 过滤（也不允许）。

## 10. 生产化清单（上线前逐条勾）

1. **DIK 进 Keystore**：实现 `ImDeviceKeyStore`（`AndroidKeyStore` + `secp256r1` 不可导出私钥；API 24–30
   额外生成 RSA-2048-OAEP 包裹密钥）。`InMemoryImDeviceKeyStore` 只用于测试/打通链路。
2. **store 持久化 + 加密**：`ImStore` 生产实现用 Keystore `LSK` 包裹本地库；默认 `InMemoryImStore`
   冷启动清空（会重拉，但离线体验差）。
3. **凭据只在 debug/personal 变体**：`xoxb-` / `app_secret` 经 `local.properties` 注入；release 构建
   必须没有非空值（`verifyRecipientKeyRotation` 是同源闸门）。
4. **日志/telemetry 不放正文**：只放 id/长度/错误码/算法 id；`ImLogger` 已按这个契约设计。
5. **登出顺序**：`SessionScopedStore { coordinator.drainAndClear() }`，不要只清 UI 状态。
6. **能力门控**：用 `ImCapabilities`，不要 `if (provider == "slack")`。
7. **单设备**：v1 新注册踢旧设备；不要同时开两个设备走同一账号。

## 11. 已知限制（v1）

- 只有**文本**路线（`Text`/`Markdown`；媒体/文件/卡片在能力矩阵里是 false，发送会被拒）。
- **无本地持久化**（默认实现）：冷启动从承载重拉；`LSK` 加密库是 Phase 3。
- **无群聊/多设备 fan-out/线程/反应/已读回执**（Slack/飞书轮询都没有可靠已读）。
- Slack transport 不检测**编辑**（按创建时间轮询）；飞书同理。编辑/撤回事件的端到端闭环是 Phase 3。
- 服务端参考实现不在本仓库；真实网络闭环需要先按
  [`im-usage-server.md`](im-usage-server.md) 起一个 gateway。

## 12. 验收口径

```bash
# SDK 自身
./gradlew testDebugUnitTest apiCheckAll verifySdkModuleList \
  verifySdkBomConstraints verifyModuleGraph spotlessCheck
# 期望：BUILD SUCCESSFUL，93 个 IM 单测全绿（crypto 28 / engine 24 / slack 13 / feishu 15 / firebase 13）

# 消费方坐标（真实发布前必跑）
JITPACK=true ./gradlew publishSdkToMavenLocal -Pversion=probe
(cd checks/consumer-smoke && ./gradlew :app:assembleDebug -PsmokeVersion=probe)
# 期望：BUILD SUCCESSFUL
```

## 13. 故障排查

| 现象 | 先查 |
|---|---|
| `send()` 一直 `Sending` | 服务端是否真的在轮询承载频道；`ChannelStatus`/`GapDetected` 事件 |
| 收到 `CONTROL_TIMEOUT` | 控制频道/会话是否配反；服务端是否读**控制**频道；轮询间隔是否低于下限 |
| `device.registered signature invalid` | 服务端与 SDK 的 transcript 版本是否一致（V2 已绑 `hostId`）；`hostId` 是否由 pin 的 SIK 算出 |
| `session.response signature invalid` | 同上；另外确认服务端签名覆盖了 `expiresAt`/`dskId`/`keyAgreement` |
| 冷启动后消息没了 | 用的是默认 `InMemoryImStore`；换成持久化实现 |
| Slack 429 整天 | `pollIntervalMillis` 低于 5000；或同一 bot 并发轮询多个入口 |
| 飞书 `feishu_230002` | bot 不在会话里；检查 `chat_id` 与可用范围 |
