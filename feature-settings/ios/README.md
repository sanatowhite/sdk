# FeatureSettings — 设置页 + 同意书 + What's New + 检查更新行，屏幕与判断全部是无状态的值

> Android 对应：`:feature-settings`｜依赖（机检）：`AppKitCommon`、`AppKitData`、`AppKitUI`｜谁依赖它：宿主（页面层，包内没有消费者）

读之前先知道三件事，后面的内容都建立在上面：

1. **这一层没有 `AppKitUpdateChecker` 的边**——"检查更新"那一行只吃宿主喂的 `UpdateCheckState` + 一个回调。
2. **法务正文默认是 `nil`**，页面渲染"Document not provided"空态，不是假条款。
3. 屏幕全部无状态（`@State` 在 CLT 工具链下编不过，见 `../../docs/ios-agents.md`），状态归宿主。

## 它做什么 / 不做什么

**做**：

- `SettingsScreen`：一个 `List`，含外观 `Picker`、三个开关、法务两行、More 三行（许可/反馈/关于）、可选的"检查更新"行、`buildInfo` 的 About 区、非空时的 changelog 区。
- `SettingsCatalog`：行集合、行顺序、行类型、哪些行可以裁剪。
- `SettingsTexts`：宿主能替换的全部文案 + 两份法务正文（唯一入口）。
- `ConsentPolicy` + `ConsentScreen`：首启同意门（纯判断 + 无状态页）。
- `MarkdownParser` / `MarkdownDocument` / `LegalDocumentScreen`：法务正文的两级 Markdown 渲染与"没提供"空态。
- `ChangelogEntry` / `ChangelogCatalog` / `WhatsNewDecision` / `WhatsNewSheet`：changelog 数据 + What's New 的纯判断 + 无状态 sheet。
- `UpdateCheckState` / `UpdateCheckRowModel` / `UpdateCheckTrigger`：检查更新那一行的**值模型**（文案、是否忙、是否可点、是否失败）。

**不做**：

- 不 `import AppKitUpdateChecker`，**不调** `UpdateChecker`。版本比较、节流（`AutoCheckPolicy`）、跳过版本全在 `AppKitUpdateChecker`，这一层只接收结果。
- 不持久化任何东西。写盘（`setThemeMode` / `setTelemetryEnabled` / `setConsentVersion` / `setLastSeenWhatsNewVersionCode`）是宿主对 `AppKitData.UserSettingsRepository` 的事。
- 不含反馈页、许可页、更新弹窗本体（分别在 `FeatureFeedback` / `FeatureLicenses` / `FeatureUpdate`）；它只提供"跳到这些页"的行与回调。
- 不含"关于页"独立屏幕：About 是 `SettingsScreen` 里的一个 `Section`（Android 是独立的 `AboutScreen`，见"与 Android 的差异"）。
- 不含语言切换（Android 的 `SettingsPageConfig(supportedLanguageTags)` + `LocaleManager` 在 iOS 侧没有对应物）。
- 不提供任何法务正文内容，也不内置公司名/隐私政策文本。

## 公开 API 速查

### 行与目录（`SettingsScreen.swift`）

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `SettingsRow` | `struct: Identifiable, Equatable` | 一行 | `id == kind.rawValue`，所以 kind 唯一即 id 唯一 |
| `SettingsRow.Kind` | `enum: String, CaseIterable, Sendable` | `theme / dynamicColor / notifications / telemetry / privacyPolicy / termsOfService / licenses / feedback / checkForUpdates / about` | 自动 `Hashable`，因此可直接做 `navigationDestination(for:)` 的类型 |
| `SettingsRow.init` | `(kind:title:subtitle: = nil)` | 构造行 | `title/subtitle` 只对**导航行 + 检查更新行**生效，见"常见坑" |
| `SettingsRow.isToggle` | `var isToggle: Bool` | 是否为布尔开关 | 仅 `dynamicColor`/`notifications`/`telemetry` 为 `true` |
| `SettingsCatalog.rows` | `static let rows: [SettingsRow]` | 默认行集合（`texts: .default`） | 是**属性**，与下面的同名**函数**重载并存 |
| `SettingsCatalog.rows(...)` | `static func rows(showsLicenses:=true, showsFeedback:=true, showsUpdateCheck:=true, texts:.default) -> [SettingsRow]` | 可裁剪的行集合 | 只裁剪这三个 kind，其余永远在 |

