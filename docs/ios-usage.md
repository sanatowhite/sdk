# iOS 使用手册（宿主视角）

> 这份文档回答**"我要在 app 里做 X，该怎么写"**。它不讲架构动机（那是 [`ios-architecture.md`](ios-architecture.md)），
> 也不讲模块内部契约（那是各模块的 [`<module>/ios/README.md`](../docs/ios-index.md)，索引见 [`ios-index.md`](ios-index.md)）。所有片段都是可以照抄的 Swift，跑在 iOS 27 上。
>
> 面向 AI：每节都以"要做什么 → 代码 → 注意什么"排布，最后有一张排障表。

## 0. 三十秒接入

本仓库的 iOS 侧**不发布**（没有 podspec、没有 registry），消费方式是**源码/本地包依赖**：

```swift
// 宿主 app 的 Package.swift（或 Xcode 的 "Add Local Package…" 指向本仓库根目录）
dependencies: [
    .package(name: "SanatoAppKit", path: "../sdk"),   // 包根 = 本仓库根目录
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "AppKitCommon", package: "SanatoAppKit"),
        .product(name: "AppKitNet", package: "SanatoAppKit"),
        .product(name: "AppKitLogKit", package: "SanatoAppKit"),
        .product(name: "AppKitIntegrity", package: "SanatoAppKit"),   // 运行时完整性自检
        // 按需取：页面层 FeatureSettings / FeatureAuth / FeatureFeedback / FeatureLicenses / FeatureUpdate
        // 桥（只有组合根能 import）：AppKitAuthNetBridge / AppKitNetTelemetryBridge
    ]),
]
```

`demo/ios/` 就是这样一个宿主的最小样本，`demo/Package.swift` 可直接抄。

## 1. 组合根（Android 的 Hilt 在这里是什么）

iOS 侧没有 DI 框架，装配是**一个文件 + 一组协议**。骨架（完整版见
[`examples/ios/Composition.swift`](examples/ios/Composition.swift)）：

```swift
import AppKitBackupKit
import AppKitCommon
import AppKitData
import AppKitInit
import AppKitLogKit
import AppKitNet
import AppKitNetTelemetryBridge
import AppKitTelemetry

@MainActor
final class AppComposition {
    let buildInfo = AppBuildInfo(
        bundleIdentifier: "com.example.app", appName: "Example",
        versionName: "1.0", buildNumber: "1", versionCode: 1, isDebugBuild: false
    )
    let logKit = LogKit.shared
    let telemetry: any Telemetry
    let httpClientFactory: HttpClientFactory
    let settings: any UserSettingsRepository
    private(set) var initializers: AppInitializers

    init() {
        // 1) 日志最先装：后面任何一步崩了，磁盘上都得有条日志。
        _ = logKit.install(config: LogKitConfig(mirrorToOSLog: buildInfo.isDebugBuild))

        // 2) 遥测：后端 + 会话级采样（采样一次，别逐条随机）。
        let backend = OSLogTelemetry(subsystem: buildInfo.bundleIdentifier, enabled: buildInfo.isDebugBuild)
        telemetry = SamplingTelemetry(delegate: backend, sampleRate: 0.1, randomValue: .random(in: 0 ..< 1))

        // 3) 网络：把遥测接到 metrics sink（这条桥只允许写在这里）。
        httpClientFactory = HttpClientFactory(
            retryPolicy: RetryPolicy(),
            metricsSink: TelemetryNetworkMetricsSink(telemetry: telemetry)
        )

        settings = UserDefaultsUserSettingsRepository()
        initializers = AppInitializers(eager: [StartupReportingInitializer(telemetry: telemetry)], deferred: [])
    }
}
```

**三条硬规矩**：日志先装（在其它一切之前）；两条桥（`AppKitAuthNetBridge`/`AppKitNetTelemetryBridge`）
只出现在这个文件里；`Feature*` 只接收协议和值，不认识桥。

## 2. 网络

