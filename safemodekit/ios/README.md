# AppKitSafeModeKit — 安全模式：进 app 先看到伪装网页，下拉长按 + 设备凭据才能进真实界面

> Android 对应：`:safemodekit`｜依赖（机检）：无（零内部依赖）｜谁依赖它：包内无（只有宿主组合根 `../../docs/examples/ios/Composition.swift` 用）

## 它做什么 / 不做什么

做**场景级**伪装 + 上锁：

1. 一个纯逻辑状态机 `SafeModeLockState`：冷启动即锁；退后台锁（或按宽限期）；锁屏锁；keep-alive 只推迟不取消；"外跳"放行一次。
2. 一个长的"按住才算数"手势判定 `HoldToUnlockDetector`（时间戳进、布尔出，不碰 UIKit）。
3. 一个门面 `SafeMode`：读写开关/时长（`SafeModeSettingsStore`）、串起 presenter（显示伪装页 / 卸下伪装页）与 authenticator（`LocalAuthentication` 验证设备主人）。
4. UIKit 侧现成的伪装页 `DecoyViewController`（无导航栏、无标题、无图标的 `WKWebView`）和 `UIKitSafeModeScenePresenter`。

**不做 / 做不到**：

- **不能换 app 图标。** iOS 没有 `activity-alias` 的等价物，运行时换图标不存在。Android 是"桌面图标变成浏览器"，iOS 只能是"进 app 先看到一张网页"。这是**能力上真实弱于 Android**，不要当 feature parity 宣传（`../../docs/ios-architecture.md` 差异清单第 6 条、ADR 0017 §5）。
- **不加密任何数据。** 它只挡界面；被 root/jailbreak、被调试、被取证读盘时没有保护作用（与 Android 同一句免责声明）。
- **不提供设置页 UI。** 开关、时长档位要宿主自己画；模块只给 `SafeModeDefaults.*OptionsMillis` 和 `enableExplanation`。
- **不做"只认某一根手指"。** `LocalAuthentication` 只回成功/失败。
- **不 install 任何 URL Scheme / 不处理深链。** 锁定状态下的深链要宿主自己拦回伪装页。
- **不检测锁屏。** `onScreenOff()` 是宿主喂进来的（iOS 没有 `ACTION_SCREEN_OFF`）。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `SafeMode` | `final class`，`static let shared`，`init(settings: any SafeModeSettingsStore = UserDefaultsSafeModeSettingsStore(), config: SafeModeConfig = .default)` | 门面 | 进程级：一个锁状态、一个伪装页、一份设置。**不是 `@MainActor`、没有锁**——只能从主线程调（所有调用点都是场景生命周期回调） |
| `SafeMode.install` | `func install(presenter: any SafeModeScenePresenter, authenticator: any SafeModeAuthenticator, config: SafeModeConfig? = nil)` | 接线 | 必须在第一个场景构建**之前**调；**只调一次**（重复调会新建 `lockState` 并重新上锁） |
| `SafeMode.effectiveConfig` | `var effectiveConfig: SafeModeConfig { get }` | 设置覆盖默认值后的最终配置 | `keepAliveWhile` 只来自 `config`（设置里没有这一项） |
| `SafeMode.isEnabled` | `var isEnabled: Bool { get set }` | 开关 | 置 `true` 立即 `lockNow()` + 显示伪装页；置 `false` 立即解锁 + 卸下伪装页 |
| `SafeMode.holdDurationMillis` | `var Int { get set }` | 长按时长 | 设置里有值就用设置，否则用 `config` |
| `SafeMode.gracePeriodMillis` | `var Int { get set }` | 退后台宽限期 | `0` = 立即锁 |
| `SafeMode.isLockOnScreenOff` | `var Bool { get set }` | 锁屏是否立刻锁 | 默认 `true` |
| `SafeMode.isLocked` | `var isLocked: Bool { get }` | 当前是否锁着 | 冷启动恒为 `true` |
| `SafeMode.requestUnlock` | `@discardableResult func requestUnlock(reason: String = "Unlock app") async -> Bool` | 长按手势完成后的入口：验证 + 解锁 | 未启用时直接返回 `true`；**没有 authenticator 或 `canAuthenticate == false` 时永远返回 `false`**（见"常见坑"） |
| `SafeMode.onSceneBackgrounded` | `func onSceneBackgrounded()` | 场景进后台 | 未启用时什么都不做；keep-alive 生效时只登记时间 |
| `SafeMode.onSceneForegrounded` | `func onSceneForegrounded()` | 场景回前台 | 宽限期到了才锁；keep-alive 期间回来 = 那次离开没发生 |
| `SafeMode.onSceneResumed` | `func onSceneResumed()` | 场景 resume | 作废"外跳"放行（**不看 `isEnabled`**） |
| `SafeMode.onKeepAliveEnded` | `func onKeepAliveEnded()` | keep-alive 条件变 `false` | 宿主**必须**调，否则一直停在解锁状态 |
| `SafeMode.onScreenOff` | `func onScreenOff()` | 宿主喂"锁屏了" | 只有 `isLockOnScreenOff` 为真才锁 |
| `SafeMode.allowExternalTrip` | `func allowExternalTrip()` | 外跳（分享/外部播放器/选文件）前调 | 锁定时调用是 no-op；5 秒内没真离开就作废 |
| `SafeMode.shouldMaskRealContent` | `var shouldMaskRealContent: Bool { get }` | 截图/多任务缩略图遮罩 | `isEnabled && isLocked` |
| `SafeMode.enableExplanation` | `var enableExplanation: String` | 开启前说明文案 | 含当前长按时长；宽限期 0 与 >0 的措辞不同 |
| `SafeModeConfig` | `struct`：`decoyURL: URL`、`holdDurationMillis: Int`、`gracePeriodMillis: Int`、`lockOnScreenOff: Bool`、`keepAliveWhile: () -> Bool`；`static let default` | 默认配置 | 两个时长都 `max(0, ...)`；`keepAliveWhile` 必须是纯内存判断 |
| `SafeModeDefaults` | `holdDurationMillis = 1_500`、`gracePeriodMillis = 0`、`holdDurationOptionsMillis = [500, 1000, 1500, 2000, 3000]`、`gracePeriodOptionsMillis = [0, 15_000, 30_000, 60_000, 300_000]` | 默认值与设置页档位 | 档位与 Android 的**不一致**，见"与 Android 的差异" |
| `SafeModeSettingsStore` | `protocol { var isEnabled: Bool; var holdDurationMillis: Int?; var gracePeriodMillis: Int?; var lockOnScreenOff: Bool? }` | 设置持久化 | `nil` = "没设过，用 config" |
| `UserDefaultsSafeModeSettingsStore` | `init(defaults: UserDefaults = .standard, prefix: String = "io.sanato.appkit.safemode")` | 默认实现 | 键：`.enabled` / `.hold-ms` / `.grace-ms` / `.lock-on-screen-off` |
| `InMemorySafeModeSettingsStore` | `init()` | 测试用 | — |
| `SafeModeLockState` | `final class`，`static let tripMaxMillis = 600_000`、`tripArmMillis = 5_000`、`private(set) var isLocked`，`init(graceMillis: @escaping () -> Int = { 0 }, now: @escaping () -> Int = { uptime*1000 })` | **纯逻辑状态机** | 时钟注入；`graceMillis` 每次判定都重新读（设置改了立即生效） |
| `SafeModeLockState` 方法 | `unlock()`、`allowExternalTrip()`、`beginAuthentication()`、`endAuthentication()`、`onAppBackgrounded() -> Bool`、`onAppForegrounded() -> Bool`、`onSceneResumed()`、`postponeBackground()`、`cancelPostponedBackground()`、`onKeepAliveEnded() -> Bool`、`onScreenOff(lockImmediately: Bool = true) -> Bool`、`@discardableResult lockNow() -> Bool` | 状态迁移 | 返回值 = "这次调用锁上了吗"（调用方据此决定是否弹伪装页） |
| `HoldToUnlockDetector` | `struct`，`init(requiredMillis: Int = SafeModeDefaults.holdDurationMillis)`；`begin(at:) -> Bool`、`update(at:) -> Bool`、`cancel()`、`progress(at:) -> Double` | 手势判定（毫秒时间戳进） | `update` 返回 `true` 的那一次会**自动重置**（一次手势只解锁一次） |
| `SafeModeAuthenticator` | `protocol { var canAuthenticate: Bool { get }; func authenticate(reason: String) async -> SafeModeAuthResult }` | 设备主人验证 | — |
| `SafeModeAuthResult` | `enum { succeeded; failed(String); cancelled; unavailable(String) }` | 验证结果 | — |
| `LocalAuthenticationSafeModeAuthenticator` | `init(policy: LAPolicy = .deviceOwnerAuthentication)` | 生产实现 | `canImport(LocalAuthentication)` 之外的分支：`canAuthenticate = false`、`authenticate` 回 `.unavailable`（**拒绝，不假装成功**） |
| `AlwaysSucceedingAuthenticator` | `init()` | **只给测试/模拟器** | 用它就没有锁 |
| `SafeModeScenePresenter` | `protocol { func showDecoy(_ config: SafeModeConfig); func showRealContent(); var isShowingDecoy: Bool { get } }` | 伪装页接缝 | 实现必须幂等：重复 `showDecoy` 不能叠出两层 |
| `RecordingSafeModeScenePresenter` | `init()`；`var recorded: [String]` | 非 UIKit 宿主/测试的默认实现 | 只记录，不显示 |
| `DecoyViewController` | `init(config: SafeModeConfig)`（**仅 `canImport(UIKit)`**） | 全屏 `WKWebView` 伪装页 | 无返回按钮/标题/品牌 |
| `UIKitSafeModeScenePresenter` | `init(hostViewController: UIViewController, makeRoot: @escaping (UIViewController) -> UIViewController = { $0 })`（**仅 `canImport(UIKit)`**） | 真的把伪装页 present 出来 | `.fullScreen`、无动画；`hostViewController` 是弱引用 |