### 文案与法务（`SettingsTexts.swift`、`MarkdownDocument.swift`）

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `SettingsTexts` | `struct: Equatable, Sendable`（字段见源码，均 `var`） | 宿主可替换文案的**唯一入口** | 两份正文默认 `nil` |
| `SettingsTexts.default` | `static let default` | 中性默认（只有标签，无法务正文） | — |
| `updateAvailableText(versionName:)` | `func -> String` | 把 `{version}` 替换进模板 | 模板里没有 `{version}` 就原样返回 |
| `hasDocument(for:)` | `func (SettingsRow.Kind) -> Bool` | 该行背后是否有正文 | **只有 `ConsentScreen` 用它**；`SettingsScreen` 不用，见"常见坑" |
| `MarkdownBlock` | `enum: heading1/heading2/paragraph` | 一行渲染结果 | 只有两级标题 |
| `MarkdownParser.blocks(from:)` | `static func (String) -> [MarkdownBlock]` | 纯解析 | `###` 及以上算 `paragraph`；空行丢弃 |
| `MarkdownDocument.init(markdown:)` | `(String)` | 渲染解析结果 | 行内 `**bold**` 交给 `AttributedString`，解析器不碰 |
| `LegalDocumentScreen.init` | `(title:markdown:onNavigateBack: = {})` | 法务页 | `markdown` 为 `nil`/空/纯空白 → "Document not provided" |

### 同意书与 What's New（`ConsentScreen.swift`、`Changelog.swift`、`WhatsNewSheet.swift`）

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `ConsentPolicy.currentVersion` | `static let = 1` | 内容修订号 | 只在文档实质变更时 +1，**不要**跟 App 版本挂钩 |
| `ConsentPolicy.isRequired(storedVersion:)` | `static func (Int?) -> Bool` | 是否需要同意 | `nil` → `true` |
| `ConsentPolicy.isSatisfied(storedVersion:)` | `static func (Int?) -> Bool` | 反向 | `!isRequired` |
| `ConsentScreen.init` | `(texts:.default, onAccept:, onViewPrivacyPolicy:nil, onViewTermsOfService:nil)` | 同意页 | 只有 `texts.hasDocument(for:)` 且回调非 `nil` 才出现链接 |
| `ChangelogEntry.init` | `(versionCode:versionName:date:highlights:)` | 一个版本的条目 | `id == versionCode`；`date` 是自由展示串，不解析 |
| `ChangelogCatalog.shouldShowWhatsNew(lastSeenVersionCode:currentVersionCode:)` | `static func -> Bool` | 纯判断 | 先 `guard currentVersionCode > 1` 再 `(1..<current).contains(lastSeen)`（见不变量 5 的崩溃陷阱） |
| `ChangelogCatalog.latestEntry(forVersionCode:in:)` | `static func -> ChangelogEntry?` | 本版本的条目 | 找不到返回 `nil`（不 fallback 到最新） |
| `ChangelogCatalog.entries(newerThan:in:)` | `static func -> [ChangelogEntry]` | About 区的历史 | 按 `versionCode` 降序 |
| `ChangelogCatalog.decision(lastSeenVersionCode:currentVersionCode:entries:)` | `static func -> WhatsNewDecision` | 一次性决策 | 四态，见"不变量" |
| `WhatsNewDecision` | `enum: waiting / hidden / show(ChangelogEntry)` | 决策结果 | `waiting` ≠ `hidden` |
| `WhatsNewSheet.init` | `(entry:ChangelogEntry?, texts:.default, onDismiss: = {})` | 弹窗内容 | `entry == nil` 渲染**空**（不是空壳弹窗） |

