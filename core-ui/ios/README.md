# AppKitUI — 设计系统的最小面：间距/主题 token + loading/empty/error/content 四态视图

> Android 对应：`:core-ui`｜依赖（机检）：`AppKitCommon`（**唯一**允许的内部依赖）｜谁依赖它：`FeatureSettings`、`FeatureFeedback`、`FeatureLicenses`、`FeatureUpdate`、`FeatureAuth`，以及宿主

## 它做什么 / 不做什么

做三件事：

1. `AppSpacing` —— 7 档命名间距（`xxs…xxl`）+ `View.appPadding(_:)`。
2. `AppTheme` —— 语义色 token（`accent`/`danger`/`success`/`warning`/`surface`/`onSurface`/`onSurfaceMuted`）+ `cornerRadius`，通过 environment 注入。
3. 四态视图 —— `LoadingStateView` / `EmptyStateView` / `ErrorStateView` / `StateContent`，以及决定该显示哪一个的**纯函数** `StatePresentation.mode(for:)`。

**不做**：

- **不依赖 `AppKitNet` / `AppKitData`**（机检的 `forbidden edge`）。一个能拉进网络栈/存储栈的 UI 组件库会拖慢每一次 SwiftUI preview 与截图测试，并让"谁负责装配"变含糊。
- **不含业务页面。** 设置页在 `FeatureSettings`，登录页在 `FeatureAuth`——它们都依赖本模块，反之不成立。
- **不导航。** 没有 `NavigationStack`/路由；跳转是宿主的事。
- **不持有状态。** 本模块（和整个包）的 View 全部无状态：值从参数进、意图从闭包出，没有 `@State`/`@StateObject`/`@Observable`。原因见不变量 5。
- **不做壳层。** 没有 `AppScaffold` 的对应物：安全区、导航栏、sheet 由 SwiftUI 系统组件给，SDK 再造一层只会跟宿主的导航打架。
- **不做动态取色。** 没有 Material You，也没有 `dynamicColor` 参数——`AppTheme` 的默认值全是系统语义色，Dark Mode 零配置生效。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `AppSpacing` | `enum AppSpacing: CaseIterable { case xxs, xs, s, m, l, xl, xxl }` | 命名间距刻度 | 顺序即刻度顺序，`allCases` 递增 |
| `AppSpacing.value` | `var value: CGFloat` | 2 / 4 / 8 / 16 / 24 / 32 / 48 | 数值与 Android token 对齐（见"与 Android 的差异"） |
| `View.appPadding` | `func appPadding(_ spacing: AppSpacing) -> some View` | `padding(spacing.value)` | 只为可读性，等价于 `padding(16)` |
| `AppTheme` | `struct`：`accent`/`danger`/`success`/`warning`/`surface`/`onSurface`/`onSurfaceMuted`/`cornerRadius` | 语义色 + 圆角 | 全部 `var`，可局部覆盖后往下传 |
| `AppTheme.init` | `init(accent: Color = .accentColor, danger: …, success: …, warning: …, surface: AppTheme.systemSurface, onSurface: .primary, onSurfaceMuted: .secondary, cornerRadius: CGFloat = 12)` | 自定义主题 | 默认值即"跟随系统" |
| `AppTheme.standard` | `static let standard: AppTheme` | 默认主题 | 环境值的 `defaultValue` |
| `AppTheme.systemSurface` | `static var systemSurface: Color` | `secondarySystemBackground`（AppKit 上退到窗口背景色） | 不是写死白色——这是 Dark Mode 能工作的原因 |
| `EnvironmentValues.appTheme` | `var appTheme: AppTheme` | 读当前主题 | 视图里 `@Environment(\.appTheme)` |
| `View.appTheme` | `func appTheme(_ theme: AppTheme) -> some View` | 注入主题 | 宿主在外层套**一次** |
| `StatePresentation` | `enum StatePresentation: Equatable { case loading; case empty; case error; case content(isRefreshing: Bool) }` | 四态 | **纯函数**，可单测 |
| `StatePresentation.mode` | `static func mode<Data>(for state: UiState<Data>) -> StatePresentation` | `UiState` → 四态 | 优先级：loading > error > empty > content（有 data 时永远 content） |
| `LoadingStateView` | `init(message: String? = nil)` | 全屏 spinner（可带一句说明） | 占满可用空间 |
| `EmptyStateView` | `init(title: String, message: String? = nil)` | 空态 | 文案由调用方给，SDK 只给英文默认值 |
| `ErrorStateView` | `init(message: String, retry: (() -> Void)? = nil)` | 错误态（+ 可选 Retry 按钮） | 颜色取 `theme.danger`；不自己从 error 推文案 |
| `StateContent` | `init<Data>(state: UiState<Data>, emptyTitle: String = "Nothing here yet", emptyMessage: String? = nil, onRetry: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content)` | `UiState` 的通用渲染器 | **content 闭包不接收 data**（宿主自己读 `state.data`） |

