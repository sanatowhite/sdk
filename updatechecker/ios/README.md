# AppKitUpdateChecker — 版本检查的决策层：拉配置、比版本、记住"跳过"和"今天查过了"

> Android 对应：`:updatechecker`｜依赖（机检）：无（零内部依赖）｜谁依赖它：包内只有 `FeatureUpdate`；`FeatureSettings` 的"检查更新"行**刻意没有**这条边（见 `../../docs/ios-architecture.md` 待办 4）

## 它做什么 / 不做什么

做四件事，只做这四件：

1. 拉一份远程 JSON（`ConfigFetcher`）并解析成 `UpdateInfo`；
2. 和本机 `CFBundleVersion` / `CFBundleShortVersionString` 比较（`VersionCompare`）；
3. 记住"用户跳过了哪个 build"（`SkippedVersionStore`），返回 `.upToDate` / `.available`；
4. 记住"今天已经自动查过一次"（`AutoCheckPolicy`），让自动检查做到一天一次。

**不做**：

- **不下载、不校验、不安装。** iOS 上没有 APK 这条链，`UpdateInfo` 用 `appStoreID` 取代了 Android 的 `apkUrl` + `sha256`，交付方式是"跳 App Store"（`UpdateInfo.storeURL`）。这是平台强制的差异，不是没做完——见 `../../docs/ios-architecture.md` 差异清单与 ADR 0017 第 5 条。
  也正因为交付走 App Store（签名、包名、版本都由系统和商店把关），Android 侧那套"下载到的包是不是我们签的"校验在这里**没有对应物**，不要往这个模块里加。唯一对齐过来的是传输层规则：`configURL` 必须是 `https`（见下）。