### 检查更新行（`UpdateCheckRow.swift`）

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `UpdateCheckTrigger` | `enum: manual / automatic` | 区分谁触发的检查 | `manual.isThrottled == false`，`automatic.isThrottled == true` |
| `UpdateCheckState` | `enum: idle / checking / upToDate / updateAvailable(versionName:) / failed(String)` | 行的输入 | 形状与 `AppKitUpdateChecker.UpdateResult` 兼容，但**不 import 它** |
| `UpdateCheckRowModel.init(state:texts:.default)` | `(UpdateCheckState, SettingsTexts)` | 渲染用值 | `checking` 时 `isBusy && !isEnabled`；`failed` 时 `isFailure` |
| `UpdateCheckRowModel` | `title / subtitle / isBusy / isEnabled / isFailure` | 渲染用值 | `title` 永远来自 `texts.checkForUpdatesTitle` |

### 页面（`SettingsScreen.swift`）

| 成员 | 签名 | 用途 |
|---|---|---|
| `SettingsScreen.init` | `(settings:UserSettings, buildInfo:AppBuildInfo? = nil, rows:[SettingsRow]? = nil, texts:.default, changelog:[ChangelogEntry] = [], updateCheck:UpdateCheckState = .idle, onThemeChange:@escaping (ThemeMode)->Void, onToggle:@escaping (SettingsRow.Kind, Bool)->Void, onNavigate:((SettingsRow.Kind)->Void)? = nil, onCheckForUpdates:(()->Void)? = nil)` | 设置页 |

`onThemeChange` / `onToggle` 是必填；`onNavigate` / `onCheckForUpdates` 可选，缺省时对应的行**不可点**（不是隐藏）。

## 状态与导航

**屏幕无状态**：`SettingsScreen` 的每一个值都从参数进，每一个意图都从闭包出。宿主（`@State` / `@Observable`）持有 `UserSettings`、`UpdateCheckState`、`changelog`、当前 `AuthState` 之类，然后把新值重新渲染下来。

**导航是"意图 + 行类型"**，不是路由对象：

- `onNavigate: ((SettingsRow.Kind) -> Void)?` —— 点任意导航行（法务/许可/反馈/关于）时回调，宿主决定怎么跳。
- `checkForUpdates` 行走**另一条**回调 `onCheckForUpdates: (() -> Void)?`，不经过 `onNavigate`。
- `SettingsRow.Kind` 自动 `Hashable`，所以最省事的接法是 `navigationDestination(for: SettingsRow.Kind.self)`（见"最小用法"）。

**行的来源**：

- 不传 `rows:` → `SettingsCatalog.rows(showsUpdateCheck: onCheckForUpdates != nil, texts: texts)`。也就是说"宿主没给更新检查，就没有那一行"。
- 传 `rows:` → 完全以宿主给的为准（`showsXxx` 参数不再生效）。此时若 `rows` 里含 `.checkForUpdates` 而 `onCheckForUpdates == nil`，那一行**渲染出来但不可点**。

### 跨 feature 跳转（可选边）

`FeatureSettings` 不能 import `FeatureFeedback` / `FeatureLicenses` / `FeatureUpdate`（`Feature*` 之间互不依赖，机检）。跨页跳转只有一种合法形态：

```swift
onNavigate: { kind in
    // 宿主自己的 NavigationStack 决定目标；本模块只吐 kind
    switch kind {
    case .licenses: path.append(Screen.licenses)
    case .feedback: path.append(Screen.feedback)
    default: break
    }
}
```

- 不接 `onNavigate` → 导航行不可点（不是崩、也不是死链）。
- 不想要某一行 → `SettingsCatalog.rows(showsLicenses: false, showsFeedback: false, showsUpdateCheck: false)`；同理不想要"检查更新"就不传 `onCheckForUpdates`。
- 想加自己的行？不要在 `SettingsRow.Kind` 里加 case（那是公开枚举，加 case 会让宿主的 `switch` 变成非穷尽，属于破坏性变更）。在宿主侧渲染自己的 `List` 区段。

## 不变量（改代码前必读）

