# 0016 — Android 17 (API 37) 升级：compileSdk 37(.0/.1) + targetSdk 37，以及行为变更审计

## Context

Android 17 已发布（API 37），并且 SDK 从这一代开始进入**小版本模型**：
`37.0` / `37.1` / `37.2` 是三个可独立安装的平台。androidx 也按小版本抬 floor
——`androidx.compose:compose-bom:2026.11.01`（compose 1.13.0）硬要求
`compileSdk >= 37.1`，`android-37.0` 编译会直接失败。

同时 targetSdk 决定是否吃 API 37 的运行时行为变更。仓库是**基础框架 SDK**
（不是单一 App），所以两件事必须分开决策：

1. compileSdk 抬到多少（影响"我们能不能编译"，以及**发布出去以后消费方**能不能编译）。
2. targetSdk 抬不抬到 37（影响"我们的模块在 Android 17 上的运行时行为"）。

## Decision

### 1. compileSdk 小版本：默认 37.0，只有吃 compose 的模块抬到 37.1

AGP 9 的 `CommonExtension` 有小版本专有属性 `compileSdkMinor`（
`compileSdk = "37.1"` 那种字符串写法是 AGP 9 之前的）。

**关键机制（实测确认，不是推测）**：AGP 会把**库自己的 compileSdk 小版本**逐字写进
AAR 的 `aar-metadata.properties`：

```
minCompileSdk=37
minCompileMinorSdk=<库的 compileSdkMinor>
```

接入方低于它，AGP 在 `checkAarMetadata` 阶段直接拒绝编译。也就是说
**"我们的 compileSdk"和"接入方的 compileSdk"是同一个数**，这不是两件事。

compose 1.13.0 起，compose 自己的 AAR metadata 要求 37.1，所以**编译期吃 compose**
的模块必须抬（否则连我们自己都编不过）。但把它设成全局默认会有个副作用：

| 全局 `compileSdkMinor` | 接入方 compileSdkMinor=0 时的结果 |
|---|---|
| 1（第一版做法） | 失败。报错列表里**包含 `core-common-hilt`、`updatechecker` 这类根本不含 compose 的模块**——等于让"丢进任何 app 就能用"的零依赖 SDK 也被一套 UI 组件库拖着升级 |
| 0（现在的做法） | 通过。只有真正依赖 compose 的模块（`:core-ui`、`:debug-tools`、`feature-*`）仍要求 37.1——而那个 37.1 本来就是 compose 自己提的，不是我们加的 |

所以现在的结构是：

- `gradle/libs.versions.toml`：`compileSdkMinor = "0"`（默认，写进 **所有** 模块的
  AAR metadata）、`composeCompileSdkMinor = "1"`（只给 compose 层）。
- `buildlogic/AndroidCommon.kt`：`configureAndroidCommon()` 读默认值；
  `applyComposeCompileSdkFloor()` 只抬不改降。
- 抬的调用点只有两个 convention plugin：`sanato.android.library.compose`
  （`:core-ui` / `:debug-tools` / `feature-*`）和 `sanato.android.application`（`:app`）。
  **按"模块怎么装配"决定，不按手写清单**——新加一个 compose 模块自动就对了。
- 平台最新的 37.2 不写：小版本是接入方的硬门槛，能低就低。

实测落盘的 metadata：

```
updatechecker / logkit / backupkit / safemodekit / downloadkit /
core-common / core-net / core-telemetry / core-auth / auth-net-hilt   -> minCompileMinorSdk=0
core-ui / debug-tools / feature-*                                     -> minCompileMinorSdk=1
```

这条边界不是靠约定守的，而是 `checks/consumer-smoke/kits` 这个**独立 build 里的 app**
钉住的：它 `compileSdkMinor = 0`、只依赖 compose-free 模块，能编过就证明边界成立；
把 `core-ui` 加进去就立刻红（两种失败都实测过）。谁哪天把 compose 的 floor 提到全局，
这个模块会第一时间报警。


### 2. `targetSdk = 36 → 37`：先审计，再打开

targetSdk 只有 `:app` / `:benchmark` / `:baselineprofile` / consumer-smoke 会用到
（AGP 9 已弃用 library 模块的 targetSdk，库模块跟随 compileSdk）。打开前逐条对照
了 API 37 的两张行为变更表，结论是**本仓库没有任何代码路径受影响**：

| API 37 变更（target 37 才生效） | 本仓库涉及的模块 | 结论 |
|---|---|---|
| 大屏（sw ≥ 600dp）忽略 `screenOrientation` / `resizeableActivity` / `min/maxAspectRatio` | 全仓 | 全仓零处使用（`grep` 过 manifest 与 `setRequestedOrientation`）。`:safemodekit` 的 `DecoyActivity` 与 `:app` 的 `MainActivity` 本来就没有方向锁 |
| 无锁 `MessageQueue`（反射私有字段会挂） | 测试栈 | 源码零反射；真正会挂的是 Espresso/Robolectric，已分别升到 3.7.0 / 4.18.1（官方给的缓解版本） |
| `static final` 字段不可改 | 全仓 | 零反射（`getDeclaredField`/`setAccessible` 全仓 0 处） |
| 本地网络权限（`ACCESS_LOCAL_NETWORK`） | `:core-net`、`:downloadkit` | 模块本身只做 HTTP/WS 客户端，权限由宿主声明。写进 README 的消费方注意事项，模块不替宿主声明权限 |
| 默认开启证书透明度（CT） | `:core-net`、`:downloadkit`、`:updatechecker`、`:backupkit-drive` | 代码不动。任何走非公共 CA / 自签的消费方需要自己开 opt-out，这条同样只进文档 |
| 原生动态库加载更严（`System.load` 只读） | 全仓 | 无 native 代码（打包进来的 `.so` 全部来自 androidx） |
| `setContentCaptureEnabled(false)` 失效 | `:safemodekit` | 只用 `FLAG_SECURE`，不受影响 |
| 组件 `RemoteViews` 内存上限 | 全仓 | 无 widget |