- **不弹 UI、不弹 App Store。** 弹窗在 `FeatureUpdate`（`UpdateDialog` / `UpdateLauncher`），本模块连 `UIApplication` 都不碰。
- **不强制升级。** `UpdateInfo.force` 只是随数据带出来；"不可取消"要靠 UI 自己实现。
- **不做渠道/灰度/AB。** 谁来更新 `update.json` 是发布流程的事（Android 侧 `updatechecker/README.md` 的发布步骤）。
- **不碰 `UserDefaults` 之外的存储**，也不做多进程同步。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `UpdateChecker` | `init(configURL: URL, fetcher: any ConfigFetcher = URLSessionConfigFetcher(), currentVersionReader: any CurrentVersionReader = BundleCurrentVersionReader(), skippedVersionStore: any SkippedVersionStore = UserDefaultsSkippedVersionStore(), autoCheckPolicy: AutoCheckPolicy = AutoCheckPolicy())` | 门面，五个依赖全部可注入 | 默认值是**生产实现**，测试里必须至少换掉 fetcher |
| `UpdateChecker.check` | `func check() async -> UpdateResult` | 拉 → 解析 → 判断 | **永不抛**，任何失败都是 `.error(String)` |
| `UpdateChecker.shouldAutoCheck` | `func shouldAutoCheck(now: Date? = nil) -> Bool` | 今天还没自动查过？ | 只约束**自动**检查，不影响 `check()` |
| `UpdateChecker.markAutoChecked` | `func markAutoChecked(now: Date? = nil) -> Void` | 记下"今天查过了" | 自动检查**失败也要调**，否则每次启动都重试 |
| `UpdateChecker.skipVersion` | `func skipVersion(_ versionCode: Int) -> Void` | 用户点"以后再说" | 跳过该 build **及更旧的**；**非正值（`<= 0`）直接被忽略**，不写入 |
| `UpdateChecker.skippedVersionCode` | `var skippedVersionCode: Int? { get }` | 读当前跳过值 | 只读，写入走 `skipVersion` |
| `UpdateResult` | `enum { case available(UpdateInfo); case upToDate; case error(String) }` | 检查结果 | `.error` 里的文案是给日志/诊断的，UI 用自己的本地化文案 |
| `UpdateInfo` | `struct`：`versionCode: Int`、`versionName: String`、`appStoreID: String`、`releaseNotes: String`、`force: Bool`、`minimumOSVersion: String?` | 远程发布信息 | `minimumOSVersion` 仅展示，真正拦人由 App Store 做 |
| `UpdateInfo.storeURL` | `var storeURL: URL?` | `https://apps.apple.com/app/id<appStoreID>` | `appStoreID` 不是"纯数字且 > 0"时返回 **`nil`**（`0`/`abc`/`+123…` 都能拼出一个能打开的 URL，但打开的是装不了这个 app 的页面）；刻意不带国家码，让 App Store 重定向到用户店铺 |
| `VersionCompare.isNewer` | `static func isNewer(remoteVersionCode: Int, currentVersionCode: Int) -> Bool` | 纯数字比 | 任一侧 `<= 0` 一律 `false`（"不知道"不算更新） |
| `VersionCompare.isNewer` | `static func isNewer(remote: UpdateVersion, current: UpdateVersion) -> Bool` | 完整比较 | 两侧 `versionCode > 0` 时只比数字，否则退化到点分版本 |
| `VersionCompare.compareDotted` | `static func compareDotted(_ lhs: String, _ rhs: String) -> Int` | `-1 / 0 / 1` | 逐段**数字**比较；非数字段退化为字符串比较 |
| `UpdateVersion` | `struct { versionCode: Int; versionName: String }` | 比较入参 | — |
| `ConfigFetcher` | `protocol { func fetch(_ url: URL) async throws -> Data }` | 配置下载 | 非 2xx 必须抛错，不要返回 `Data()` |
| `URLSessionConfigFetcher` | `init(session: URLSession = .shared, timeout: TimeInterval = 15)` | 默认实现 | 强制 `.reloadIgnoringLocalAndRemoteCacheData`；非 2xx → `UpdateCheckerError.fetchFailed("HTTP <code>")` |
| `CurrentVersionReader` | `protocol { var versionCode: Int; var versionName: String }` | 本机版本 | — |
| `BundleCurrentVersionReader` | `init(bundle: Bundle = .main)` | 默认实现 | `CFBundleVersion` 非数字 → `versionCode = 0`（于是退化到点分比较）；缺 key → `""` |
| `SkippedVersionStore` | `protocol { var skippedVersionCode: Int? }` | 跳过值存储 | — |
| `UserDefaultsSkippedVersionStore` | `init(defaults: UserDefaults = .standard, key: String = "io.sanato.appkit.update.skipped-version")` | 默认实现 | key 名与 Android 侧对齐，便于跨端排查 |
| `InMemorySkippedVersionStore` | `init(skippedVersionCode: Int? = nil)` | 测试用 | — |
| `AutoCheckPolicy` | `init(store: any AutoCheckStore = UserDefaultsAutoCheckStore(), calendar: Calendar = .current, now: @escaping () -> Date = Date.init)` | 一天一次规则 | 日历/时钟都注入，两条边界才可测 |
| `AutoCheckPolicy.shouldAutoCheck` | `func shouldAutoCheck(now: Date? = nil) -> Bool` | 规则本体 | 参数 `now` 覆盖闭包里的 `now` |
| `AutoCheckPolicy.markChecked` | `func markChecked(now: Date? = nil)` | 记录 | 写入的是 `yyyy-MM-dd` 字符串 |
| `AutoCheckStore` | `protocol { var lastAutoCheckDay: String? }` | 日历日存储 | 存的是**字符串**，不是时间戳 |
| `UserDefaultsAutoCheckStore` | `init(defaults: UserDefaults = .standard)` | 默认实现 | key = `last_auto_check_day` |
| `InMemoryAutoCheckStore` | `init(lastAutoCheckDay: String? = nil)` | 测试用 | — |
| `UpdateCheckerError` | `enum { malformedConfig(String); fetchFailed(String) }` | 失败原因 | `LocalizedError`，所以会原样出现在 `.error` 的文案里 |

`internal`（不是 API，但改代码时会碰到）：`UpdateConfig`（`Decodable`，CodingKeys `app_store_id` / `release_notes` / `minimum_os_version`）、`UpdateConfigParser.parse`、`UpdateInfo.isUsableAppStoreID`（"纯数字且 > 0"的唯一判据，解析器与 `storeURL` 共用它，所以"线上契约"和"URL 能不能拼"不会各说各话）、`AutoCheckPolicy.dayKey(for:)`。

## 不变量（改代码前必读）