### 发一个 GET，并且"失败不崩"

```swift
let client = httpClientFactory.httpClient()
let request = HttpRequest(url: URL(string: "https://api.example.com/items")!)

let result: AppResult<[Item]> = try await safeApiCall {
    let response = try await client.send(request)           // 非 2xx 会抛 AppError.http
    return try JSONDecoder().decode([Item].self, from: response.body)
}
```

- `send` 对 4xx/5xx **抛 `AppError`**（和 Retrofit 一致）；要自己看状态码用 `sendAcceptingHTTPErrors`。
- `safeApiCall` 把错误收进 `.failure`，但**取消原样抛**（`CancellationError` 不会被吞成失败）——所以在
  SwiftUI `.task {}` 里用它，页面消失时不会把"取消"画成错误。
- 重试只对 5xx/429 且只对幂等方法生效，`Retry-After` 优先；`POST` 不重试（凭证刷新是另一个预算，
  见下节）。

### 需要登录的请求

```swift
let authorizer = AuthRequestAuthorizer(tokenProvider: authRepository)
let factory = HttpClientFactory(requestInterceptor: authorizer)
```

- `Authorization` 由桥上；调用点自己设了 header 就不覆盖。
- 收到 401 → 强制刷新一次 → **只重放一次**；刷新失败抛 `AuthError`（不是让 401 冒泡）；并发 401 只刷一次。
- 未登录时**发裸请求**（公开端点仍然可用），受保护端点由服务端 401 回答。

### WebSocket 长连接

```swift
let ws = WebSocketFactory(
    session: factory.longLivedURLSession,        // 必须用 long-lived client，别用 httpClient()
    metricsSink: TelemetryWebSocketMetricsSink(telemetry: telemetry)   // 可选
)
let connection = ws.makeManagedConnection(WebSocketConfig(url: URL(string: "wss://example.com/ws")!))
connection.connect()
for await state in connection.state { /* 重连、失败、关闭 */ }
```

`makeConnection`（不自动重连）与 `makeManagedConnection`（自带指数退避 + 抖动 + 稳定期清零）二选一；
后者一次连接尝试**恰好**一个终态事件，指标里不会有重复计数。

### 在线/离线

```swift
let monitor = NWPathNetworkMonitor()
let online = monitor.currentIsOnline     // ⚠️ 首次 path 更新前是 false
for await value in monitor.isOnline() {  // 订阅一次就拿到当前值，然后只在变化时再发
    // ...
}
```

## 3. 日志（`AppKitLogKit`）

```swift
// 装（进程内一次；重复调用返回 false）
// `mirrorToOSLog` 只在 DEBUG 编译里生效：release 二进制里那条写 os_log 的调用根本不存在，
// 传 true 不报错、也不生效（原因见 LogKitConfig 的注释——归档是加密的，os_log 是明文的，
// 让它在 release 里可开等于把加密承诺旁路掉）。想在 DEBUG 里看 console 就传 buildInfo.isDebugBuild。
_ = LogKit.shared.install(
    config: LogKitConfig(mirrorToOSLog: buildInfo.isDebugBuild, metadata: ["app": "Example"])
)

// 写（未安装时是静默 no-op，不会崩）
LogKit.shared.info("checkout started", tag: "checkout")

// 关键路径：确认落盘（返回 true 表示调用前的记录全部 fsync）
_ = LogKit.shared.flushBlocking(timeout: 2)

// 给用户/客服导出（zip，含每个 .logkit + manifest.txt）
_ = LogKit.shared.export(to: shareURL)
```

**注意**：

- `flushBlocking` 不要在 UI 线程/写线程上调用（它就是给"马上要崩/马上退出"用的）。
- 写入磁盘的是 Android `:logkit` 相同的 `LKF1` 格式，所以他拿到档，两端工具都能解：
  - iOS：`swift run logkit-decrypt --private-key k.pem --in archive --verify-seq`
  - Android：`logkit-decrypt`（同参数、同退出码）
