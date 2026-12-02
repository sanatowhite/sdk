# :safemodekit

## 这是什么 / 不是什么

**安全模式（伪装启动页）**：开启后，App 的桌面图标换成一个伪装入口（比如「浏览器」），打开看到的是一个普通网页（默认百度首页）。只有做出**暗号手势**并通过**指纹/人脸或锁屏密码**验证，才会进入 App 的真实首页。App 退到后台（默认立即，可设宽限期）或手机锁屏（默认开启，可关），就自动重新上锁。

防的是两类场景：
- 别人拿到已解锁的手机后随手点开 App。
- 有人当面让你打开 App 看看。

发布坐标 `com.github.sanatowhite.sdk:safemodekit:<version>`。零内部模块依赖，只依赖 AndroidX（`biometric` / `appcompat` / `swiperefreshlayout`），纯 View 实现，不需要 Compose、Hilt 或任何 DI 框架。minSdk 24。

宿主要求：调用 `SafeMode.authenticate(...)` 的页面（通常是设置页）必须是 `FragmentActivity`（`AppCompatActivity` 即可）——这是 `androidx.biometric` 的要求。纯 Compose 的 App 把承载设置页的 Activity 从 `ComponentActivity` 换成 `AppCompatActivity`/`FragmentActivity` 即可，Compose 照常使用。

**不是**：
- **不能只认某一根手指。** Android 的 `BiometricPrompt` 只返回「成功/失败」，不告诉 App 是哪一根手指，所以手机上录入的任何指纹都能通过。真正的门槛是「暗号 + 验证」两道。
- **不是加密。** 它只挡住界面，不加密 App 的数据。被 root、被 adb 调试、被取证工具读盘时没有任何保护作用。
- **不提供设置页 UI。** 开关、时长选择要宿主自己画（每个 App 的设置页风格不同），SDK 只提供 API 和一段现成的说明文案。
- **不提供伪装图标和名称。** 由宿主自己准备，SDK 不模仿任何真实品牌。

## 独立引入

```groovy
// settings.gradle 加 JitPack 仓库
dependencyResolutionManagement {
    repositories {
        maven { url 'https://jitpack.io' }
    }
}
```

```groovy
dependencies {
    implementation 'com.github.sanatowhite.sdk:safemodekit:1.4.0'
}
```

## 使用说明（给最终用户看的行为）

| 场景 | 行为 |
|---|---|
| 开启安全模式 | 先验证身份 → 确认说明 → 桌面图标变成伪装入口，**App 立即关闭回到桌面**，之后只能从伪装入口进。部分桌面会把图标从主屏幕移走，需要在应用列表里重新拖回来。 |
| 打开伪装入口 | 显示伪装网页，表现和普通浏览器一样：能刷新、能点链接、返回键回退网页历史、能截屏。唤起其他 App 的链接（如 `baiduboxapp://`、`intent://`）会被静默拦截。 |
| 暗号 | 在网页**顶部**往下拉，拉过刷新触发点（和正常下拉刷新的距离一样）后**按住不松手**，满设定时长（默认 0.8 秒）时手机轻震一下并立刻弹出「验证身份」（不用等松手）。只拉过触发点就松手的普通下拉刷新不会触发。 |
| 松手太早 | 只是一次普通刷新，什么都不弹。 |
| 往回推到触发点以下 / 第二根手指按下 | 本次计时作废。 |
| 验证失败或取消 | 静默留在伪装页，没有任何提示。 |
| 设备既没录指纹也没设锁屏密码 | 只凭暗号放行（避免把用户锁在外面）；这种设备上宿主应禁止**开启**安全模式。 |
| 按 Home / 切到别的 App | 宽限期为 0（默认）时立即上锁，所有真实页面被关闭；回来看到的是伪装页。设了宽限期（`setGracePeriodMs`）则页面保留，离开 ≥ 宽限期后回来才跳回伪装页；离开期间进程被杀一律上锁。 |
| 锁屏 | `isLockOnScreenOff` 为 true（默认）时立即上锁，外跳放行和宽限期一并作废；为 false 时按普通退后台处理（适用宽限期）。 |
| 分享、用外部播放器打开、系统选文件等 | 宿主在跳出前调用了 `allowExternalTrip()` 的，10 分钟（宽限期更长时按宽限期）内回来不上锁。 |
| 通知 / 深链直达真实页面 | 锁定状态下被拦回伪装页。 |
| 关闭安全模式 | 先验证身份 → 桌面图标恢复。 |