1. **`check()` 永不抛。** 整条链（fetch → decode → 比较）都在 `do/catch` 里，`catch` 一律 `return .error(error.localizedDescription)`。违反的后果很直白：更新检查能崩掉一次冷启动，而这个模块存在的意义是"永不打扰启动"。
2. **先比 `versionCode`，只有当两侧都有正数 `versionCode` 时才用它。** 只要任一侧 `<= 0`，就必须退化到 `compareDotted`。混用顺序是 iOS 更新检查的经典 bug：`"1.10"` 会被字符串比较判成小于 `"1.9"`。`VersionCompareTests.testDottedComparisonIsNumericNotLexicographic` 就是守着这条。
3. **`compareDotted` 逐段比数字，非数字段才退字符串。** 段数不等时缺的段当 `"0"`（所以 `"1.0" == "1.0.0"`）。非纯数字的 `CFBundleVersion`（`"1.0-beta"`）**可以**比较，但结果只是"可预测"，不是"正确"——发布时别这么写。
4. **跳过某版本 = 跳过"该版本及更旧"。** `isSkipped` 的判据是 `!isNewer(remote: info.versionCode, current: skipped)`，即 `remote <= skipped` 时不提示。**严格更新**的版本仍然要提示（`testSkippedVersionSuppressesThatBuildButNotANewerOne`）。
5. **"跳过值"只认正整数。** 写入侧（`skipVersion`）忽略 `<= 0`；读取侧（`isSkipped`）把 `<= 0` 的历史值当成"没跳过"。理由：`0` 在这个模块里到处都是"没有可用版本号"（`BundleCurrentVersionReader` 对点分 `CFBundleVersion` 就返回 0），而 `isNewer` 对不可用数字一律回答 `false`——若把 `0` 当跳过值持久化，取反后就是"永远不再提示"，而 `skipVersion` 没有 unskip API 可救。
6. **跳过判断发生在比较之前。** 顺序是 `parse → isSkipped → 比较`，所以"远程版本用户已跳过、且远程也不比本机新"会返回 `.upToDate`，不会误报。
7. **节流键是本地日历日的 `yyyy-MM-dd` 字符串，不是时间差。** 于是：23:59 查过、00:01 还能查；设备时钟回拨也不会把检查锁死一整天。`dayKey` 是手写的 `String(format: "%04d-%02d-%02d")`，**不要**"顺手"换成 `DateFormatter`（locale/时区/性能都不需要它）。
8. **`AutoCheckPolicy` 只约束自动检查。** 用户手动点的 `check()` 不受节流影响——这是宿主的责任（决定调用前要不要先问 `shouldAutoCheck`），模块不替它判定"这次是谁点的"；`check()` 自己也**不会**去消耗自动检查预算。
9. **自动检查失败也照样 `markAutoChecked()`。** 否则失败会在每次启动重试一次，把"离线启动"变成"每次启动都打一次网络"。
10. **线上契约是宽松的，本地契约是严格的。** 解码允许未知字段（服务端加字段不该让老客户端崩），但 `app_store_id` 不是可用 id（空、非数字、`0`、带正负号、超长）或 `version_name` 为空会显式抛 `malformedConfig`；`versionCode` / `versionName` / `appStoreID` 是**非可选**的，缺 key 直接解码失败 → `.error`；类型不符（`"43"` 字符串、小数）也整份拒绝，不做强制转换。

## 最小用法（可直接复制）

```swift
import AppKitUpdateChecker
import Foundation

func wireUpdateCheck() async {
    // 生产：默认值就是全部生产实现。这里显式写出来，是为了让预发/测试能替换依赖。
    let checker = UpdateChecker(
        configURL: URL(string: "https://example.com/update.json")!,
        fetcher: URLSessionConfigFetcher(),
        currentVersionReader: BundleCurrentVersionReader(),
        skippedVersionStore: UserDefaultsSkippedVersionStore(),
        autoCheckPolicy: AutoCheckPolicy(store: UserDefaultsAutoCheckStore())
    )

    // ① 启动时的自动检查：一天最多一次，失败也标记，避免每次启动重试。
    if checker.shouldAutoCheck() {
        let result = await checker.check()
        checker.markAutoChecked()
        if case let .available(info) = result {
            print("prompt: \(info.versionName) force=\(info.force) \(info.storeURL?.absoluteString ?? "-")")
        }
    }

    // ② 用户手动点"检查更新"：绕过节流。
    let manual = await checker.check()
    switch manual {
    case let .available(info):
        // 真实 UI 在 FeatureUpdate 里；这里只是"用户点开 App Store"那一步
        _ = info.storeURL
    case .upToDate:
        break
    case let .error(message):
        print("update check failed (log only): \(message)")
    }

    // ③ 用户点"以后再说"。
    if case let .available(info) = manual {
        checker.skipVersion(info.versionCode)
    }
}
```