- 收件方密钥上线前必须换（`logkit/ios/Sources/AppKitLogKit/LogKitConfig.swift` 的 `BuiltInRecipientKey`），
  步骤见 [`ios-architecture.md`](ios-architecture.md) 的"换掉 logkit 的收件方密钥"。
- **改格式**要同时重生成两侧 fixture，见 [`../logkit/fixtures/README.md`](../logkit/fixtures/README.md)。

## 4. 更新检查（`AppKitUpdateChecker` + `FeatureUpdate`）

```swift
let checker = UpdateChecker(configURL: URL(string: "https://example.com/update.json")!)

// 自动检查：一天一次
if checker.shouldAutoCheck() {
    let result = await checker.check()          // 永不抛
    checker.markAutoChecked()                   // 失败也要打点，否则每次启动都重试
    if case let .available(info) = result {
        showDialog(for: info)                   // FeatureUpdate.UpdateDialog
    }
}

// 用户手动点：不受节流限制
_ = await checker.check()

// 用户选"跳过这个版本"
checker.skipVersion(info.versionCode)
```

配置 JSON 的最小形状（字段名照 `updatechecker/README.md`）：`versionCode` / `versionName` /
`releaseNotes` / `force`（iOS 侧不需要 `apkUrl`/`sha256`，弹窗直接跳 App Store）：

```json
{ "versionCode": 12, "versionName": "1.2.0", "releaseNotes": "…", "force": false }
```

`UpdateInfo.appStoreID` 用于拼 `https://apps.apple.com/app/id<id>`；`FeatureUpdate.UpdateLauncher`
负责打开它。

## 5. 设置页 / 同意书 / What's New

```swift
SettingsScreen(
    settings: settings,                       // UserSettings 值，宿主持有
    buildInfo: buildInfo,
    texts: .init(privacyPolicyTitle: "隐私政策", termsOfServiceTitle: "服务条款"),
    updateCheck: updateState,                 // 宿主映射 UpdateResult -> UpdateCheckState
    onThemeChange: { settings.themeMode = $0 },
    onToggle: { kind, value in /* ... */ },
    onNavigate: { kind in /* 宿主决定跳哪 */ },
    onCheckForUpdates: { Task { await runCheck() } }
)
```

- 法务正文默认 `nil` → 页面显示 "Document not provided" 空态。**这是刻意的**：别在 SDK 里放一段
  看起来像真的假条款。宿主通过 `SettingsTexts.privacyPolicyMarkdown` 传真实正文。
- 同意书：`ConsentPolicy.isRequired(storedVersion:)`，`nil` 算"需要同意"；同意后写
  `settings.consentVersion = ConsentPolicy.currentVersion`。
- What's New：`ChangelogCatalog.decision(...)` 用 `changelog` 与
  `settings.lastSeenWhatsNewVersionCode` 判断；全新安装**不弹**。
- "检查更新"那一行只吃宿主喂的 `UpdateCheckState`，`FeatureSettings` 不依赖 `AppKitUpdateChecker`
  （要改成模块内直调，得同时改 `Package.swift`、图脚本、映射表三处）。

## 6. 登录（`FeatureAuth`）

```swift
@State private var flow = AuthFlow()          // 栈底是 .signIn
@State private var form = SignInForm()

switch flow.top {
case .signIn:
    SignInScreen(
        form: form,
        errorMessage: AuthErrorMessages.text(for: errorKind),
        providers: [.password, .google, .apple],
        onFormChange: { form = $0 },
        onSwitchMode: { if $0 == .signUp { _ = flow.apply(.showSignUp) } },
        onSubmit: { Task { await signIn() } }
    )
case .signUp: SignUpScreen(...)
case .account: AccountScreen(...)
default: EmptyView()
}
```

- 导航是**值**：`AuthFlow.apply(.showSignUp)` 非法边返回 `false` 且不污染栈；`.signedIn` 清栈，
  `.signedOut` 重置为 `[.signIn]`。
