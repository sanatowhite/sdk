# FeatureLicenses — 开源许可清单页 + 可注入的数据源，零接线也能编译

> Android 对应：`:feature-licenses`｜依赖（机检）：`AppKitUI`｜谁依赖它：宿主（页面层，包内没有消费者）

一句话：**数据从哪来是宿主的事，这一模块只保证"同样的输入永远渲染成同样的顺序"。** 依赖只有 `AppKitUI`，所以它是唯一可以单独被拿走的 feature 模块。

## 它做什么 / 不做什么

**做**：

- `LicenseEntry`：一条归属信息（名字、可选版本、许可证名、可选链接）。
- `LicenseCatalog.grouped(_:)`：按许可证名分组、组内按库名排序、按 `name@version` 去重。
- `LicenseCatalog.load(from:)`：从 `LicenseDataSource` 异步取列表；`nil` 源 → 空数组。
- `LicenseCatalog.count(_:)`：去重后的总数（"12 open-source components"这种副标题用）。
- `LicensesScreen`：分组 `List`，空列表渲染 `EmptyStateView("No third-party components")`。
- 两个现成数据源：`EmptyLicenseDataSource`（默认，什么都不声明）与 `StaticLicenseDataSource`（固定数组）。

**不做**：

- **不生成许可数据**。Android 靠 AboutLibraries Gradle 插件在构建期吐 `R.raw.aboutlibraries`；SwiftPM 没有等价物，所以 iOS 侧唯一合法的数据来源是宿主（生成 JSON / 手写数组 / 运行时扫包）。
- 不联网抓 license 文本。
- 不展示许可全文（只展示名字/版本/链接，点链接跳到宿主浏览器）。
- 不做"返回"按钮（Android 的 `onNavigateBack` 在 iOS 侧没有对应参数：宿主用 `NavigationStack` 的系统返回）。
- 不含任何文案注入点：标题与空态文案是硬编码英文。

## 公开 API 速查

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `LicenseEntry` | `struct: Identifiable, Equatable, Sendable` | 一条归属 | `id == "\(name)@\(version ?? "-")"`，所以 `name + version` 决定唯一性，**licenseName 不参与** |
| `LicenseEntry.init` | `(name:version: String? = nil, licenseName:url: String? = nil)` | 构造 | `url` 是 `String`，渲染时才尝试 `URL(string:)` |
| `LicenseDataSource` | `protocol: AnyObject`；`licenseEntries() async -> [LicenseEntry]` | 数据源接缝 | 顺序无所谓，重复项由 `grouped` 去重 |
| `EmptyLicenseDataSource` | `final class`，`.shared` / `init()` | 默认：没有第三方组件 | 与"这个包什么都不依赖"一致 |
| `StaticLicenseDataSource` | `final class`，`init(entries:)`、`allEntries()`、`licenseEntries()` | 固定数组 | `allEntries()` 给"已经拿着数组、不想 await"的宿主 |
| `LicenseCatalog.grouped` | `static (([LicenseEntry]) -> [(license: String, entries: [LicenseEntry])])` | 分组 + 排序 + 去重 | 组按 license 名大小写不敏感升序；组内按库名大小写不敏感升序 |
| `LicenseCatalog.load` | `static (from: (any LicenseDataSource)? = nil) async -> [LicenseEntry]` | 取数 | `nil` → `[]` |
| `LicenseCatalog.count` | `static (([LicenseEntry]) -> Int)` | 去重后计数 | 与页面上实际渲染的行数一致 |
| `LicensesScreen.init` | `(entries: [LicenseEntry] = [])` | 页面 | 默认空数组，所以 `LicensesScreen()` 编得过 |

## 状态与导航

`LicensesScreen` 是**纯无状态**的：它没有 `@State`、没有 `.task`、没有加载态。`entries` 是入参，页面只做分组与渲染。