1. **法务正文默认 `nil`，`nil` 渲染空态，不许塞假条款。** `SettingsTexts.privacyPolicyMarkdown` / `termsOfServiceMarkdown` 的默认值是 `nil`，`LegalDocumentScreen` 对 `nil` / `""` / `"   "` 一律显示"Document not provided"。违反了会怎样：SDK 里出现一段看起来像真的隐私政策，宿主没换就被当合法文本发布——这是合规事故，不是 UI bug。Android 侧用 `StandardPagesContent.privacyPolicyRawRes = null` 表达同一件事。
2. **`ConsentPolicy.currentVersion` 是内容修订号，不是 App 版本。** 只在隐私政策/条款实质变更时 +1，已有用户会再看一次同意页。跟版本号挂钩的结果是：每次发版都弹同意页，用户学会盲点。
3. **`nil` 的 `consentVersion` 必须算"需要同意"。** `isRequired(nil) == true`。`nil` 的含义是"存储还没读出来"，把它当"已同意"等于让一次未完成的读盘静默跳过法律门。宿主读盘超时也用 `true`（保守方向）。
4. **`WhatsNewDecision` 的 `waiting` 不是 `hidden`。** `nil` 的 `lastSeenVersionCode` → `.waiting`，宿主此时**既不弹、也不写** `setLastSeenWhatsNewVersionCode`。写成 `hidden` 会让"还没读到"被当成"已经看过"，那个 sheet 从此不再出现（Android 侧为这个 bug 把 `shouldShow` 做成 `Boolean?`）。
5. **全新安装不弹 What's New。** `lastSeenVersionCode == 0` → 不弹（`(1..<current).contains(0) == false`）。刚装上的人没有"上个版本"可以对比，弹出来是在描述他没经历过的变化。
   **`currentVersionCode <= 1` 必须走 `guard` 提前返回**：Kotlin 的 `1 until 0` 是空区间，Swift 的 `1..<0` 是**致命 trap**。`currentVersionCode` 来自 `CFBundleVersion`，而 `AppKitUpdateChecker.BundleCurrentVersionReader` 对点分构建号（`"1.2.3"`）返回 `0`——少了这个 guard，一个构建号写法不对的 App 会在启动进设置页时直接崩。这条不是防御性代码，是已经踩过的坑。
6. **本版本没有 changelog 条目 → `.hidden`，但宿主仍应记录"本版本已看过"。** 否则升级后会永远停在"待决定"。`decision` 只能返回 `.hidden`，写盘是宿主的事。
7. **"检查更新"是手动触发，永远不受节流约束。** 宿主在这里直接调 `UpdateChecker.check()`，**不要**在外面套 `shouldAutoCheck()` / `markAutoChecked()`。套了之后的症状：App 启动刚自动查过，用户点这一行到第二天零点前毫无反应——一个看起来坏掉的按钮。
8. **`UpdateCheckState.failed` 不能渲染成 `upToDate`。** `UpdateCheckRowModel` 用 `isFailure` 把失败涂成 `theme.danger`。"查不到"和"已经最新"看起来一样的话，用户会在有更新可用时被告知没有。
9. **`FeatureSettings` 不依赖 `AppKitUpdateChecker`。** 这是刻意的边界：一条纯 UI 依赖不值得让设置页多一个能力层依赖（也是为了 `Package.swift` / 图脚本 / 映射表不用为一行文案改动）。**真要加这条边，必须同时改三处**：`Package.swift` 的 target 依赖、`tools/check-module-graph.swift` 的 `allowedDependencies["FeatureSettings"]`、`docs/ios-architecture.md` 的映射表（少一处 gate 直接红）；并想清楚 `UpdateCheckRow` 里那些"文档里写着的宿主映射"是否应该跟着搬到模块内。
10. **`MarkdownParser` 只有两级标题。** `### ` 及更深一律当段落（保持可见，而不是吞掉一个 `#` 后当二级标题）。行内 `**bold**` 由 `AttributedString(markdown:)` 在渲染期处理，**解析器不许也做一遍**——两处都做就会出现"同一行两种样式"。
11. **`SettingsRow.Kind` 是公开枚举，只增不改语义。** 加 case 会让所有宿主的 `switch` 变成非穷尽（编译错误）。要加行就加 case 并同步 `isToggle`、`SettingsCatalog.makeRows`、`SettingsCatalog.rows(...)` 的过滤表。