## 不变量（改代码前必读）

1. **`AppKitUI` 只依赖 `AppKitCommon`。** 加一条 `AppKitNet`/`AppKitData` 的边会被 `tools/check-module-graph.swift` 直接判 `forbidden edge` 并给理由，而不是等你发现 preview 变慢。
2. **`StatePresentation.mode` 的优先级是 loading > error > empty > content，且"有 data 就永远 content"。** 三者的判据是"有没有 data"而不是"有没有 isLoading"：`isLoading && data == nil` → `.loading`；`error != nil && data == nil` → `.error`；`data == nil` → `.empty`；否则 `.content(isRefreshing: state.isLoading)`。违反的后果很具体：刷新失败时会把已经展示的内容整块换成错误页（`.content` 那条分支就是为"失败但旧数据还在"存在的）。
3. **四态的判定必须是纯函数。** 判定写在 `body` 里就只能靠截图测试，而这个仓库没有截图基线机制（`swift test` 在 macOS 宿主上跑）。`StatePresentationTests` 用 6 个用例覆盖了 `mode(for:)` 的每条分支——这是全模块唯一被单测覆盖的"逻辑"。
4. **`StateContent` 把 `UiState<Data>` 压成 `UiState<Bool>`，content 闭包不拿 data。** 两个理由：boxing payload 只为了传一个"有没有值"的事实是纯浪费；同时允许 `Data` 是任意类型（值、数组、view model）而不用多一层闭包签名。改成 `content(Data)` 会让宿主要在闭包里再解一次可选。
5. **本模块所有 View 必须无状态。** SwiftUI 的 `@State` 是宏（`SwiftUIMacros`），纯 Command Line Tools 工具链下不可用，`swift test` 会编不过。宿主持有状态是自己的事（`@State` 在宿主的 target 里完全没问题）。
6. **`AppTheme` 走 environment，不写全局可变单例。** `AppTheme.standard` 是 `let`，每个视图用 `@Environment(\.appTheme)` 取值；加一个 `AppTheme.shared` 类型的全局变量会让 preview 之间互相污染。
7. **`surface` 默认必须是系统色。** 写死 `Color.white` 会让 Dark Mode 白屏——`systemSurface` 在 UIKit 上用 `UIColor.secondarySystemBackground`。
8. **间距不能被"顺手"改成字面量。** 布局评审靠的是"这里用 `l`、那里该用 `m`"这种可讨论的语言；散落的 `16` 无法 review。`AppSpacingTests` 断言刻度严格递增且与 Android 的 5 个共有值一致。

## 最小用法（可直接复制）

```swift
import AppKitCommon
import AppKitUI
import SwiftUI

// A state-less screen: the host owns the state, this view only renders it.
struct DocumentsView: View {
    let state: UiState<[String]>
    let onRetry: () -> Void

    var body: some View {
        StateContent(
            state: state,
            emptyTitle: "No documents",
            emptyMessage: "Scan a document to see it here.",
            onRetry: onRetry
        ) {
            // The closure does not receive the payload: the caller already owns `state`.
            ForEach(state.data ?? [], id: \.self) { name in
                Text(name).appPadding(.s)
            }
        }
        .appPadding(.l)
    }
}

// Theme once, at the root. Everything below reads it from the environment.
struct RootView: View {
    var body: some View {
        DocumentsView(state: .success(["a"]), onRetry: {})
            .appTheme(.standard)
    }
}
```

只想知道"该显示什么"（例如自己渲染、或者做测试断言）时，直接用纯函数：

```swift
let presentation = StatePresentation.mode(for: UiState<[String]>.loading(previous: ["a"]))
precondition(presentation == .content(isRefreshing: true))
```

## 常见坑 / 不要做