## 不变量（改代码前必读）

1. **初始状态是锁死的。** `SafeModeLockState.isLocked` 初值 `true`；`SafeMode.init` 里给的是 `graceMillis: { 0 }`。于是"冷启动一定先看到伪装页"，不存在"还没判断完就漏出真实 UI"的窗口。`install()` 在 `isEnabled` 为真时还会再 `lockNow()` 一次。
2. **宽限期为 0 时退后台立即锁；> 0 时只登记时间，回来再判。** `onAppBackgrounded` 返回 `false` 且记住 `backgroundedAt`；`onAppForegrounded` 里 `now - leftAt >= grace` 才锁（`>=`，不是 `>`）。所以"离开 0 秒就回来"在 `grace > 0` 时不解锁也不锁——本来就没锁。
3. **外跳放行一次、且限时。** `allowExternalTrip()` 只在**未锁**时生效；随后 `onAppBackgrounded` 若发现 `now - tripStart <= 5s` 就**不算退后台**；真正回来时按 `now - tripStart > max(10min, grace)` 判断过期。放行会在 `onAppForegrounded` / `onSceneResumed` / `lockNow` 处被清掉，不会"留到下一次按 Home"。
4. **验证中的退后台不算退后台。** `beginAuthentication()` 期间 `onAppBackgrounded` 直接返回 `false`（系统凭据面板可能让用户停几分钟，5 秒的外跳窗口在这里没有意义）。`lockNow()` 会一并清掉 `authenticating`。
5. **keep-alive 只推迟判断，不取消判断。** `postponeBackground()` 只在未锁时记 `backgroundedAt`；keep-alive 期间回前台调 `cancelPostponedBackground()`（那次离开视为没发生）；条件变 `false` 后宿主必须调 `onKeepAliveEnded()`，它按宽限期规则把锁补上。**漏调 = 永远不停在解锁状态**（这是宿主侧最容易犯的错，`SafeModeConfig.keepAliveWhile` 的注释里写死了）。
6. **`SafeModeLockState` 是纯逻辑 + 注入时钟。** 里面不许出现 `Date()`、不许读 `UserDefaults`（`graceMillis` 是闭包，由门面喂当前设置）。这是这个模块唯一能全矩阵单测的原因——Android 侧同一个类也是 `internal` 就是为此。
7. **锁屏锁优先于一切。** `onScreenOff` 走 `lockNow()`，会作废外跳放行、宽限期与进行中的验证。`isLockOnScreenOff == false` 时什么都不做（等于按普通退后台处理）。
8. **`requestUnlock` 的三段短路：** 未启用 → `true`（调用方不必先查开关）；没有 authenticator 或 `canAuthenticate == false` → `false`，且**不改动锁状态**（既不解锁、也不额外上锁）；验证失败/取消/不可用 → `false`，维持锁定。
9. **`SafeMode` 没有线程安全保护。** 所有状态（`lockState`、`presenter`、`config`、`keepAlive`）都是普通属性：只在主线程调用它。