- 冷启动别闪登录页：`.unknown` 一律当"还没确定"，超时后才降级成"需要登录"
  （`AuthEntryPolicy`）。
- 错误文案用 `AuthErrorMessages.text(for:)`：`invalidCredentials` 与 `userNotFound` **故意**逐字相同；
  `.cancelled` 返回 `nil`（不显示）。
- 手机号屏幕只有 UI：能力层还没有 `signInWithPhoneNumber`（见 [`ios-architecture.md`](ios-architecture.md) 待办 3）。

## 7. 反馈（`FeatureFeedback`）

```swift
// The screen is stateless: the host owns the draft, and `onSubmit` only hands it back.
@State private var draft = FeedbackDraft()
private let composer = MailtoMailComposer()          // or SystemMailComposer under #if canImport(MessageUI)
private let sender = FeedbackMailSender(composer: composer, recipient: "support@example.com")

FeedbackScreen(
    draft: draft,
    canComposeMail: sender.canCompose,               // instance property, not a static call
    onDraftChange: { draft = $0 },
    onSubmit: { submitted in
        Task { _ = await sender.send(draft: submitted, buildInfo: .current()) }
    }
)
```

`send` 的参数是 `buildInfo:`（不是 `includeDiagnostics:`）——"要不要带日志附件"由
`draft.includeDiagnostics` 决定，屏幕里的勾选框改的就是它。

- 默认 `MailtoMailComposer` 走 `mailto:`，**带不上附件**（如实返回 `.openedExternally`）；要附件就实现
  `FeedbackMailComposer`（`#if canImport(MessageUI)` 的系统撰写器已经在包里，但需要宿主持有实例，
  因为 `mailComposeDelegate` 是 weak）。
- 日志附件走 `FeedbackLogAttachmentProvider` 协议注入，包内**没有** `AppKitLogKit` 依赖。三行接法见
  `feature-feedback/ios/Sources/FeatureFeedback/FeedbackMail.swift` 的注释。
- 未勾选"包含诊断信息"时，**两层**都会丢附件（构造期 + 发送期），不会偷偷读日志。

## 8. 备份（`AppKitBackupKit`）

```swift
let orchestrator = BackupOrchestrator(
    store: myRemoteStore,                     // 实现 RemoteBackupStore 的 4 个方法
    dataSource: myDataSource,                 // listRecordSummaries/loadRecord/...
    restoreTarget: myRestoreTarget,           // accept(record:) 幂等
    passphraseProvider: myPassphraseProvider, // 主口令
    unsealPassphraseProviders: [oldProvider], // 恢复时的候选口令（只对"口令错"继续试）
    fingerprintStore: MyPersistentFingerprintStore()   // 跨启动省流量
)

try await orchestrator.writeSnapshot()        // 全量快照
try await orchestrator.writeChangedEntries()  // 只写变化的记录
try await orchestrator.restore()              // 最新快照 ∪ 所有 entry
```

- **没有墓碑**：本地删掉的记录，远端 entry 会保留（可能是唯一副本），恢复时会被带回来。
- **孤儿 entry 永不 prune**；`remoteEntryKeys` 要传**解码后的 record id**
  （`BackupEntryLibrary.recordId(fromObjectName:)`），传对象名会静默降级。
- 指纹不持久化 = 每次全量重写（保守但正确）；想省流量就注入持久化的 `BackupFingerprintStore`。
- 媒体：需要 `mediaTransport` + `mediaSealer` 同时给，否则通道关闭（宁可少传，不明文上传）。
- 容器格式 `SBKI` 与 Android `SBK1` **仍不兼容**（见待办 1）。

## 9. 下载（`AppKitDownloadKit`）

```swift
let downloader = Downloader(config: DownloadConfig(downloadDirectory: dir, maxConcurrent: 2))
let task = downloader.enqueue(DownloadRequest(url: url, fileName: "video.mp4"))
await downloader.start(id: task.id)            // 注册与启动是分开的两步
let local = try await downloader.run(id: task.id)   // 或者"登记 + 等终态"一步到位
```