**副作用**：上锁时会 `finish()` 所有真实页面，所以后台播放、息屏播放这类依赖页面存活的功能会随之停止。前台服务（下载等）不受影响。

如果宿主确实需要"安全模式下也能锁屏持续播放"，用 [keep-alive](#keep-alive播放中途不锁屏) 声明：只要宿主说"现在还在放"，锁屏和退后台都只推迟、不关页面；播放一停就必须回调 SDK 补上锁。

## keep-alive：播放中途不锁屏

默认规则是"锁屏/退后台就 `finish()` 所有真实页面"。这对视频播放是致命的：用户明明打开了
"允许后台播放"，一锁屏播放页就被关掉，声音和画面一起没了。

宿主可以在 [SafeModeConfig] 里给出一个纯内存判断：

```kotlin
SafeMode.install(
    this,
    SafeModeConfig(
        /* homeActivity / alias / decoyUrl / killProcessOnEnable 照旧 */
        keepAliveWhile = { PlaybackState.somePlayerIsPlaying() },
    ),
)
```

- 返回 `true` 期间：锁屏**不上锁**（也不关页面），退后台只登记时间、不关页面；
  宽限期内回到前台照常不上锁。
- 返回 `false` 之后，宿主**必须**调用一次 `SafeMode.onKeepAliveRequiredChanged(context)`：
  如果此时 App 在后台，SDK 会按宽限期规则把这次上锁补上（宽限期为 0 就立刻锁）。
  不调用的话 App 会一直停在解锁状态。
- 判断函数只会在系统生命周期回调里被调用，**不要做磁盘/网络 IO**；一条静态布尔量即可。
- 这个能力不会削弱"密码/指纹验证"这道门：进程被杀、手动上锁、从通知直达真实页面等路径
  仍然一律回到伪装页。

## 安全边界：三条不能靠"记住"的规则

这三条现在都有代码或资源兜着，不再只是文档里的一句话。

### 1. 设备无法验证身份时，`setEnabled(true)` 会被拒绝

`SafeMode.setEnabled(context, true)` 在 `KeyguardManager.isDeviceSecure == false` 且没有
录入生物识别时**直接返回、不写入偏好**，并打一条 `Log.w`。理由很直接：这种设备上唯一
的进门方式就是"在伪装页顶部按住 0.8 秒"，而那个动作任何拿到手机的人都会做 —— 那不叫锁。

- 关掉永远允许（否则用户删掉锁屏后会被困在伪装页里）。
- 想在 UI 里解释原因，先问 `SafeMode.canEnable(context)`。
- 判定逻辑是纯函数 `EnablePolicy.allows(enabled, canAuthenticate)`，有 4 行真值表测试。

### 2. 伪装页的 URL 只接受 http/https

`SafeModeConfig.decoyUrl` 在**使用点**再校验一次（`DecoyUrl.isAllowed`），`file://`、
`content://`、`javascript:`、`data:`、`https:example.com`（缺 `//` 的相对引用）全部拒绝，
拒绝时不加载任何页面。WebView 另外显式关掉 `allowFileAccess` / `allowContentAccess` /
`allowFileAccessFromFileURLs` / `allowUniversalAccessFromFileURLs` —— 这几个在旧 targetSdk
上默认是开的。

### 3. 最近任务里的名字必须是"伪装入口的名字"

`SafeModeGate.redirectToDecoy()` 用**显式组件**启动 `DecoyActivity`，**不经过**宿主配的
`activity-alias`，所以 alias 上的 `android:label` / `android:icon` 在那条路径上不生效。
结果是：多任务卡片显示**真实 App 名 + 真实图标**，旁边却是浏览器页面 —— 伪装恰恰在它
存在的那一刻失效。

SDK 现在给 `DecoyActivity` 配了 `android:label="@string/appkit_safemode_decoy_label"`
（中/英各一份，默认"浏览器 / Browser"）。**宿主应当在自己的 `values-<lang>` 里覆盖它**，
写成跟你伪装入口一致的名称。图标在显式组件路径上无法用资源替换，这是当前实现的已知限制。

### 历史任务缩略图

`DecoyActivity` 在 API 33+ 调 `setRecentsScreenshotEnabled(false)`，不让伪装页进入缩略图。
**但宿主自己的真实页面拦不住** —— 系统在 `finish()` 转场时可能已经抓过图。要彻底避免
"交还手机后对方在多任务里看到刚才那一屏"，宿主需要给真实 Activity 加
`WindowManager.LayoutParams.FLAG_SECURE`（可在 `SafeMode.install` 之后用
`registerActivityLifecycleCallbacks` 统一加，`isDecoy` 为 false 时才加）。

### 覆盖缺口（没有测试的部分）

`SafeMode.canEnable` 需要真实 `KeyguardManager`，而 `:safemodekit` 刻意不引入 Robolectric
（纯逻辑可离线测是这个模块的设计前提）。因此**只有判定函数**被测试覆盖，"读设备状态"
那一层没有。清单文件里的 `android:label` 同样没有自动化断言 —— 它需要一个能解析
合并后 manifest 的测试，属于 Robolectric/仪器测试范畴。

## 从宿主驱动并断言锁状态（测试 / 能力矩阵用）

`SafeMode` 是 Android 侧的**门面**：它持有进程内唯一实例、把生命周期回调翻译成状态机事件。
规则本身在 `SafeModeLockState` 和 `HoldToUnlockDetector` 里，两者都是**公开的纯逻辑**——
不碰 Android、时间从参数进来，所以宿主（或能力矩阵 demo）可以直接构造它们、喂时钟、断言跳变，
不用去戳 `SafeMode` 赌运气。

```kotlin
var now = 0L
val graceMs = 60_000L
val lock = SafeModeLockState(graceMs = { graceMs }, now = { now })

check(lock.isLocked)          // 冷启动/进程被杀后一定是锁着的
lock.unlock()
check(!lock.onAppBackgrounded())          // 宽限期内退后台：只记时间，不锁
now += graceMs - 1
check(!lock.onAppForegrounded())          // 差 1ms 回来：仍然解锁
now += graceMs
check(lock.onAppForegrounded())           // 超过宽限期回来：锁上，调用方应跳回伪装页

val hold = HoldToUnlockDetector(triggerPx = 128f, holdMs = 1_500L)
hold.onDown(atTop = true, y = 0f, t = 0L)
hold.onMove(y = 300f, t = 100L)           // 越过触发点，开始计时
check(!hold.consumeIfSatisfied(1_599L))
check(hold.consumeIfSatisfied(1_600L))    // 到点即触发，手指还按着
check(!hold.consumeIfSatisfied(1_601L))   // 同一次手势不会再触发第二次
```

几条要知道的边界：

- **你构造的是自己的实例**，不是 `SafeMode` 内部那个（那个归 `SafeModeGate` 私有持有）。
  想断言"真实运行时的状态"要用上面这套自己复现，这正是这两个类存在的意义。
- `graceMs` 是**每次判定都重新读**的 lambda：宿主可以在 App 在后台时改宽限期，回来时按新值判。
- `now` 必须是单调时钟（生产是 `SystemClock.elapsedRealtime()`）。它只做比较和相减，从不持久化——
  所以进程被杀后必然回到"已锁"。
- 外跳放行的两个窗口是公开常量：`SafeModeLockState.TRIP_ARM_MS`（登记后必须在这个时间内真的
  离开，否则作废）和 `SafeModeLockState.TRIP_MAX_MS`（放行上限，宽限期更长时按宽限期）。

## AI 接入指南（可直接执行）

**要不要用这个模块**：想让 App 在桌面上伪装成别的东西、打开先看到一个无害页面时用。只想给某个页面加指纹锁，直接用 `androidx.biometric` 就够了，不需要这个模块。

**接入步骤**：

1. **准备伪装图标和名称**（宿主资源），例如 `@mipmap/ic_launcher_decoy`、`@string/decoy_label`（「浏览器」）。

2. **manifest**：去掉首页 Activity 自己的 `LAUNCHER` intent-filter，改由两个 `activity-alias` 提供桌面入口。alias 的 `android:name` 按宿主 **namespace** 拼（不是 applicationId）：

   ```xml
   <activity android:name=".ui.MainActivity" android:exported="true" />

   <activity-alias
       android:name=".LauncherReal"
       android:enabled="true"
       android:exported="true"
       android:targetActivity=".ui.MainActivity">
       <intent-filter>
           <action android:name="android.intent.action.MAIN" />
           <category android:name="android.intent.category.LAUNCHER" />
       </intent-filter>
   </activity-alias>

   <activity-alias
       android:name=".LauncherDecoy"
       android:enabled="false"
       android:exported="true"
       android:icon="@mipmap/ic_launcher_decoy"
       android:roundIcon="@mipmap/ic_launcher_decoy"
       android:label="@string/decoy_label"
       android:targetActivity="io.sanato.appkit.safemode.DecoyActivity">
       <intent-filter>
           <action android:name="android.intent.action.MAIN" />
           <category android:name="android.intent.category.LAUNCHER" />
       </intent-filter>
   </activity-alias>
   ```
   `DecoyActivity` 本身由 SDK 的 manifest 声明，宿主不用再写。

3. **Application.onCreate()** 里调用一次：

   ```kotlin
   SafeMode.install(
       this,
       SafeModeConfig(
           homeActivity = MainActivity::class.java,
           realLauncherAlias = "com.example.app.LauncherReal",   // namespace + alias 名
           decoyLauncherAlias = "com.example.app.LauncherDecoy",
           // decoyUrl = "https://m.baidu.com",                  // 可选，默认就是这个
           // killProcessOnEnable = true,                        // 可选：开启后直接结束进程（默认只关闭页面）
       ),
   )
   ```
   如果宿主对所有 Activity 统一加了 `FLAG_SECURE`，用 `SafeMode.isDecoy(activity)` 跳过伪装页——伪装页不能截屏、最近任务里没有缩略图，本身就是破绽。

4. **外跳调用点**：凡是 App 主动跳到外部、而且用户还要回来的地方，在 `startActivity` 之前调用 `SafeMode.allowExternalTrip()`：分享、外部播放器、系统选文件/选图、安装更新等。漏了的话，用户回来会被锁住重新验证（安全，只是麻烦）。

5. **设置页**（示例，按宿主自己的 UI 改）：

   ```kotlin
   // 开关
   fun onToggle(enable: Boolean) {
       if (enable && !SafeMode.canAuthenticate(this)) return // 提示用户先设锁屏密码
       val apply = {
           if (enable) {
               AlertDialog.Builder(this)
                   .setTitle("开启安全模式")
                   .setMessage(SafeMode.enableExplanation(this, getString(R.string.decoy_label)))
                   .setNegativeButton("取消", null)
                   .setPositiveButton("开启") { _, _ -> SafeMode.setEnabled(this, true) }
                   .show()
           } else {
               SafeMode.setEnabled(this, false)
           }
       }
       if (SafeMode.canAuthenticate(this)) SafeMode.authenticate(this, onSuccess = apply) else apply()
   }

   // 暗号按住时长
   val options = SafeMode.HOLD_DURATION_OPTIONS_MS
   val labels = options.map { "${SafeMode.formatSeconds(it)} 秒" }.toTypedArray()
   AlertDialog.Builder(this)
       .setTitle("暗号按住时长")
       .setSingleChoiceItems(labels, options.indexOf(SafeMode.holdDurationMs(this))) { dialog, which ->
           SafeMode.setHoldDurationMs(this, options[which])
           dialog.dismiss()
       }
       .show()
   ```
   已开启但设备验证不可用时（用户后来删了锁屏密码），仍要允许**关闭**，别把用户锁在开启状态。

**API 一览**

| API | 说明 |
|---|---|
| `install(application, config)` | 放在 `Application.onCreate()`，**无条件**调用（不要放在功能开关/远程配置后面：开启过安全模式后不再 install，伪装入口会打开即退出）。同一个 Application 重复调用会被忽略。启动时会按开关状态校正桌面入口。 |
| `isEnabled(context)` / `setEnabled(context, enabled)` | 读写开关并切换桌面入口；开启时立即上锁并关闭所有真实页面（App 回到桌面）；`killProcessOnEnable = true` 时随后结束进程，进程内的下载等工作会中断，宿主需保证可恢复。 |
| `holdDurationMs(context)` / `setHoldDurationMs(context, ms)` | 暗号按住时长，夹紧在 300–5000ms，默认 `DEFAULT_HOLD_DURATION_MS`（800，1.4.0 起；之前 1200）。下次打开伪装页生效。 |
| `HOLD_DURATION_OPTIONS_MS` | 推荐档位 `[300, 500, 800, 1200, 1500, 2000, 3000]`。 |
| `gracePeriodMs(context)` / `setGracePeriodMs(context, ms)` | 退后台多久后上锁，夹紧在 0–30 分钟，默认 `DEFAULT_GRACE_PERIOD_MS`（0 = 立即）。档位 `GRACE_PERIOD_OPTIONS_MS` = `[0, 30s, 1min, 5min, 15min, 30min]`，`formatGracePeriod(context, ms)` 给出「立即 / 30 秒 / 5 分钟」文案。 |
| `isLockOnScreenOff(context)` / `setLockOnScreenOff(context, enabled)` | 锁屏时是否立即上锁，默认 true。 |
| `formatSeconds(ms)` | `1200 → "1.2"`、`2000 → "2"`，设置页展示用。 |
| `allowExternalTrip()` | 跳出 App 前调用；5 秒内没真的离开就作废，最长 max(10 分钟, 宽限期)，锁屏上锁时作废。 |
| `onKeepAliveRequiredChanged(context)` | keep-alive 结束（视频放完/暂停）时调用，让 SDK 补上被推迟的那次上锁。 |
| `isDecoy(activity)` | 宿主全局处理跳过伪装页用。 |
| `canAuthenticate(context)` / `authenticate(activity, onSuccess, onFailOrCancel)` | 系统验证框，允许指纹/人脸（弱）+ 锁屏密码。 |
| `enableExplanation(context, decoyLabel)` | 开启前说明框的现成文案，含当前时长。 |

## 常见问题

- **开启后桌面上找不到图标了**：部分桌面切换 alias 时会把图标从主屏幕移走，去应用列表里找伪装名称，拖回主屏幕即可。
- **关闭后原图标没回来**：同上，在应用列表里找 App 原名。
- **升级到首个接入版本后，桌面图标消失一次**：宿主把 `LAUNCHER` 从首页 Activity 挪到 alias，组件名变了，桌面会当成新入口。属正常现象，提前告知用户。
- **下拉没震动**：要在网页**最顶部**往下拉，而且要拉过刷新圈出现的位置再多拉一点；系统关闭了「触摸反馈」时也不会震，但松手照样有效。
- **Android 10 及以下**：锁屏密码验证会打开系统的确认页面，SDK 已在验证前自动放行一次，不会因此误锁。

## 维护

- 改动前后必须跑：`./gradlew :safemodekit:testDebugUnitTest :safemodekit:apiCheck :safemodekit:lintDebug`
- 设计取舍见 `docs/adr/0015-safemodekit.md`；模块内规则见 `CLAUDE.md`。
