# :core-flags

## 这是什么 / 不是什么

远程配置 / 特性开关的**分层取值**抽象：宿主声明 `Flag<T>`（id + 默认值 + 类型 + 说明），`Flags` 按
**本地覆盖 > 远端快照 > 落盘快照 > 默认值** 四层解析出值，并把"某一层的值用不了"如实记录下来。

发布坐标 `com.github.sanatowhite.sdk:core-flags:<version>`。唯一内部依赖是 `:core-common`
（`AppResult`）——**不依赖 `:core-files`、`:core-net` 或任何三方 SDK**。

**不是**：

- **不是 A/B 分桶 / 实验平台。** 没有 hash 分桶、没有曝光上报、没有按用户/设备分流。那是
  GrowthBook / Firebase A/B 自己的事，本模块只回答"这个 key 现在是什么值"。
- **不是规则引擎。** 不做 JSON 条件表达式解析（`if country == "JP" then ...` 这类）。远端算好
  结果再来。
- **不带任何存储。** 落盘由宿主的 `FlagCache` 负责，本模块不知道格式（JSON / Proto / 明文）。
- **不带任何远端 SDK。** `FlagSource` 由宿主实现，Firebase Remote Config 的示例见下文
  （只是文档，不是依赖）。
- **不是全局单例。** `Flags` 是普通对象，谁构造谁持有，没有 `object Flags`、没有静态可变 map。
- **不保证 `observe()` 做过类型校验。** 类型只存在于 `Flag<T>` 上，只有 `get(flag)` 能判断
  "这层的值类型不对"，详见下文。

## 一行接入

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-flags:1.0.0")
}
```

## 最小可用接入（可直接照抄）

```kotlin
// 1. 声明：flag 是宿主的 val，不是注册表里的一条记录
object AppFlags {
    val onboardingTips = BoolFlag("onboarding_tips", defaultValue = true, description = "首启引导提示")
    val syncMaxRetries = IntFlag("sync_max_retries", defaultValue = 3)
    val theme = EnumFlag("theme", defaultValue = Theme.System) // 线上编码为 "System"/"Light"/"Dark"

    /** 需要批量读（比如远端 fetch 时按类型取值）时，自己列一份清单。 */
    val all: List<Flag<*>> = listOf(onboardingTips, syncMaxRetries, theme)
}

// 2. 组装：三个参数都有默认值，最小只要一个 FlagSource
val flags = Flags(
    source = RemoteConfigFlagSource(AppFlags.all), // 宿主实现，见下文
    cache = FileStoreFlagCache(fileStore),         // 宿主实现，可选（默认 NoFlagCache）
    config = FlagsConfig(minimumRefreshIntervalMillis = 15 * 60_000),
)

// 3. 驱动：冷启动一次，之后每次回前台一次
appScope.launch { flags.refreshIfStale() }

