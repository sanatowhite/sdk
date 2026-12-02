# FeatureUpdate — 更新提示的文案与卡片（`UpdatePromptText` / `UpdateDialog` / `UpdateLauncher`），iOS 上"安装"只等于跳 App Store

> Android 对应：`:feature-update`｜依赖（机检）：`AppKitUI`、`AppKitUpdateChecker`｜谁依赖它：宿主（页面层，包内没有消费者）

一句话：**它是 `AppKitUpdateChecker.UpdateInfo` 的展示层**——把"该不该提示"（在 checker 里）和"点了之后装什么"（在操作系统里）之间的那一格填上。

## 它做什么 / 不做什么

**做**：

- `UpdatePromptText.make(for:isForced:)`：纯函数，产出标题/正文/主按钮/可选的次按钮文案。强制更新没有"稍后"。
- `UpdateDialog`：一张卡片（标题 + 正文 + 两个按钮），两个 init（从 `UpdateInfo` 自动出文案，或直接给 `UpdatePromptText`）。
- `UpdateLauncher.storeURL(for:)`：`UpdateInfo` → App Store 链接（`https://apps.apple.com/app/id<appStoreID>`）。

**不做**：

- **不下载、不校验、不安装**。Android 的 `:updatechecker` 会下 APK + 校验 sha256 + 拉起安装器；iOS 没有这条路，唯一正确的做法是把用户交给 App Store（企业证书安装/MDM 都不该被 SDK 假设）。
- 不做节流、不做版本比较、不做"跳过这个版本"的存储——全在 `AppKitUpdateChecker`（`AutoCheckPolicy` / `shouldAutoCheck(now:)` / `skipVersion(_:)`）。
- 不自己弹出来。`UpdateDialog` 是**内容**，呈现（`.sheet` / `.overlay` / `ZStack`）与消失都是宿主的事。
- 没有下载进度 / "正在安装" / 校验失败等状态（Android `UpdateUiState` 有，因为那边真的有下载）。
- 不渲染 `UpdateInfo.minimumOSVersion`（详见"常见坑"）。

## 公开 API 速查

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `UpdatePromptText` | `struct: Equatable`；`title / body / primaryAction / secondaryAction: String?` | 一套文案 | `secondaryAction == nil` 就是强制更新 |
| `UpdatePromptText.make(for:isForced:)` | `static (UpdateInfo, Bool? = nil) -> UpdatePromptText` | 由 `UpdateInfo` 生成文案 | `isForced` 非 `nil` 时**覆盖** `info.force`（给测试/preview 用） |
| `UpdateDialog.init` | `(info: UpdateInfo, onUpdate: @escaping () -> Void, onDismiss: (() -> Void)? = nil)` | 卡片（自动文案） | 内部等价于 `UpdatePromptText.make(for: info)` |
| `UpdateDialog.init` | `(text: UpdatePromptText, onUpdate:, onDismiss: (() -> Void)? = nil)` | 卡片（自定义文案） | 次按钮需要 `text.secondaryAction != nil` **且** `onDismiss != nil` |
| `UpdateLauncher.storeURL` | `static (UpdateInfo) -> URL?` | App Store 链接 | 直接返回 `info.storeURL`；**id 不可用时返回 `nil`**（见"常见坑"） |

文案规则（`make` 的全部行为，别在文档和代码里写两套）：

| 输入 | title | body | primary | secondary |
|---|---|---|---|---|
| `force == false`，有 notes | `Update available` | `Version <name> is available.\n\n<notes>` | `Update` | `Later` |
| `force == false`，notes 为空白 | `Update available` | `Version <name> is available.` | `Update` | `Later` |
| `force == true`（任意 notes） | `Update required` | 同上规则 | `Update` | `nil` |

## 状态与导航

`UpdateDialog` 完全无状态：它不持有"是否显示"、不持有请求、也不自己 dismiss。宿主需要自己维护：

```swift
@State private var pendingUpdate: UpdateInfo?      // nil = 不显示
```

- 呈现：`.sheet(item:)`（需要 `UpdateInfo: Identifiable`——它**不是**，所以用 `Bool` + 可选值，或包一层自己的 `Identifiable`）或 `.overlay { if let info = pendingUpdate { UpdateDialog(...) } }`。
- 消失：`onUpdate` / `onDismiss` 都必须由宿主**清掉** `pendingUpdate`。`UpdateDialog` 不会自己消失，忘了清就会出现"点了 Update、卡片还在"。
- 强制更新：`onDismiss` 传不传都行——`text.secondaryAction == nil` 时那个按钮根本不渲染。

## 不变量（改代码前必读）