## 最小用法（可直接复制）

```swift
import AppKitCommon
import AppKitData
import AppKitUpdateChecker
import FeatureSettings
import SwiftUI

struct SettingsHostView: View {
    private let buildInfo = AppBuildInfo.current()
    private let changelog = [
        ChangelogEntry(versionCode: 12, versionName: "1.2.0", date: "2026-03-01", highlights: ["Faster sync"]),
    ]
    private let texts = SettingsTexts(
        privacyPolicyTitle: "Privacy policy",
        termsOfServiceTitle: "Terms of service",
        privacyPolicyMarkdown: "# Privacy\nWe collect nothing."
    )

    @State private var settings = UserSettings()
    @State private var updateCheck: UpdateCheckState = .idle

    var body: some View {
        NavigationStack {
            SettingsScreen(
                settings: settings,
                buildInfo: buildInfo,
                texts: texts,
                changelog: changelog,
                updateCheck: updateCheck,
                onThemeChange: { settings.themeMode = $0 },
                onToggle: { kind, value in
                    switch kind {
                    case .notifications: settings.notificationsEnabled = value
                    case .telemetry: settings.telemetryEnabled = value
                    case .dynamicColor: settings.dynamicColorEnabled = value
                    default: break
                    }
                },
                onNavigate: { kind in _ = kind },      // 宿主自己决定跳到哪一屏
                onCheckForUpdates: { updateCheck = .checking }
            )
            .navigationDestination(for: SettingsRow.Kind.self) { kind in
                switch kind {
                case .privacyPolicy:
                    LegalDocumentScreen(title: texts.privacyPolicyTitle, markdown: texts.privacyPolicyMarkdown)
                case .termsOfService:
                    LegalDocumentScreen(title: texts.termsOfServiceTitle, markdown: texts.termsOfServiceMarkdown)
                default:
                    EmptyView()
                }
            }
        }
    }
}

// UpdateResult -> UpdateCheckState：这层映射住在宿主（FeatureSettings 不认识 AppKitUpdateChecker）
func updateCheckState(from result: UpdateResult) -> UpdateCheckState {
    switch result {
    case let .available(info): return .updateAvailable(versionName: info.versionName)
    case .upToDate: return .upToDate
    case let .error(message): return .failed(message)
    }
}

// 同意书
struct ConsentHostView: View {
    let texts: SettingsTexts
    let onAccepted: () -> Void

    var body: some View {
        ConsentScreen(
            texts: texts,
            onAccept: onAccepted,
            onViewPrivacyPolicy: {},
            onViewTermsOfService: nil
        )
    }
}

// What's New：decision 是纯函数，宿主持有「已看过的版本号」
func whatsNewDecision(
    settings: UserSettings,
    currentVersionCode: Int,
    entries: [ChangelogEntry]
) -> WhatsNewDecision {
    ChangelogCatalog.decision(
        lastSeenVersionCode: settings.lastSeenWhatsNewVersionCode,
        currentVersionCode: currentVersionCode,
        entries: entries
    )
}
```

宿主侧的完整流程（顺序很重要）：

```swift
switch ChangelogCatalog.decision(
    lastSeenVersionCode: settings.lastSeenWhatsNewVersionCode,
    currentVersionCode: buildInfo.versionCode,
    entries: changelog
) {
case .waiting:
    break                                            // 什么都不做：既别弹也别写
case .hidden:
    await settingsRepository.setLastSeenWhatsNewVersionCode(buildInfo.versionCode)
case let .show(entry):
    sheet = entry                                    // 用 WhatsNewSheet(entry:onDismiss:) 呈现
    // 用户点 Done 之后再写：
    // await settingsRepository.setLastSeenWhatsNewVersionCode(buildInfo.versionCode)
}
```

验证这一屏是否真的接对了（不跑模拟器也能查一半）：

```bash
cd ios && ./tools/build-test.sh          # 期望最后一行含 ✓ module graph OK
swift test   # 全量跑，按 suite 名 grep "Test Suite 'FeatureSettingsTests'" # 期望全绿
./demo/ios/run-demo.sh                      # Settings tab 里改开关 → 值留在界面上
```