// 4. 读取：同步、不阻塞、永不抛
if (flags.get(AppFlags.onboardingTips)) {
    showTips()
}
```

## 优先级与"用不了"的语义

| 层 | 来源 | 什么时候是第一优先 | 用不了时 |
|---|---|---|---|
| `LocalOverride` | `setLocalOverride`（**仅 debug**） | `FlagsConfig.debugOverridesEnabled = true` 且该 id 有覆盖 | 落到下一层，记 `WrongType` / `UnknownEnumValue` |
| `Remote` | `FlagSource.fetch()` | 上一次 `refresh()` 成功 | 同上 |
| `Cache` | `FlagCache.read()` | 上次 refresh 开始时从磁盘读到的那份快照 | 同上 |
| `Defaults` | `Flag.defaultValue` | 永远兜底 | —— 不会再往下掉，也不会抛 |

三条硬规则：

1. **不隐式转换。** 远端给 `"1"`（字符串）而 flag 是 `IntFlag`，得到的是下一层的值或默认值，
   **不是** 1。
2. **不抛。** 远端抛异常、枚举名不认识、值类型不对、磁盘坏了——`get()` 永远返回一个 `T`。
3. **不静默。** 每次"某一层被跳过"都进 `flags.diagnostics`（每个 `(flag, layer)` 至多一条，
   该层重新能解码时自动消失）。debug 屏把它渲染出来，就等于"远程配置错在哪"一目了然。

```kotlin
flags.diagnostics.collect { list ->
    list.forEach { DebugLog.warn("flag", "${it.flagId} (${it.layer}): ${it.reason} ${it.rawValue}") }
}
```

## 公开 API

- `FlagValue` — sealed：`Bool(value)` / `Int(value)` / `String(value)`。线上能表达的全集，仅此三种。
- `Flag<T>` — sealed 抽象类，`id` / `defaultValue` / `description`；四个公开子类：
  `BoolFlag`、`IntFlag`、`StringFlag`、`EnumFlag<E : Enum<E>>`（线上编码为常量名，**服务端给了
  本 build 不认识的常量名 → 用默认值**，不崩、不抛）。
- `FlagSource` — `fun interface`，`suspend fun fetch(): AppResult<Map<String, FlagValue>>`。远端那一半。
- `FlagCache` — `read()` / `write()` 两个 suspend 函数。落盘那一半。
- `NoFlagCache` — 不落盘的默认实现（每次重启从默认值开始）。`InMemoryFlagCache` — 纯内存实现，
  测试和"还没选好存储"时用。
- `FlagsConfig(debugOverridesEnabled = false, minimumRefreshIntervalMillis = 0)`。
- `Flags` — `get(flag)` / `observe()` / `refresh()` / `refreshIfStale()` / `setLocalOverride()` /
  `clearLocalOverride()` / `clearAllLocalOverrides()` / `describeOverrides()` / `diagnostics`。
- `RefreshOutcome(updated, layer, fetchedAtMillis)` + `Layer { LocalOverride, Remote, Cache, Defaults }`。
- `FlagDiagnostic(flagId, layer, reason, rawValue)` + `FlagDiagnosticReason { WrongType, UnknownEnumValue }`。
- `FlagsError { NoSource, LocalOverridesDisabled }` — 本模块自己产生的两个失败；`FlagSource` 抛/返回的
  错误**原样**透出，不包一层（宿主能直接 `is IOException`）。

### `refresh()` / `refreshIfStale()` 的契约

- 成功：远端快照成为 Remote 层、写进 `FlagCache`、`updated = true`，`layer` 是"现在整体由哪层供值"
  （空快照就是 `Defaults`）。
- 失败（含 `FlagSource` **抛异常**）：`AppResult.Failure`，**已有值一个都不变**，磁盘不会被重写。
- `refreshIfStale()`：距上次成功 fetch 不足 `minimumRefreshIntervalMillis` 时直接返回
  `updated = false`（不发请求）；时钟往回跳（NTP 校准、用户改时间）不会被当成"永远新鲜"卡死。
- 并发 `refresh()` 是单飞的（内部 `Mutex`）：同一个 `Flags` 上并发调用不会互相写出半张表。
- `FlagSource` 传多个时按顺序取**第一个成功**的（"远端 → 内置文件"这种链路），不是合并。
- 写磁盘失败不会让 refresh 失败：值已经在内存里了，坏的只是下次启动。

### `observe()` 为什么不做类型校验

类型只写在 `Flag<T>` 上，`Flags` 只有在 `get(flag)` 被调用时才知道"`onboarding_tips` 是布尔"。
所以 `observe(): StateFlow<Map<String, FlagValue>>` 给的是**各层合并后的原始值**（同 key 上层覆盖下层），
用途是"有东西变了，重算界面"；要值就用 `get(flag)`。订阅即刻有值（首帧就是当前 map，不需要 loading 分支）。

## 宿主实现一：落盘的 `FlagCache`（`:core-files` 的 `ObjectStore`）

`Flags` 不碰存储格式，所以这段在宿主侧。`:core-files` 的 `ObjectStore<Map<String, String>>` 正好是
"带版本信封的整块 JSON"，十几行就能接上：

```kotlin
class FileStoreFlagCache(store: FileStore) : FlagCache {
    // ObjectStore 自带 {"v":N,"data":...} 信封，schemaVersion 从 1 起步
    private val objects = ObjectStore.create<Map<String, String>>(store)