- `maxConcurrent` 真生效（FIFO，同优先级按提交序）；`pause` 会真的取消在飞传输并让出槽位，
  `resume` 从 `.part` 实际大小续传；`cancel` 先停 worker 再删文件。
- `DownloadSummary.overallPercent` 与 Android 同口径：只算 running、任一总量未知即 `-1`、字节加权。

## 10. 安全模式（`AppKitSafeModeKit`）

```swift
SafeMode.shared.install(presenter: myPresenter, authenticator: myAuthenticator)
// app 生命周期回调里转发：
SafeMode.shared.onSceneBackgrounded() / onSceneForegrounded() / onSceneResumed() / onScreenOff()
// 用户长按解锁：
let unlocked = await SafeMode.shared.requestUnlock(reason: "Unlock")
```

- 初始状态**锁死**；宽限期为 0 时退后台立即锁；验证中退后台不算退后台。
- iOS **做不到**换应用图标（没有 `activity-alias` 等价物），这里是场景级伪装：别当 feature parity 宣传。

## 11. 遥测

```swift
// 后端 + 采样（会话级抽一次）
telemetry = SamplingTelemetry(delegate: backend, sampleRate: 0.1, randomValue: .random(in: 0 ..< 1))

// 卡顿（默认关闭，宿主显式开）
let jank = JankMonitor(telemetry: telemetry, policy: JankPolicy(jankyFrameMillis: 16))
jank.start(driver: DisplayLinkJankDriver())     // UIKit 分支；非 UIKit 用 ManualJankFrameDriver

// 崩溃/hang（MetricKit，下一次启动回放）
MetricKitCollector(reporter: MetricKitReporter(telemetry: telemetry), enabled: true).install()
```

- 崩溃**永不采样**（`SamplingTelemetry` 无条件转发 `crash`）。
- 采集器**默认关闭**、不自我注册——没有订阅就没有开销。

## 12. 完整性自检（`AppKitIntegrity`）

要做什么：知道"这个二进制还是不是我发的那个""这台设备是不是越狱了"，并且**只拿到信号、不做安全决定**。

```swift
import AppKitIntegrity

// ① App Store 分发 → 用 team id；企业/内部分发 → 才用证书摘要。
//    bundle id 两种模式都必填：它防的是"同 team 的另一个 app"。
let expectation: SigningExpectation = .teamIdentifier(
    "ABCDE12345",
    bundleIdentifier: Bundle.main.bundleIdentifier ?? "com.example.app"
)

// ② 一次跑完，同步、不抛、不弹框。启动期 / 回前台 / 敏感操作前都可以调。
let report = Integrity.check(expectation)

// ③ 两件事分开看：
//    signature  —— "能证明"的那一维（match / mismatch / unknown）
//    rootConfidence —— "分级"的那一维（none / suspicious / strong）
switch report.signature {
case .match:
    break
case let .mismatch(actual, expected):
    logger.error("integrity: signature mismatch actual=\(actual) expected=\(expected)")
case let .unknown(reason):
    // 读不到 ≠ 通过。模拟器、ad-hoc 构建都会走到这里；原样上报，别据此做安全决定。
    logger.notice("integrity: signature unknown reason=\(reason)")
}

if report.isCompromised {   // 只有 mismatch 或 strong 才为 true
    // 你自己的策略：只上报 / 降级功能 / 要求重新登录。SDK 不会替你退出或清数据。
    telemetry.event("integrity_compromised", [
        "signature": "\(report.signature)",
        "root": report.rootConfidence.rawValue,
        "signals": report.signals.map(\.id).joined(separator: ","),
    ])
}
```

注意什么：