只测节流规则时不需要网络（`AutoCheckPolicyTests` / demo 都是这么写的）：

```swift
let store = InMemoryAutoCheckStore()
let policy = AutoCheckPolicy(store: store)
precondition(policy.shouldAutoCheck())      // 从没查过 → true
policy.markChecked()
precondition(!policy.shouldAutoCheck())     // 同一天 → false
```

## 常见坑 / 不要做

- **不要把 `configURL` 的 https 检查去掉。** `check()` 在发请求之前就拒绝非 `https`（含 `file://`、`http://`），返回 `.error`，不抛异常、不发起请求——和 Android 的 `UpdateUrlPolicy` 是同一条规则：明文配置在传输路径上就能被改，改完连 `versionCode` 都是自洽的。本地/内网调试要起 TLS。
- **不要改判断顺序成"先比字符串版本"。** 见不变量 2：`"1.10" > "1.9"` 只有数字逐段比才对。
- **不要给 `URLSessionConfigFetcher` 换成"允许缓存"的实现。** 配置文档每次发版都变，缓存住的那一份会让更新提示**永远不出现**——代码里为此写了 `.reloadIgnoringLocalAndRemoteCacheData`，自实现 `ConfigFetcher` 时也要照做。
- **不要在 `check()` 之外再包一层 `throws`。** `check()` 非抛是本模块最容易依赖的属性（宿主会在启动路径上调它）。
- **不要把 `.error` 的文案直接展示给用户。** 它是 `error.localizedDescription`（英文、含 `HTTP 500` 之类内部细节），UI 应该用自己的本地化文案。
- **不要在 `markAutoChecked()` 之前 `await` 一堆别的事**：先查先记，中途被挂起/进程被杀不会影响"今天已查"的事实。
- **不要把 `force` 当成本模块的保证。** 这里只透传；"不可取消"必须由 UI 实现，否则 `force` 就是个摆设。
- **不要用 `AutoCheckPolicy` 去节流手动检查。** 它没有"这是自动还是手动"的概念，混淆会让"设置页点一下没反应"变成 bug。
- **不要在 UI 里把 `storeURL` 当成非空。** 它对不可用的 `appStoreID` 返回 `nil`；`force` 提示的主要动作就是"跳商店"，所以宿主必须有兜底（比如把文档错误态呈现成"检查失败，请稍后重试"，而不是一个点了没反应的按钮）。
- **不要把"跳过"当成可以写 0 的字段。** `skipVersion(0)` 是 no-op；历史遗留在 store 里的 `0`/负数视为"没跳过"。见不变量 5。
- **不要用 `AutoCheckPolicy` 去节流手动检查。** 它没有"这是自动还是手动"的概念，混淆会让"设置页点一下没反应"变成 bug。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'VersionCompareTests'"              #  5 个：数字优先、点分数字、非数字段、退化路径
swift test   # 全量跑，按 suite 名 grep "Test Suite 'VersionCompareEdgeCaseTests'"      # 14 个：build 号压过矛盾的 versionName、相等不算更新、降级、两条比较器一致、单侧不可用才退化、字段缺失、负数/0、点分数字、尾零、前导零、预发布后缀、非数字段按文本、段内空格、空串最旧
swift test   # 全量跑，按 suite 名 grep "Test Suite 'UpdateCheckerTests'"               #  5 个：有新版、已最新、跳过语义、fetch 失败、坏 JSON
swift test   # 全量跑，按 suite 名 grep "Test Suite 'UpdateConfigParsingTests'"         # 19 个：逐字段解析、可选字段缺省、未知键忽略、首尾空白、每个必需字段缺失、字符串/小数 versionCode 拒绝、可选字段类型错拒绝整份、空 body、纯空白、HTML 错误页、截断 JSON、空/不可用 app_store_id、空 version_name、releaseNotes 原样透传、超大 releaseNotes、versionCode 0 退化、任意输入都返回结果
swift test   # 全量跑，按 suite 名 grep "Test Suite 'SkippedVersionContractTests'"      #  8 个：该版本及更旧被压、严格更新再提示、往返、后写覆盖先写、存的 0/负数不静音、非正值写入是 no-op、UserDefaults store 区分"从没跳过"与 0
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AutoCheckThrottleContractTests'"   # 11 个：手动检查不被节流、check() 不自耗预算、自动检查失败仍要标记、同日重复标记幂等、显式 instant 覆盖注入时钟、跨午夜、时钟回拨、换时区即换日、dayKey 双向零填充、UserDefaults store 往返、新建 policy 仍节流
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AutoCheckPolicyTests'"             #  6 个：首次、同日、跨午夜、时钟回拨、dayKey 填充、门面透传
```

成功判据：XCTest 输出 `Executed N tests, with 0 failures`。

- 测试文件：`Tests/AppKitUpdateCheckerTests/` 下 6 个（`UpdateTestSupport.swift` 提供 `CannedConfigFetcher` / `FixedVersionReader`）。注入点齐全，**没有一个用例碰真网络**。
- **没测到的**（改这些地方要自己补测试）：
  - `URLSessionConfigFetcher` 整体：非 2xx → `fetchFailed`、15s 超时、`.reloadIgnoringLocalAndRemoteCacheData`（没有 `URLProtocol` 桩）。
  - `BundleCurrentVersionReader`：`CFBundleVersion` 非数字 → 0、缺 key → `""`（只被注释引用，没有用假 `Bundle` 测）。
  - `dayKey` 在夏令时切换窗、非公历 `Calendar` 下的行为（测的是固定 `Asia/Shanghai` / 固定 instant）。
  - `minimumOSVersion` 的透传断言。
  - `UserDefaultsSkippedVersionStore` 的 `nil` 清理（写了 `nil` 要真的删 key）——只测了区分"从没跳过"与 0。
  - 注意：`UpdateCheckerTests` 里有几个用例**没传** `skippedVersionStore`，于是用了真 `UserDefaults.standard`。当前不互相污染（它们不写），但加用例时别在那里 `skipVersion`。

## 与 Android 的差异

1. **不下载、不校验、不安装**（平台强制；`../../docs/ios-architecture.md` 差异清单"故意不做"与 ADR 0017 §5）。对应地：`UpdateInfo` 是 `appStoreID` 而不是 `apkUrl` + `sha256`；没有 `UpdateDownloader` / `UpdateDownloadState` / `Sha256Verifier` / `showUpdateDialog` / 前台服务 / `FileProvider`。
2. **不读 `PackageManager`，读 `Bundle`**：`CurrentVersionReader` 抽走了"本机版本从哪来"，默认实现是 `CFBundleVersion`（`versionCode`）与 `CFBundleShortVersionString`（`versionName`）。
3. **必须有第二个比较器。** Android 的 `versionCode` 是单调 `Long`，一个比较器够用；Apple 的 `CFBundleVersion` 是字符串，所以多出 `compareDotted` 与"数字优先、退化时逐段比"的规则（`VersionCompare` 的注释里写了这是 iOS 特有的一条）。
4. **`ConfigFetcher` 是 `public`**（Android 侧是 `internal`）：Swift 的 `internal` 无法被同一个 package 里的测试 target 实现，而成接口就是为了可测。
5. **节流语义逐条对齐**，只是每个人实现方式不同：Android 用 `SharedPreferences` + `todayMillis`，iOS 用 `AutoCheckStore` 协议 + `yyyy-MM-dd` 字符串键。两侧都是"字符串相等"，不是时间差。
6. **少了两样 Android 有的东西**：没有"每个 app 一个静态 `CONFIG_URL`"的约定（那是 Android README 的发布流程，iOS 侧只接收 `configURL`），也没有 `UpdateChecker.showUpdateDialog` 这类一体化 UI。