## 最小用法（可直接复制）

宿主侧接线（`#if canImport(UIKit)` 的那半用真的伪装页；非 UIKit 宿主用 `RecordingSafeModeScenePresenter`）：

```swift
import AppKitSafeModeKit
import Foundation

// ① 组合根里，在第一个场景构建之前接线。presenter / authenticator 由宿主提供。
let safeMode = SafeMode(settings: UserDefaultsSafeModeSettingsStore())
let presenter = RecordingSafeModeScenePresenter()                 // UIKit 宿主换成 UIKitSafeModeScenePresenter
let authenticator = LocalAuthenticationSafeModeAuthenticator()     // 真实实现；测试用 AlwaysSucceedingAuthenticator
safeMode.install(presenter: presenter, authenticator: authenticator)

// ② 场景生命周期。三个入口一一对应（SwiftUI 用 .onChange(of: scenePhase)）。
@MainActor
func handleScenePhase(isBackground: Bool) {
    if isBackground { safeMode.onSceneBackgrounded() } else { safeMode.onSceneForegrounded() }
}

// ③ 伪装页上的"下拉长按"手势：自己喂毫秒时间戳。
func feedHoldGesture() async {
    var detector = HoldToUnlockDetector(requiredMillis: safeMode.holdDurationMillis)
    _ = detector.begin(at: 0)                 // 拉到触发点并按住
    if detector.update(at: 1_600) {           // 满时长
        let unlocked = await safeMode.requestUnlock(reason: "Unlock app")
        if !unlocked { /* 静默留在伪装页，不给任何提示 */ }
    }
}

// ④ 任何"跳出 app 还会回来"的地方（分享、外部播放器、选文件）之前。
func beforeShare() {
    safeMode.allowExternalTrip()
}
```