## 常见坑 / 不要做

- **别指望 `SettingsTexts` 能翻译整页。** 它只覆盖它自己声明的字段（法务标题、更新行标题、检查更新的四种状态文案、同意页三段、`whatsNewTitle`）。**仍然硬编码英文**的有：区段标题（`Preferences` / `Legal` / `More` / `About`）、外观 `Picker` 的标签与三个选项（`Appearance` / `System` / `Light` / `Dark`）、三个开关的标签（`Follow system tint` / `Notifications` / `Share usage data`）、`Open-source licenses` / `Send feedback` / `About` 三个导航行标题、`Version` / `Build`。做一个中文/多语宿主要把这几个字改掉，只能 fork 这一屏或自己在宿主侧重新拼 `List`——这是当前的**已知缺口**，不是用法问题。
- **`SettingsRow.title` / `subtitle` 对三个开关行是死数据。** `SettingsScreen` 给开关用的是硬编码标签，只有导航行与检查更新行用 `row.title`。往 `SettingsCatalog` 里改开关行的 title 不会有任何效果。
- **`SettingsTexts.hasDocument(for:)` 不是"这一行会不会显示"的判据。** `SettingsScreen` 会照常渲染两行法务入口；`hasDocument` 只被 `ConsentScreen` 用来决定要不要给链接。宿主跳过去之前想按"有没有正文"分流，就自己判 `hasDocument`（或者干脆让 `LegalDocumentScreen` 显示空态——那本来就是它的用途）。
  > ⚠️ `SettingsTexts.hasDocument` 的 KDoc 写着"Used by the settings screen to explain why a row is inert"，但 `SettingsScreen` 实际没有调用它（只有 `ConsentScreen` 用）。注释与实现不一致，未修（本文件不动源码）。
- **`SettingsCatalog.rows` 是属性、`SettingsCatalog.rows(...)` 是函数。** 少写括号会静默拿到 `texts: .default` 那一份——宿主的 `privacyPolicyTitle` 覆盖不生效，最典型的症状是"我改了标题，行还是英文"。
- **开关的回弹不是 bug，是宿主没回写。** `Toggle` 的 binding 读的是传进来的 `settings` 值；`onToggle` 里没更新宿主状态，下一次渲染就弹回原值。
- **别在 `FeatureSettings` 里 import `AppKitUpdateChecker` / `FeatureFeedback` / `FeatureLicenses` / `FeatureUpdate`。** 前者是为了保持"设置页不依赖能力层"，后者是 `Feature*` 互不依赖（图脚本会拦）。
- **别把 `ConsentPolicy.currentVersion` 当"已读版本"存进去。** 存的是"用户同意到哪一版内容"，和 `lastSeenWhatsNewVersionCode`（已看到的构建号）是两个独立的键，混用会让同意页在每次发版后重弹。
- **别给 `WhatsNewSheet` 传一个"默认条目"。** `entry == nil` 时它渲染空视图；传一个兜底条目等于让用户在上个版本的说明里看到无关内容。
- **`buildInfo` 传 `nil` 就没有 About 区**（不是显示空值）。想要 `Version` / `Build` 两行就必须传。

## 测试

`swift test   # 全量跑，按 suite 名 grep "Test Suite 'FeatureSettingsTests'"`（7 个文件 / 57 个用例，全部是纯逻辑，不需要模拟器）：

