# :im-hilt

## 这是什么 / 不是什么

`:core-im` 引擎的 **Hilt 装配**：提供 `ImStore`（默认 `InMemoryImStore`）、`ImSealer`（默认 `Ime1Sealer`）、
`ImLogger`（默认 `None`）、`ImClient`，以及登出用的 `ImSessionCoordinator`。

发布坐标 `com.github.sanatowhite.sdk:im-hilt:<version>`。依赖 `:core-im`、`:core-im-crypto`、`:core-net`（`ImError.toAppError()` 的返回类型）、`:core-common`。

**不是**：

- **不认识任何 transport。** 不在本模块 `@Binds` `SlackTransport`/`FeishuTransport`/`FirebaseTransport`——宿主一行 `@Binds` 自己选。否则每个用 `:im-hilt` 的 app 都会被拖上 OkHttp/Firebase。
- **不依赖 `:core-auth`。** 避免三向桥（§9.2）；`SessionScopedStore` 的绑定在 `:app` 里做。
- **不是持久化方案。** `InMemoryImStore` 冷启动即丢；生产请 `@Binds` 自己的 `LSK` 加密实现。

## 独立引入

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-im:1.0.0")
    implementation("com.github.sanatowhite.sdk:im-hilt:1.0.0")
    implementation("com.github.sanatowhite.sdk:im-transport-slack:1.0.0") // 宿主自选
}
```

## 宿主必须提供的东西（缺一个 Hilt 就编译失败）

```kotlin
@Module @InstallIn(SingletonComponent::class)
object AppImModule {
    // 1. transport：三行选一个
    @Provides @Singleton
    fun transport(config: SlackTransportConfig, credentials: SlackCredentialProvider): ImTransport =
        SlackTransport(config, credentials)

    // 2. 身份 + 通道
    @Provides @Singleton
    fun context(channel: ImChannel, deviceId: String): ImClientContext =
        ImClientContext.Builder(deviceId = deviceId, userId = "owner", channel = channel).build()

    // 3. 会话：握手结果缓存（ImHandshake 走 transport 的控制通道）
    @Provides @Singleton
    fun sessions(handshake: ImHandshake): ImSessionProvider =
        MutableImSessionProvider { forceRefresh -> handshake.establish(deviceId, previousDskId = 0) }

    // 4. 引擎作用域：应用级，绝不是 viewModelScope
    @Provides @Singleton @ImScope
    fun imScope(): CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
}
```

**替换本地存储**（生产）：

```kotlin
@Provides @Singleton
fun store(encrypted: LskEncryptedImStore): ImStore = encrypted   // 覆盖 ImModule 的默认绑定
```

## 登出 / 设备撤销（顺序不能改）

```kotlin
@Provides @IntoSet @Singleton
fun imSessionScopedStore(coordinator: ImSessionCoordinator): SessionScopedStore =
    SessionScopedStore { coordinator.drainAndClear() }
```

`drainAndClear()` 内部是 `epoch++ → transport.close() + cancelChildren → sessions.invalidate()（销毁 DSK/LSK）→ store.clear()`，
并且用 `Mutex` 串行化。**不要**在主线程上 `runBlocking { store.clear() }`，也不要在在途请求未取消时清库——那会把旧用户 A 的消息写进刚清空的库被用户 B 读到（§9.2）。

## AI 接入指南（可直接执行）

```bash
./gradlew :im-hilt:test :im-hilt:apiCheck
```

**不要做**：

1. 不要在 `:im-hilt` 里 `@Binds` 任何具体 transport。
2. 不要给 `:im-hilt` 加 `:core-auth` 依赖。
3. 不要把 `ImScope` 换成 `viewModelScope` 或 `Dispatchers.Main`。
4. 不要把 `ImLogger` 接到会打印正文/标题的实现上。

## 公开 API

| 类型 | 用途 |
|---|---|
| `ImModule` | `ImStore`/`ImSealer`/`ImLogger`/`ImClient`/`ImSessionCoordinator` 的 `@Provides` |
| `ImScope` | 引擎作用域的 qualifier（宿主 `@Provides`） |
| `ImError.toAppError()` | 单向桥到 `:core-net` 的 `AppError`（反向禁止） |

## 已知限制 / 不要做的事

- **默认 store 不持久化**：冷启动后靠 transport 重新拉历史。
- **没有 `:core-auth` 桥**：账号切换时 `SessionScopedStore` 的注册要宿主自己做。
- **没有 transport 的 Hilt 伴生**：`SlackTransport`/`FeishuTransport`/`FirebaseTransport` 的构造参数（凭据、配置）本来就只能宿主给。