只测状态机（`SafeModeLockStateTests` 就是这么写的，完全不碰 UIKit/IO）：

```swift
var now = 0
let state = SafeModeLockState(graceMillis: { 5_000 }, now: { now })
precondition(state.isLocked)                       // 冷启动就是锁的
state.unlock()
precondition(!state.isLocked)
now = 1_000
precondition(state.onAppBackgrounded() == false)   // 有宽限期：只登记时间
now = 7_000
precondition(state.onAppForegrounded() == true)    // 超过宽限期 → 锁上
```

## 常见坑 / 不要做

- **不要只调 `install()` 的其中一半。** `isEnabled == true` 但没有 authenticator 时，`requestUnlock` 会**永远返回 `false`**，而 `isLocked`/`shouldMaskRealContent` 一直是 `true`——这正是"把用户锁在外面"。要么两边都给，要么在不启用安全模式时根本不接线。
- **不要重复调 `install()`。** 它会新建一个 `lockState`（初值锁死），已经解锁的会话会被悄悄重新上锁，伪装页也会再弹一次。
- **不要同时用 `SafeMode.shared` 和组合根自己 `new` 的实例。** 两个实例各有自己的锁状态，但共享同一份 `UserDefaults` 设置——症状是"开关是开的，但有的入口不解锁"。
- **不要忘记 `onKeepAliveEnded()`。** 视频暂停/放完时宿主必须回调，否则宽限期永远不结束（Android README 的 keep-alive 一节是同一句话）。
- **不要在 `keepAliveWhile` 里做 IO。** 它只在生命周期回调里被同步调用，一次磁盘/网络访问就能把切后台拖慢到系统超时。
- **不要让 `presenter.showDecoy` 叠加多层。** `UIKitSafeModeScenePresenter` 里有 `presented == nil` 的守卫；自己实现时也要有，否则锁两次会 present 两层，解锁只卸掉一层。
- **不要在 `requestUnlock` 之外自己调 `lockState.unlock()`。** 门面还要负责 `presenter.showRealContent()`；绕过门面会出现"锁状态解了但伪装页还在"。
- **不要把 `decoyURL` 交给非 web scheme。** ⚠️ 见下节"已知缺口"——注释声称只允许 `https`/`http`，但实现**没有**校验。
- **不要在 `onScreenOff()` 之外自己调 `lockNow()`**：那样会绕过 `isLockOnScreenOff` 设置，用户在设置里关掉"锁屏上锁"也会被锁。

### 已知缺口（改代码时留意）