1. **强制更新不许有逃逸口。** `force == true` → `secondaryAction == nil`，`UpdateDialog` 因此不渲染次按钮。违反了会怎样：用户被"强制更新"提示着，却能点"稍后"继续用一个服务端已经放弃的版本——提示变成摆设。测试 `testForcedUpdateHasNoEscapeHatch` 守着这一条。
2. **`Update` 按钮永远调 `onUpdate`，不做任何"已经点过"的保护。** 宿主重复点两次就是打开两次 Store（幂等，无害），但如果宿主把 `onUpdate` 写成发起下载，就要自己防重入。
3. **notes 为空白时不渲染空行。** `body` 在 `releaseNotes` trim 后为空时**不**拼 `"\n\n"`，否则卡片里会出现一段莫名其妙的空白。
4. **Store 链接不带国家/区。** `https://apps.apple.com/app/id<id>` 会重定向到用户自己的 storefront；钉死区号会让部分用户打开一个装不了这个 App 的页面。这条推理在 `UpdateInfo.storeURL` 的注释里，别"优化"成带 `/us/` 的链接。
5. **`isForced:` 是"宿主自己决定"的覆盖口，默认必须传 `nil`。** `nil` 表示"听服务端的 `force`"；传 `true` 可以把一个非强制更新升级成强制（灰度策略），传 `false` 可以软化一个强制更新（宿主自己的决定）。**危险写法是写死 `isForced: false`**——那会把每一次强制更新都渲染出"Later"，直接破掉不变量 1，而且没有任何编译期或运行时提示。测试 `testTheForcedFlagCanBeOverriddenForAHostThatDecidesLater` 把两个方向都钉住了；"`nil` 时听服务端"由 `testForcedUpdateHasNoEscapeHatch` 守着。
6. **节流不在这里。** `AppKitUpdateChecker.AutoCheckPolicy` 只约束**自动**检查（一天一次、按本地日历日）；用户手动点"检查更新"永远不受它约束。把 `shouldAutoCheck()` 套到手动路径上，效果是按钮在当天剩下的时间里静默无效。
7. **`FeatureUpdate` 依赖 `AppKitUpdateChecker` 是允许的边**（页面层 → Tier 0，`allowedDependencies["FeatureUpdate"] == ["AppKitUI", "AppKitUpdateChecker"]`）。这与 `FeatureSettings` 刻意**不**依赖它是同一张表上的两个不同决定：`FeatureSettings` 只想吃一个状态值，`FeatureUpdate` 的输入类型本身就是 `UpdateInfo`，换个形状反而要多一层重复定义。

## 最小用法（可直接复制）

```swift
import AppKitUpdateChecker
import FeatureUpdate
import SwiftUI

struct UpdateHostView: View {
    let info: UpdateInfo
    let onInstalled: () -> Void

    @Environment(\.openURL) private var openURL

    var body: some View {
        UpdateDialog(
            info: info,
            onUpdate: {
                if let url = UpdateLauncher.storeURL(for: info) {
                    openURL(url)
                }
                onInstalled()
            },
            // 强制更新时没有次要按钮；`UpdatePromptText.make` 已经把 secondaryAction 置成 nil，
            // 这里再把 onDismiss 传 nil，两个条件一致才不会出现「能关掉但文案说不能」。
            onDismiss: info.force ? nil : onInstalled
        )
    }
}

/// 想自己控制文案时用另一个 init（`UpdateDialog(text:onUpdate:onDismiss:)`）。
func customPrompt(for info: UpdateInfo) -> UpdatePromptText {
    UpdatePromptText(
        title: "New version",
        body: UpdatePromptText.make(for: info).body,
        primaryAction: "Get it",
        secondaryAction: nil
    )
}
```

完整链路（自动检查 + 手动检查 + 跳过版本，节流在 checker 里）：

```swift
// 启动时：一天最多一次
if checker.shouldAutoCheck() {
    let result = await checker.check()          // 永不抛
    checker.markAutoChecked()                   // 失败也要打点，否则每次启动都重试
    if case let .available(info) = result { pendingUpdate = info }
}

// 设置页那一行（手动）：不套 shouldAutoCheck / markAutoChecked
if case let .available(info) = await checker.check() { pendingUpdate = info }

// “跳过这个版本”= 跳过该版本及更旧，更新的版本仍会提示
checker.skipVersion(info.versionCode)
```

成功判据：

```bash
cd ios && ./tools/build-test.sh            # ✓ module graph OK
swift test   # 全量跑，按 suite 名 grep "Test Suite 'FeatureUpdateTests'"     # 全绿
```

## 常见坑 / 不要做