- **不要给本模块的 View 加 `@State` / `@StateObject` / `@Observable`。** 纯 CLT 工具链下 `@State` 宏不可用，`swift test`（以及 `./tools/build-test.sh`）会直接编不过——这不是风格问题，是工具链事实。
- **不要在 `error == nil` 之外的路径上用 `ErrorStateView(message: error.localizedDescription)`。** 本模块只负责显示你给的字符串；把 `AppError` 的分类文案硬塞进共享组件，会让所有页面的错误文案一起变成英文技术术语。文案的本地化是宿主/`Feature*` 的责任。
- **不要写死颜色**（`Color.white` / `.black` / 自定义灰）。用 `theme.surface`、`theme.onSurfaceMuted` 之类语义 token，否则 Dark Mode 只在你自己测试的那个 scheme 下正确。
- **不要在一个视图里重复套 `.appTheme(...)`。** 主题是环境值，外层套一次即可；每个视图各套一次会让"这个页面到底用了哪个主题"变成逐个文件去找。
- **不要给 `StateContent` 加"自动把错误转成文案"的能力。** 它现在是 `state.error?.localizedDescription ?? "Something went wrong"`——一个刻意很钝的兜底。智能分类属于页面层，不属于共享组件。
- **不要在 `AppKitUI` 里 import `AppKitNet`/`AppKitData`**，即使只是为了某个 `enum`。图脚本报 `forbidden edge`，而且会让 `FeatureLicenses` 这种纯静态页也传递依赖网络栈。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'StatePresentationTests'"  # 6 个：首载、刷新保内容、无兜底错误、错误保内容、全空、空集合
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AppSpacingTests'"         # 2 个：刻度严格递增不重复、5 个 token 与 Android 对齐
```

成功判据：XCTest 输出 `Executed N tests, with 0 failures`。

- 测试文件：`core-ui/ios/Tests/AppKitUITests/StatePresentationTests.swift`（两个 suite 同文件）。
- **没测到的**（改这些地方要自己补，或者去跑 Demo 肉眼验）：
  - **所有 View 的渲染**：本仓库没有 Roborazzi 的等价物，SwiftUI 视图在 `swift test` 里无法断言。渲染验证靠 `./demo/ios/run-demo.sh`（`StatesDemo.swift` 把四态各摆了 120pt 高的一块并逐 tab 截图）。
  - `AppTheme` 的 environment 注入与 `systemSurface` 的三条 `#if` 分支。
  - `View.appPadding` / `View.appTheme` 这两个扩展本身。
  - `StateContent` 的 `.content(isRefreshing: true)` 叠层（`ProgressView` 覆盖在内容上方）——只有截图能看出来。

## 与 Android 的差异

1. **Compose → SwiftUI。** `AppTemplateTheme(darkTheme, dynamicColor, content)` 没有对应物：SwiftUI 跟随系统 scheme，`AppTheme` 只是一组语义色 + 圆角，靠 `EnvironmentValues.appTheme` 往下传，`AppTheme.standard` 是默认值。"动态取色（Material You）"在 iOS 上不存在，本模块也不假装有（`AppKitData.UserSettings.dynamicColorEnabled` 只是一个被透传的开关）。
2. **间距是 7 档而不是 5 档。** Android 是 `xs/sm/md/lg/xl`；iOS 是 `xxs/xs/s/m/l/xl/xxl` = 2/4/8/16/24/32/48。两端共有的 4/8/16/24/32 数值一致（`AppSpacingTests.testTokensMatchTheAndroidScale` 守着），多出来的两档是 iOS 排版常用的 2pt 描边间距与 48pt 大留白。
3. **`StateContent` 的 content 闭包不接收数据**（Android 是 `content(data)`）。iOS 侧把"读数据"留给调用方，避免在共享组件里对 payload 做可选解包（见不变量 4）。
4. **多了一个可以单测的 `StatePresentation`。** Android 的 `StateContent` 在 Compose 里内联判定，只能靠截图测试；iOS 把判定抽成纯函数，`swift test` 就能覆盖——这是"同一件事在 iOS 上做得更可测"的正向差异，不是形状漂移。
5. **没有 `AppScaffold`。** Android 需要它来统一 `WindowInsets.safeDrawing` 与 topBar 槽；SwiftUI 的 `NavigationStack` / `safeAreaInset` / `toolbar` 已经承担这件事，再造一层壳会和宿主的导航冲突。
6. **没有 `material-icons-extended` 那类体积地雷。** 图标是 SF Symbols，由系统提供，本模块不带任何图标资源。