「所有 App 都生效」的那张表（内存上限、Keystore 键数量上限、明文流量弃用计划、
后台音频加固）同样过了一遍：`:logkit` 用 `KeyPairGenerator` 生成**临时** EC 密钥对、
不落 AndroidKeyStore，因此不计入 50,000 个 key 的配额；全仓无音频播放；无
`usesCleartextTraffic` 声明。

### 3. 依赖升到"当前最新稳定版"，并删掉没人读的 `buildTools`

- 构建工具：AGP `9.3.1 → 9.5.3`、Kotlin `2.4.10 → 2.4.21`、KSP `2.3.11 → 2.3.14`
  （Kotlin `2.5.0` 还只有 RC，不动）。
- androidx / 三方：androidx core 1.19.1、appcompat 1.8.0、lifecycle 2.11.1、
  navigation 2.10.2、compose-bom 2026.11.01、datastore 1.3.0、work 2.12.0、
  benchmark 1.5.0 / baselineprofile 1.5.0、uiautomator 2.4.1、serialization 1.13.0、
  okhttp 5.5.1、coil 3.6.3、firebase-bom 35.2.0、google-services 4.6.0、
  crashlytics 3.0.8、googleid 1.2.1。
- 测试 / 质量：androidx.test 1.7.0 / ext-junit 1.3.0 / espresso 3.7.0、robolectric
  4.18.1、roborazzi 1.80.0、mockk 1.14.12、org.json 20260814、spotless 8.12.0、
  kover 0.9.11、aboutlibraries 15.3.0。
- **刻意不升**：activity-compose（1.14 只有 alpha）、credentials（1.7 只有 alpha）、
  coroutines（1.11.0 已是最新）、hilt（2.60.1 已是最新）、retrofit（3.0.0 已是最新）、
  detekt（1.23.8 已是最新）、ktlint（1.8.0 已是最新）。
- **删掉 `buildTools` 这个 catalog key**：AGP 9 自己按 AGP 版本挑默认 build-tools，
  原来的 `buildTools = "36.0.0"` 全仓零引用——留着只会静默漂移。

### 4. Robolectric 仍然钉在 API 35

`robolectric.properties` 里的 `sdk=35` 不改：API 36+ 的 android-all 需要 JDK 21，
而本仓库（JitPack 容器 / 本地 Homebrew / CI 三处）统一只有 JDK 17。
Robolectric 4.18.1 本身的版本升级是为了 `MessageQueue` 变更，和跑哪个 API 无关。

### 5. API 快照的两处新增来自 Kotlin 编译器，不是手写改动

Kotlin 2.4.21 让"所有构造参数都有默认值"的 data class 多产出一个**公开无参构造器**，
所以 `:core-net` 的 `WebSocketRetryPolicy` 和 `:downloadkit` 的 `DownloadRetryPolicy`
在 `.api` 快照里各多一行 `public <init>()`。纯新增，符合"只增不改"的铁律，
已用 `apiDump` 落盘。

## Consequences

- **消费方门槛没有整体上调**：compose 系列（`:core-ui` / `:debug-tools` / `feature-*`）
  要 37.1，这是 compose 1.13 自己提的要求；其余模块（含 `:updatechecker` / `:logkit` /
  `:backupkit` / `:safemodekit` / `:downloadkit` / 全部 Tier-1）仍是 **37.0**，因为它们的
  AAR metadata 里 `minCompileMinorSdk=0`。
- **截图基线（Roborazzi）本地验证仍然通过**：compose-bom 2026.06.01 → 2026.11.01
  没有改变现有基线（`:core-ui:verifyRoborazziDebug --rerun-tasks` 通过）。若 CI 上
  `screenshot-record.yml` 之后出现漂移，按老规矩在 CI 重录，不要本地录。
- **升级暴露的 compose 测试 API 弃用已顺手修掉**：compose 1.13 把
  `createComposeRule` 标成 deprecated，`StateComponentsScreenshotTest` 是全仓唯一用处，
  已迁到 `androidx.compose.ui.test.junit4.v2.createComposeRule`（v2 用
  `StandardTestDispatcher`，语义变化由该测试自己的截图断言兜住：迁完基线与断言全绿）。
  以后新增的 Compose 测试不要再 import 非 v2 的那个。
- **没做、但要留给下一轮的**：`:core-telemetry` 还没有识别 Android 17 的内存限流
  退出（`ApplicationExitInfo.getDescription()` 形如 `MemoryLimiter:AnonSwap`，
  退出原因是 `REASON_OTHER`）；识别它需要新的采集点，属于独立一块工作，不是升级副作用。
- 升级验证矩阵（全部通过）：`testDebugUnitTest`、`lintDebug`、`spotlessCheck`、
  `apiCheckAll`、`verifyModuleGraph`/`verifySdkModuleList`/`verifySdkBomConstraints`、
  `:app:assembleDebug`、`:app:assembleRelease`（R8 full mode）、
  `JITPACK=true publishSdkToMavenLocal -Pversion=0.0.0-smoke` + `checks/consumer-smoke`
  真实 AAR 消费。