- **`UpdateDialog` 不会自己消失。** `onUpdate` / `onDismiss` 里必须清掉宿主那状态。症状：点了 Update 只有浏览器切走，回来卡片还在。
- **`UpdateInfo` 不满足 `Identifiable`，`.sheet(item:)` 不能直接用。** 用一个 `Bool` + 可选值，或包一层自己的 `struct PendingUpdate: Identifiable`。
- **次按钮需要两个条件同时成立。** `text.secondaryAction != nil` **且** `onDismiss != nil`。自己拼 `UpdatePromptText(secondaryAction: "Later")` 却忘了传 `onDismiss`，卡片就只有"Update"一个按钮——一个非强制更新变成了事实上的强制更新（没有编译期保护，只有肉眼看得见）。
- **`storeURL` 可能是 `nil`。** `UpdateInfo.storeURL` 会先用 `isUsableAppStoreID` 校验（纯数字**且** > 0），所以 `""` / `"0"` / `"abc"` / `"+123…"` / 超长数字都得到 `nil`——因为那些值能拼出一个"语法合法但装不了 App"的链接，而强制更新提示是用户唯一出路时那等于死路。调用点必须写 `if let url = UpdateLauncher.storeURL(for: info)`；上游还有一道：`UpdateConfigParser` 对不可用的 `app_store_id` 直接抛 `malformedConfig`，于是那一行变成"检查失败"状态而不是一个点不动的提示。
- **没有"跳过这个版本"按钮。** 想给就得自己在卡片旁边加一个按钮调 `checker.skipVersion(info.versionCode)`；`UpdateDialog` 不提供（它只负责两个动作：更新 / 稍后）。注意 `skipVersion` 对 `<= 0` 的值直接忽略：`0` 在这个模块里的含义是"这个构建号不可用"（点分 `CFBundleVersion`），把它存进去会**永久**压掉之后所有提示，而 `UpdateChecker` 没有"取消跳过"的 API。
- **`minimumOSVersion` 没有被展示。** `UpdateInfo.minimumOSVersion` 是纯信息字段（"信息性；Store 会强制"），这一模块不渲染它。要提示"本版本需要 iOS X"得自己在卡片上拼，并且**不要**拿它做版本门禁决策——决定该不该提示的是 checker，不是 UI。
- **这是卡片不是 sheet。** 它白底圆角 + `padding`，直接放进 `ZStack`/`overlay` 才像一个居中提示。想要 `.alert` 那种系统观感就自己用 `Alert`/`confirmationDialog` 并只复用 `UpdatePromptText`。
- **文案全硬编码英文**（`Update available` / `Update required` / `Update` / `Later` / `Version X is available.`）。Android 是 `appkit_` 字符串资源；iOS 这一屏没有注入点，多语宿主只能改用 `UpdateDialog(text:)` 自己给四段文案。
- **不要在 `FeatureUpdate` 里调 `UpdateChecker`。** 它没有 checker 实例也没有 URL 配置；把 checker 传进来会让这一层知道"一天一次节流"，而节流属于能力层。

## 测试

`swift test   # 全量跑，按 suite 名 grep "Test Suite 'FeatureUpdateTests'"`（2 个文件 / 15 个用例，全部纯逻辑）：

| 文件 | 守的是什么 |
|---|---|
| `UpdatePromptTextTests` | 非强制 → `Update available` + `Later`；强制 → `Update required` + `secondaryAction == nil`；空白 notes 得到干净正文；`storeURL` 由 `appStoreID` 拼出 |
| `UpdateLauncherTests` | URL 形状（`https` + 无 query + **无 storefront 段**）、`UpdateLauncher.storeURL` 与 `UpdateInfo.storeURL` 必须一致、**一打不可用 id 全部得到 `nil`**（`"0"`/`""`/`" "`/`"abc"`/`"-1"`/`"+123…"`/前后空格/`123/evil`/阿拉伯数字/超长）、`isForced` 覆盖双向（升级/软化）、notes 只 trim 外沿而内部换行保留、emoji/markup 原样、`appStoreID` 不泄漏进文案、空 `versionName` 仍给出一句可读文案 |

**测试覆盖空白**：

- `UpdateDialog` 的渲染没有任何测试：`text.secondaryAction != nil` 但 `onDismiss == nil` 时次按钮消失这条组合没人守；`onUpdate` 是否被调用也没有交互测试。
- `minimumOSVersion` 不参与任何断言（当前也确实不渲染）。
- 没有 `UpdateDialog(text:)` 那个 init 的用例（只间接被 `UpdatePromptText` 覆盖）。

## 与 Android 的差异

| 方面 | Android `:feature-update` | iOS `FeatureUpdate` |
|---|---|---|
| 更新怎么装 | 下载 APK + sha256 校验 + 拉起安装器 | 只跳 App Store（`UpdateLauncher.storeURL`）；安装由 OS 完成 |
| 状态机 | `UpdateUiState`：可用 / 下载中（进度）/ 校验失败 / 安装中 / 已最新 / 错误 | 只有一套文案（`UpdatePromptText`）；下载态在 iOS 上不存在 |
| 谁持有状态 | `UpdateCheckHost` 一行包住 `NavHost`，自己弹窗、自己发 Toast | 宿主持有 `pendingUpdate` 与呈现方式；这一层只有卡片内容 |
| 配置来源 | `UpdateConfigOverride` Hilt 绑定（默认占位 URL） | 宿主直接 `UpdateChecker(configURL:)`——iOS 没有 Hilt，也没有"占位地址"的默认值 |
| notes 渲染 | Compose `Text` | `Text`（`Text` 不解析 markdown，原本就是纯文本） |
| 文案 | `appkit_` 字符串资源 | 硬编码英文；可用 `UpdateDialog(text:)` 全部接管 |
| `minimumOSVersion` | 无此字段（Android 用 minSdk 表达） | 有字段但 UI 不展示 |