| 文件 | 守的是什么 |
|---|---|
| `ConsentPolicyTests` | `nil`/旧版本 → 需要同意；当前或未来版本 → 满足；`hasDocument` 对 `nil` 和纯空白都返回 `false` |
| `MarkdownDocumentTests` | 两级标题、空行丢弃、`#Privacy` 不算标题、`###` 保留为段落、行内 bold 留给渲染期、坏文档兜底 |
| `SettingsCatalogTests` | id 唯一、`showsLicenses/showsFeedback` 裁剪、`isToggle` 集合、偏好排在法务之前 |
| `UpdateCheckRowTests` | 五种状态的文案/忙/可点/失败区分、`{version}` 插值、自定义 texts、只节流 automatic、没有 checker 时行消失 |
| `UpdateCheckRowEdgeCaseTests` | 只有 `.failed` 算失败、失败与"已最新"在每个可见通道上都不同、诊断串**不进**副标题、只有 `.checking` 阻塞点击且 `isBusy` 跟着它、标题永不随状态变、模板里多个 `{version}` 都被替换、无占位符模板原样、空版本名不留下 `{version}`、空模板得到空串而不是崩 |
| `WhatsNewTests` | 全新安装不弹、升级弹、本版已看不弹、`nil` → `.waiting`、无条目 → `.hidden`、只呈现本版本条目、About 区降序 |
| `WhatsNewDecisionMatrixTests` | 四种启动情形的完整判定表（含降级、负的 `lastSeen`）、`shouldShowWhatsNew` 的边界表、**`currentVersionCode <= 0` 不 trap 的崩溃回归**、`entries(newerThan:)` 按数字而非字符串排序、`latestEntry` 只匹配本构建、预发布的更新条目不会被当成"本版" |

**测试覆盖空白（改动这些地方时没有测试兜底，靠人）**：

- `SettingsScreen` / `ConsentScreen` / `WhatsNewSheet` / `LegalDocumentScreen` 四个 View 的渲染一行都没测（iOS 侧没有截图基线）。
- `rows:` 显式传入 + `onCheckForUpdates == nil` 的"行在但不可点"组合没测。
- `SettingsTexts.default` 之外"哪些文案是硬编码"没有任何断言守着——硬编码文案被误当可配置也没人发现。
- `MarkdownDocument.inline` 只测了 bold 与"未闭合不崩"，没有测行内 `code span`。
- `SettingsCatalog.rows` 属性与同名函数重载选错（`SettingsCatalog.rows` vs `SettingsCatalog.rows(...)`）没有测试守着，也没有编译期提示。

## 与 Android 的差异

| 方面 | Android `:feature-settings` | iOS `FeatureSettings` |
|---|---|---|
| 法务/日志内容来源 | `StandardPagesContent(privacyPolicyRawRes, termsOfServiceRawRes, changelogRawRes)`，`null` 隐藏入口 | `SettingsTexts` 里的 `String?` 正文 + `[ChangelogEntry]` 数组；入口不隐藏，靠 `LegalDocumentScreen` 空态 |
| changelog | `R.raw.changelog` JSON，`ChangelogReader` 解析 | 宿主直接给 `[ChangelogEntry]`（SPM 没有 `R.raw`） |
| 首启同意判断 | `AppEntryViewModel.consentRequired: StateFlow<Boolean?>` | `ConsentPolicy.isRequired(storedVersion:)` 纯函数（`StateFlow` 是宿主的观察机制） |
| What's New | `WhatsNewRoute(content)` 自带 VM + 写盘 | `ChangelogCatalog.decision` + `WhatsNewSheet`，写盘归宿主 |
| 更新检查 | `onCheckForUpdates` 回调 → `:feature-update` 的 `UpdateCheckHost` | `UpdateCheckState` + `onCheckForUpdates`；行的文案/忙/失败是 `UpdateCheckRowModel` 这个值 |
| 关于页 | 独立 `AboutRoute`/`AboutScreen` | `SettingsScreen` 内的 `Section("About")` + changelog 区 |
| 语言切换 | `SettingsPageConfig(supportedLanguageTags)` + `LocaleManager`（要求 `AppCompatActivity`） | **没有**。iOS 侧不做应用内语言切换，跟系统语言走 |
| 文案 | 52 个 `appkit_` 前缀字符串资源，宿主同名 key 覆盖 | `SettingsTexts` 字段覆盖；**未覆盖的仍硬编码英文**（见"常见坑"） |
| Hilt | `SettingsRoute` + `hiltViewModel()` | 无 Route 层：屏幕无状态，装配在宿主 |
| 截图基线 | Roborazzi（未录制） | Roborazzi 的对应物是 `Demo/run-demo.sh` 的人工肉眼验证，仍无基线 |