    override suspend fun read(): Map<String, FlagValue> =
        when (val stored = objects.read(KEY)) {
            // 读不出来就是"没有缓存"，绝不能变成一次失败的 refresh
            is AppResult.Failure -> emptyMap()
            is AppResult.Success ->
                stored.data.orEmpty()
                    .mapNotNull { (id, encoded) -> decodeEntry(id, encoded) }
                    .toMap()
        }

    override suspend fun write(values: Map<String, FlagValue>) {
        // 尽力而为：写失败只影响下次冷启动
        objects.write(KEY, values.mapValues { (_, value) -> encodeEntry(value) })
    }

    private companion object {
        const val KEY = "flags/snapshot"

        // "b:" / "i:" / "s:" 前缀把三种类型塞进 Map<String, String>，省掉一个 @Serializable DTO
        fun encodeEntry(value: FlagValue): String = when (value) {
            is FlagValue.Bool -> "b:${value.value}"
            is FlagValue.Int -> "i:${value.value}"
            is FlagValue.String -> "s:${value.value}"
        }

        fun decodeEntry(id: String, encoded: String): Pair<String, FlagValue>? =
            when {
                encoded.startsWith("b:") -> id to FlagValue.Bool(encoded.removePrefix("b:").toBooleanStrictOrNull() ?: return null)
                encoded.startsWith("i:") -> id to (encoded.removePrefix("i:").toIntOrNull()?.let { FlagValue.Int(it) } ?: return null)
                encoded.startsWith("s:") -> id to FlagValue.String(encoded.removePrefix("s:"))
                else -> null // 未来加的编码不认识：整条丢掉，让该 flag 回落到默认值
            }
    }
}
```

不想引 `:core-files`（或它还没发到你在用的版本）就把这两行换成任何能读写字节的自有实现——
`FlagCache` 只要求这两个 `suspend` 函数。要点只有两条：**读空/读坏一律当成"没有缓存"**，
不要抛给 `Flags`；**写入必须是整块替换**，不能一边写一边被另一次 refresh 覆盖。

## 宿主实现二：Firebase Remote Config 的 `FlagSource`（仅文档，不是依赖）

`core-flags` 不依赖 `com.google.firebase:firebase-config`。宿主自己写这 20 行，模块保持零厂商依赖
（同 `:auth-firebase` 之于 `:core-auth`）：

```kotlin
// app 侧依赖：firebase-config + kotlinx-coroutines-play-services（await 用）
class RemoteConfigFlagSource(
    private val remoteConfig: FirebaseRemoteConfig,
    private val flags: List<Flag<*>>,
) : FlagSource {
    override suspend fun fetch(): AppResult<Map<String, FlagValue>> =
        try {
            remoteConfig.fetchAndActivate().await()
            AppResult.Success(flags.mapNotNull { it.readFrom(remoteConfig) }.toMap())
        } catch (error: FirebaseRemoteConfigException) {
            AppResult.Failure(error) // Flags 会保留上一次的值
        }

    // Remote Config 只能按 key + 类型取值，没有"枚举所有 key"的 API，
    // 所以类型从宿主自己的 Flag 对象上拿，而不是在 SDK 里再抄一份。
    private fun Flag<*>.readFrom(config: FirebaseRemoteConfig): Pair<String, FlagValue>? =
        when (this) {
            is BoolFlag -> id to FlagValue.Bool(config.getBoolean(id))
            is IntFlag -> id to FlagValue.Int(config.getLong(id).toInt())
            // EnumFlag 线上就是字符串，落回 FlagValue.String 由 EnumFlag 自己翻译
            is StringFlag, is EnumFlag<*> -> id to FlagValue.String(config.getString(id))
        }
}
```

两个坑：桌面端和 App 端对同一个 key 的**类型写错**时（布尔值配成字符串），`getBoolean` 会抛
`IllegalArgumentException`——那种失败按"这次 fetch 失败"处理（保留旧值）比返回一个错的字符串好。
另外 Remote Config 自己就有 `minimumFetchIntervalInSeconds` 节流，`FlagsConfig.minimumRefreshIntervalMillis`
是**本层**的节流，两者不冲突，但别指望其中任何一个帮另一个省请求。

## debug 覆盖：怎么接、release 为什么结构上安全

```kotlin
// debug 源集才有的 Debug 屏
val flags = Flags(source = ..., cache = ..., config = FlagsConfig(debugOverridesEnabled = BuildConfig.DEBUG))