- 取数是宿主的责任：在 `.task {}` / 自己的 store 里 `await LicenseCatalog.load(from: source)`，然后把结果重新传下来（见"最小用法"）。
- 这里没有"加载中"概念：空数组就是"没有第三方组件"，**不是**"还没加载好"。如果宿主异步取数，第一帧会显示空态一瞬——想要避免就在屏幕上挂一个自己的 loading 门（`AppKitUI` 的 `StateContent` / `UiState`），不要指望这一屏替你区分。
- 导航：只有"点链接"。`url` 能解析成 `URL` 时渲染 `Link`，否则该行只有文字（不会崩、也不会变灰）。

## 不变量（改代码前必读）

1. **`LicenseEntry.id == "\(name)@\(version ?? "-")"`，去重就靠它。** 违反了会怎样：同一个库在两个不同许可证下出现（例如双许可 `MIT OR Apache-2.0` 被写成两条），只会保留**先出现**的那一条，页面静默少一行归属——这是合规风险而不是显示问题。要保留两条就给它俩不同的 `name` 或 `version`。
2. **`grouped` 必须自己决定顺序，不能沿用数据源顺序。** 数据源可能是构建期生成的 JSON，顺序不稳定；"每次启动许可页排序都不一样"这种 bug 没有截图测试能抓到，所以排序规则写在 `grouped` 里而不是让宿主排。
3. **排序一律大小写不敏感。** `sorted { $0.name.lowercased() < $1.name.lowercased() }`：否则 `Zeta` 会排在 `alpha` 前面（大写字母码点更小）。
4. **空列表 → 空态，不是空白页。** `EmptyStateView(title: "No third-party components", message: ...)` 同时承担"确实没有"与"忘了接数据源"两种情况的解释；把它换成空白 `List` 会让第二种情况看起来像 bug。
5. **`LicenseCatalog.count` 必须等于渲染行数。** 它走的是同一个 `grouped`，所以"副标题写 12、列表里 11 行"这种不一致不会出现。要改去重规则就只改 `grouped`——别在 `count` 里另写一套。
6. **这一模块不许依赖 `AppKitNet` / `AppKitData`。** 它是"最小的那个 feature 模块"（和 Android `:feature-licenses` 一样只依赖 UI 层），加边会让"单独拿走许可页"这件事失真，图脚本也会拦（`Feature*` 只允许 Tier 0/1 中的特定集合）。
7. **`url` 是 `String` 而不是 `URL`。** 这样一条坏链接只是不渲染链接，而不是让整个数据源构造失败。别"顺手"改成 `URL`：那会把校验推到宿主构造 `LicenseEntry` 的地方，一个拼错就让整页取数失败。

## 最小用法（可直接复制）

```swift
import FeatureLicenses
import SwiftUI

struct LicensesHostView: View {
    private let source = StaticLicenseDataSource(entries: [
        LicenseEntry(name: "AppKit", version: "1.0.0", licenseName: "MIT"),
        LicenseEntry(
            name: "Retrofit",
            version: "3.0.0",
            licenseName: "Apache-2.0",
            url: "https://github.com/square/retrofit"
        ),
    ])

    @State private var entries: [LicenseEntry] = []

    var body: some View {
        LicensesScreen(entries: entries)                      // 零接线是 LicensesScreen()
            .task { entries = await LicenseCatalog.load(from: source) }
    }
}
```

三种接线方式，按成本从低到高：

```swift
LicensesScreen()                                                   // 什么都不声明（诚实的空态）

LicensesScreen(entries: StaticLicenseDataSource(entries: [
    LicenseEntry(name: "AppKit", licenseName: "MIT"),
]).allEntries())                                                   // 手写数组

let entries = await LicenseCatalog.load(from: MyGeneratedManifest())  // 构建期生成的 JSON / 清单
LicensesScreen(entries: entries)
```

成功判据：

```bash
cd ios && ./tools/build-test.sh                # ✓ module graph OK
swift test   # 全量跑，按 suite 名 grep "Test Suite 'FeatureLicensesTests'"       # 全绿
./demo/ios/run-demo.sh                             # 宿主接了许可页的话：分组正确、同一许可证下的库按字母序
```