- **别把 `.unknown` 当成通过，也别当成失败。** 它是第三种状态，专为"读不到"而存在；把两种判断揉成一个 `Bool` 是这类模块最常见的退化。
- **App Store 构建不要用 `.certificateDigests`。** 商店会重签，用户设备上的证书是 Apple 的，每一台都会 `.mismatch`。只有企业 / MDM 分发才用证书摘要。
- **`report.rootConfidence == .none` 不等于"设备干净"**，只等于"我看到的这些都没命中"；iOS 沙箱让大部分越狱痕迹本来就看不到。
- **`canOpenURL` 那条探针要真起作用，得在宿主 `Info.plist` 的 `LSApplicationQueriesSchemes` 里列出 `cydia`/`sileo`/`zbra`/`filza`/`activator`**（上限 50 条）。不列就是恒阴性——假阴性，不是假阳性。
- **跑在后台线程上时 scheme 探针恒 `false`（`UIApplication.shared` 只能主线程问）。** 要么主线程跑自检，要么接受这一档没有信号。
- **不要加"检测到就退出/清库"。** 误报的代价是删掉用户真实数据；这种决定带着上报一起做，而不是让一次启发式判断直接执行。

## 13. 排障表

| 现象 | 原因 | 怎么办 |
|---|---|---|
| `swift test` 报 `unable to resolve module dependency: 'XCTest'` | CLT 没有 XCTest | `./tools/build-test.sh`（自动借 Xcode），或 `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` |
| 单元测试绿但 UI 在真机上崩 | macOS 宿主编不到 `#if canImport(UIKit)` 那半边 | 跑模拟器：`xcodebuild test -scheme "SanatoAppKit-Package" -destination 'platform=iOS Simulator,name=iPhone 17'` |
| `NetworkMonitor.currentIsOnline` 一直是 `false` | 首次 path 更新前它返回"不知道" | 订阅 `isOnline()` 取第一个值；别把"未知"当"离线" |
| 日志解不开 / `.badMagic` | 收件方密钥不匹配，或拿到了旧 `LKFI` 档 | 用对应私钥；`logkit-decrypt` 退出码 2 = 密钥不匹配 |
| 请求自签/内网地址失败 | iOS 27 默认开证书透明度；局域网需要权限 | 配 `network-security-config`；局域网声明 `ACCESS_LOCAL_NETWORK`（见 `core-net/README.md` 的 Android 17 一节，iOS 同理） |
| `Integrity` 的 `signature` 一直是 `.unknown` | 当前构建是 ad-hoc / 模拟器（没有 team id，也没有证书）；或期望里少了 bundle id | 读 `reason`：模拟器属于正常；真机/商店构建仍是 `.unknown` 说明期望配置不全，或误用 `.certificateDigests` 去比 App Store 包 |
| `Integrity` 的 `rootConfidence` 一直是 `.none` | 沙箱让路径/scheme 探针看不到任何东西（这是正常情况） | 不要把它当"设备干净"；只有 `strong` 才有实际判定力 |
| `Package.swift` 加 target 后 gate 红 | 图脚本要求：每个 target 有测试、有文档、边在允许表里 | 读 `docs/ios-agents.md` 的四层规则 + `docs/ios-index.md` |
| 改了 iOS-only 分支却没验证 | macOS 宿主根本不编那段 | 跑模拟器那一行（见上） |

## 14. 现在还没有的（别在文档里假装有）

完整清单在 [`ios-architecture.md`](ios-architecture.md) 的"待办"。常被问到的三个：

0. **内容完整性与 App Attest 没有做**：`AppKitIntegrity` 只比签名身份 + 越狱启发式，不做可执行段哈希、不验 receipt、不接 App Attest（后者必须服务端参与）。不要把它宣传成"防篡改"。
1. 备份容器与 Android `SBK1` 不通用（需要 >900 行移植 + `CommonCrypto` 的 AES-CTR）。
2. 媒体加密上传需要容器级 `sealBlob/openBlob`，目前媒体通道默认关闭。
3. 手机号登录只有 UI，能力层缺 `signInWithPhoneNumber` / `confirmPhoneVerificationCode`。