flags.setLocalOverride(AppFlags.onboardingTips.id, FlagValue.Bool(false))
flags.describeOverrides().forEach { (id, value) -> row(id, value.toString()) }
flags.clearAllLocalOverrides()
```

- `debugOverridesEnabled = false`（默认、release 一律）时，这三个方法返回
  `AppResult.Failure(FlagsError.LocalOverridesDisabled)`，且**什么都不改**。
- 更关键的是：release 里**根本没有调用点**——渲染这几个按钮的 debug 屏只放在 `src/debug`，
  release 编译进去的是一份 `@Composable` 空实现（仓库 `:debug-tools` 同一套做法）。
- 没有"从 SharedPreferences / 环境变量偷偷打开覆盖"的后门，也没有全局开关。

## AI 接入指南（可直接执行）

**要不要用这个模块**：需要"线上能改、发版不用等审核"的开关/参数时用。只是读一份本地静态配置、
或者根本没有远端配置台的消费方，不需要它。

**接入步骤**：

1. 加坐标（见「一行接入」），确认 `settings.gradle` 里有 JitPack。
2. 在宿主声明 flag 的 `object`（见「最小可用接入」步骤 1），每个 flag 的 `defaultValue` 必须是
   "断网也能正常工作"的值。
3. 实现两个接口：`FlagSource`（远端）与 `FlagCache`（落盘，可先用 `NoFlagCache` 跳过）。
4. 冷启动 / 回前台调 `refreshIfStale()`；读值用 `get(flag)`；要重算界面收 `observe()`。
5. debug 屏接 `setLocalOverride` + `describeOverrides` + `diagnostics`，只放在 `src/debug`。

**验证（按顺序跑，全部要 `BUILD SUCCESSFUL`，退出码 0）**：

```bash
./gradlew :core-flags:testDebugUnitTest     # 33 个单测：四层优先级 / 类型不匹配 / 枚举 / 单飞 / 节流
./gradlew :core-flags:apiCheck              # 公开 API 与 api/core-flags.api 一致
./gradlew spotlessCheck                     # ktlint
./gradlew verifyModuleGraph                 # :core-flags 只能依赖 :core-common
```

手测：关掉网络后 `refresh()` 返回 `AppResult.Failure`，但 `get(flag)` 必须还是上一次的值；
把控制台里某个 key 的类型改错，`diagnostics` 里应出现一条 `WrongType` 且该 flag 回落到默认值。

**改完 API 要做的**：`./gradlew :core-flags:apiDump` 然后提交 `core-flags/android/api/core-flags.api`。

## 已知限制 / 不要做的事

- **不要**把 `Flags` 做成 `object` / 全局单例，也不要在模块里加静态可变 map。实例由宿主持有并注入
  （`:app` 的 Hilt 模块里 `@Provides` 一个），否则测试之间会互相污染。
- **不要**为了"顺手"给本模块加 `:core-files` / `:core-net` / Firestore / Remote Config 依赖。
  两个 Tier-1 模块只通过接口认识彼此，是整个分层的关键；`verifyModuleGraph` 会直接失败。
- **不要**在 `get()` 里加"宽松转换"（`"1"` → 1、`"yes"` → true）。类型错了就该落层并留痕，
  否则控制台配置错误会以"看起来生效了"的方式变成线上事故。
- **不要**指望 `observe()` 帮你挡类型错误——它没有 `Flag<T>`，只能给原始值。
- **不要**在 `FlagSource` 里做节流/缓存——那是 `Flags` 的事（`Mutex` + `refreshIfStale`）。
- **不要**加 A/B 分桶、曝光上报、按用户分流。要实验就上 GrowthBook/Firebase A/B，
  这里只消费它的最终取值。
- `RefreshOutcome.layer` 永远不会是 `LocalOverride`（刷新只动两个快照，不动覆盖）。