- ⚠️ `SafeModeConfig.decoyURL` 的注释写"`https`/`http` only"，但 `init` 只做了时长钳位，**没有任何 scheme 校验**（全模块没有 `url.scheme` 的检查）。现在是"文档比实现严格"。
- ⚠️ **没有 `canAuthenticate` 门面。** Android 有 `SafeMode.canAuthenticate(context)`，宿主的设置页据此禁止在"没设锁屏密码"的设备上开启。iOS 的 `SafeMode` 没有暴露它，宿主得自己拿一个 `LocalAuthenticationSafeModeAuthenticator().canAuthenticate` 去判——这正好是"忘了判就锁死自己"的那一步。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'SafeModeLockStateTests'"    # 10 个：初值/无宽限期/宽限期/外跳/验证中/锁屏/keep-alive/lockNow
swift test   # 全量跑，按 suite 名 grep "Test Suite 'HoldToUnlockDetectorTests'" # 4 个：时长不足、够时长只解一次、重复 begin、progress 钳位
swift test   # 全量跑，按 suite 名 grep "Test Suite 'SafeModeControllerTests'"   # 5 个：启用→伪装→解锁、未启用短路、验证失败仍锁、设置覆盖 config、说明文案
```

成功判据：`Executed N tests, with 0 failures`。

- 测试文件：`Tests/AppKitSafeModeKitTests/SafeModeTests.swift`（三个类都在里面）。`AlwaysFailingAuthenticator` 是测试内私有类型。
- **没测到的**：
  - `SafeMode.onSceneBackgrounded`/`onSceneForegrounded`/`onKeepAliveEnded`/`onScreenOff` 这一层门面方法（只测了 `SafeModeLockState` 的对应方法 + `isEnabled`/`requestUnlock` 的开与关）。**"门面把 presenter 调对了几次"没有断言**——`RecordingSafeModeScenePresenter.recorded` 目前只被间接用过。
  - `SafeMode.shared`（单例本身），以及与 `UserDefaultsSafeModeSettingsStore` 的往返。
  - `LocalAuthenticationSafeModeAuthenticator`：只能在模拟器/真机上验（macOS 宿主走的是 `#else` 分支）。
  - `DecoyViewController` / `UIKitSafeModeScenePresenter`：整个 `#if canImport(UIKit)` 分支在 macOS 宿主上不参与编译。
  - `onSceneResumed` 与外跳放行的交互（只有 `SafeModeLockState` 层面的外跳测试）。

## 与 Android 的差异

1. **图标伪装做不到**（平台强制）：Android 换 `activity-alias`，iOS 只能场景级伪装 + 进 app 先看网页。`../../docs/ios-architecture.md` 差异清单第 6 条、ADR 0017 §5。
2. **伪装页在 iOS 上是 `WKWebView` 的独立 VC**（`DecoyViewController`），Android 是 `DecoyActivity`。两者都不带 app chrome。
3. **`SafeMode` 是"可 `init` 的类 + `shared` 单例"**，Android 是纯 `object`。多实例不共享锁状态（见"常见坑"）。
4. **验证接口是一个协议 + 两种实现**，Android 直接调 `BiometricPrompt`，且**只在 API < 30 时**标记 `beginAuthentication`（系统确认凭据页会 stop 掉 app）；iOS 一律标记——`LocalAuthentication` 的面板不会把 app 送进后台，标记在这里是正确的一侧。
5. ⚠️ **默认长按时长与档位和 Android 不一致**：iOS `SafeModeDefaults.holdDurationMillis = 1_500`（注释写"Defaults to the Android default"，但 Android 侧默认是 **800ms**，1.4.0 之前是 1200）；`holdDurationOptionsMillis` 的注释声称"matching Android's `HOLD_DURATION_OPTIONS_MS`"，实际 Android 是 `[300, 500, 800, 1200, 1500, 2000, 3000]`，iOS 是 `[500, 1000, 1500, 2000, 3000]`；宽限期档位 Android 是 `[0, 30s, 1min, 5min, 15min, 30min]`，iOS 是 `[0, 15s, 30s, 60s, 300s]`。另外 Android 把时长夹在 300–5000ms、宽限期夹在 0–30min，iOS 只做 `max(0, ...)`。**要对齐就改代码并同步这条差异；不要只改注释。**
6. **没有 `formatSeconds` / `formatGracePeriod` 文案工具**，只有 `enableExplanation`（且不接受 decoy 名称参数，Android 的 `enableExplanation(context, decoyLabel)` 接受）。
7. **没有 `isDecoy(activity)`**：iOS 用 `presenter.isShowingDecoy`，语义等价但位置不同。
8. **没有 `killProcessOnEnable`**、没有 `onKeepAliveRequiredChanged`（改名 `onKeepAliveEnded`）、没有 `setEnabled` 之外的入口校正（iOS 没有桌面入口可校正）。