## 常见坑 / 不要做

- **不要指望它替你发现"许可页是空的"。** 空态文案里写着"…or no LicenseDataSource was supplied"，但它不会区分两种情况。上线前确认自己的数据源真的产出了条目。
- **同名同版本、不同许可证 → 只剩一条。** 见不变量 1。双许可要写两个不同 `version` 或直接合成一个 `licenseName: "MIT OR Apache-2.0"`。
- **许可证名的大小写是分组键。** 数据源里同时出现 `MIT` 和 `mit` 会得到两个分组，而这两组的相对顺序**没有保证**（排序键是 `lowercased()`，两个桶的键相等时 Swift 的 `sorted` 不稳定）。数据源要统一大小写。
- **不要给 `LicensesScreen` 加 `@State` 或 `.task`。** 它现在能在 CLT 工具链下编（`@State` 是宏，CLT 下不可用），加了就再也编不过——`../../docs/ios-agents.md` 的"库里的 View 一律无状态"说的就是这件事。
- **不要在 `FeatureLicenses` 里 import `AppKitCommon`。** 现在不需要（`LicenseEntry` 自带 id），加了就是一条多余的边。
- **别把 `LicenseCatalog.load` 改成同步。** 数据源可能是异步的（读文件、扫 bundle）；改成同步会逼宿主在 UI 线程读盘。
- **别把链接渲染成 `Button` 自己打开 URL。** `Link` 已经处理了"能不能打开"（解析失败就不渲染），自己实现就得重复这套判断。

## 测试

`swift test   # 全量跑，按 suite 名 grep "Test Suite 'FeatureLicensesTests'"`（2 个文件）：

| 文件 | 守的是什么 |
|---|---|
| `LicenseCatalogTests` | 按许可证分组且两组都排序、同一条目重复三次只留一条、同库不同版本保留两条、空输入无分组 |
| `LicenseDataSourceTests` | `nil` 源与 `EmptyLicenseDataSource` 都返回空、`StaticLicenseDataSource` 同步/异步两种取法一致、`load` 保留源顺序而分组自己排序、重复条目在 `count` 里只算一次 |

**测试覆盖空白**：

- `LicensesScreen` 的渲染（空态、分组、`Link` 只在 `url` 可解析时出现）一行没测，iOS 侧也没有截图基线。
- `LicenseEntry.id` 的 `version == nil` → `"-"` 分支没测（比如 `name: "Lib"` 与 `name: "Lib", version: "-"` 会撞成同一条，没有测试指出这一点）。
- 大小写不敏感排序只在库名上被断言过，**许可证名**的分组/排序没有专门的用例。
- 大小写不同但相等的许可证名（`MIT` vs `mit`）的桶顺序不稳定这件事，没有任何测试或文档约束（见"常见坑"）。

## 与 Android 的差异

| 方面 | Android `:feature-licenses` | iOS `FeatureLicenses` |
|---|---|---|
| 数据来源 | AboutLibraries Gradle 插件离线生成 `R.raw.aboutlibraries`（**前置条件**：消费方 app 模块 apply 插件） | `LicenseDataSource` 协议注入；没有生成器，宿主自己产 |
| 页面入口 | `LicensesScreen(librariesRawRes:onNavigateBack:)` + `licensesGraph(navController, librariesRawRes:)` | `LicensesScreen(entries:)`；没有图函数、没有返回回调 |
| 漏配的后果 | 编译期找不到资源（好） | 运行时得到空态（安静，需要宿主自查） |
| 去重/排序 | 由 AboutLibraries 的输出决定 | 由 `LicenseCatalog.grouped` 决定（可测、跨平台无关） |
| 计数 | 无公开 API | `LicenseCatalog.count(_:)`（去重后） |
| 文案 | `appkit_licenses_title` 字符串可覆盖 | 硬编码英文（'Open-source licenses' / 空态两行） |
| `apiCheck` | 刻意不接（Compose 签名会漂移） | 不适用（Swift 包没有 apiCheck；`Feature*` 的公开面靠 review 守） |
