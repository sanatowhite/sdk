# FeatureAuth — 6 个无状态登录屏 + 一套"导航即值"的 `AuthFlow`（`NavHost` 的 iOS 替代品）

> Android 对应：`:feature-auth`｜依赖（机检）：`AppKitAuth`、`AppKitCommon`、`AppKitUI`｜谁依赖它：宿主（页面层，包内没有消费者）

这一模块有两半，必须一起理解：

1. **6 个无状态屏幕**（`SignInScreen` / `SignUpScreen` / `ForgotPasswordScreen` / `PhoneNumberScreen` / `PhoneCodeScreen` / `AccountScreen`）——它们不持有状态、不持有 router，只渲染传进来的值、只回吐意图。
2. **一套导航值**（`AuthScene` / `AuthAction` / `AuthGraph` / `AuthFlow`）——Android 用 `NavHost` + `authGraph()` 表达的东西，这里是一个 `Equatable` 的值。**"哪条边合法"是一张可以直接断言的表**，非法边是 no-op 而不是崩栈。

## 它做什么 / 不做什么

**做**：

- 6 屏 UI + 6 个表单值（`SignInForm` / `SignUpForm` / `ForgotPasswordForm` / `PhoneNumberForm` / `PhoneCodeForm`，以及共用的 `EmailRule`、`maskPhoneNumber`）。
- 冷启动门禁判断（`AuthGate` + `AuthEntryPolicy`，含 splash 超时的非对称降级）。
- 登出**转换**的识别（`AuthSessionTransition`）。
- 登录方式的求交（`AuthPageConfig` × `AuthRepository.availableProviders()`）。
- 错误文案的唯一映射（`AuthErrorMessages` + `SignInResultMapper`）。
- 账号页的值投影（`AccountSummary`）。

**不做**：

- 不含任何后端实现（`AuthRepository` / `AuthTokenProvider` 的实现在 `AppKitAuth` 之后、由宿主提供；Firebase 之类 vendor 实现在 iOS 侧只有文档）。
- 不做网络层凭证注入（那是 `AppKitAuthNetBridge`）。
- 不做账号链接（account linking）流程：`AuthError.accountExistsWithDifferentCredential` 只落一条"用原来那个方式登录"的文案。
- **手机号登录只有 UI**：能力层没有 `signInWithPhoneNumber` / `confirmPhoneVerificationCode`（Android `:core-auth` 有）。这两屏做表单 + 导航值，发起验证会话是宿主的事——见"不变量"第 9 条与"与 Android 的差异"。
- 不提供国家区号选择器（字段要求已经是 E.164，比如 `+14155552671`）。
- 不持久化导航栈：`AuthFlow` 是可 `Equatable`/`Sendable` 的值，要不要存下来是宿主的决定。

## 公开 API 速查

### 导航值（`AuthFlow.swift`）

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `AuthScene` | `enum: signIn / signUp / forgotPassword / phoneNumber / phoneCode(verificationID:phoneNumberMasked:) / account` | 一屏 | 码屏只带**脱敏**号码；`verificationID` 原样带（短时句柄，不是长期凭证） |
| `AuthAction` | `enum: showSignUp / showForgotPassword / showPhoneNumber / codeSent(verificationID:phoneNumberMasked:) / showAccount / dismissAccount / goBack / signedIn / signedOut` | 一次跳转意图 | 一个 enum 而不是六个闭包，因为"合法边"要能被测试遍历 |
| `AuthGraph.canApply` | `static (_ action: AuthAction, at scene: AuthScene?, depth: Int = 1) -> Bool` | 这条边合法吗 | `scene == nil` 表示"auth 图外"（栈空） |
| `AuthGraph.forwardEdges` | `static (from: AuthScene?) -> [(AuthAction, AuthScene)]` | 从某屏可前进到哪些屏 | 只有 `.signIn` 有前进边；`codeSent` 不在表里（它带数据） |
| `AuthFlow` | `struct: Equatable, Sendable`；`stack: [AuthScene]`（`private(set)`） | 整个导航态 | 空栈 = auth 图不显示（宿主渲染自己的内容） |
| `AuthFlow.init` | `(stack: [AuthScene] = [.signIn])` | 构造 | 默认 `[.signIn]` |
| `AuthFlow.top` | `var AuthScene?` | 栈顶（宿主据此选屏） | 空栈 → `nil` |
| `AuthFlow.isPresentingAuthGraph` | `var Bool` | `!stack.isEmpty` | — |
| `AuthFlow.apply` | `mutating func (AuthAction) -> Bool` | 应用一个动作 | 非法边返回 `false` 且**栈不变** |
| `AuthFlow.push` / `pop` / `popToRoot` | `mutating` | 手工改栈 | **绕过 `AuthGraph`**，只有"宿主自己造一个场景"时才该用 |

`AuthGraph.canApply` 的完整规则（这就是那张表）：

| action | 何时合法 | 效果 |
|---|---|---|
| `.showSignUp` / `.showForgotPassword` / `.showPhoneNumber` | `scene == .signIn` | push 对应屏 |
| `.codeSent(_, _)` | `scene == .phoneNumber` | push `.phoneCode(_, _)` |
| `.showAccount` | `scene == nil`（栈空） | 栈变成 `[.account]` |
| `.dismissAccount` | `scene == .account` | 栈清空（回宿主内容） |
| `.goBack` | `depth > 1` | pop 一屏 |
| `.signedIn` | **永远** | 栈清空（宿主接管） |
| `.signedOut` | **永远** | 栈重置为 `[.signIn]` |

### 冷启动与登出（`AuthEntry.swift`）

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `AuthGate` | `enum: resolving / requiresSignIn / signedIn` | 启动三态 | `resolving` 既不是登录页也不是首页 |
| `AuthGate.mayShowContent` / `requiresAuthGraph` | `var Bool` | 便利判断 | 只有 `.signedIn` / 只有 `.requiresSignIn` 为真 |
| `AuthEntryPolicy.splashTimeout` | `static let = 1.5`（秒） | 与 Android `SPLASH_TIMEOUT_MILLIS` 对齐 | — |
| `AuthEntryPolicy.gate(for:)` | `static (AuthState) -> AuthGate` | 正常路径 | `.unknown` → `.resolving` |
| `AuthEntryPolicy.gateAfterSplashTimeout(for:)` | `static (AuthState) -> AuthGate` | 超时兜底 | `.unknown` → `.requiresSignIn`（**非对称**，见不变量 6） |
| `AuthEntryPolicy.initialFlow(for:)` | `static (AuthGate) -> AuthFlow` | 起始栈 | `resolving`/`requiresSignIn` → `[.signIn]`；`signedIn` → `[]` |
| `AuthSessionTransition.reason(from:to:)` | `static (AuthState, AuthState) -> SignOutReason?` | 是不是一次真的登出 | 只有 `signedIn → signedOut` 算；`nil` 表示"别反应" |

### 表单（`AuthForms.swift`）

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `EmailRule.message(for:)` | `static (String) -> String?` | 唯一的邮箱检查 | 刻意宽松（只查 `@`、`.`、不以 `@` 开头/`.` 结尾）；权威在后端 |
| `SignInForm` | `struct: Equatable`；`mode` / `email` / `password` | 登录表单 | `mode == .signUp` 时用 8 位最小长度规则；`mode == .signIn` **不查长度** |
| `SignInForm.Mode` | `enum: signIn / signUp` | — | 只影响密码强度规则与主按钮文案，**不切换屏幕** |
| `SignUpForm` | `struct`；`email` / `password` / `confirmPassword`；`static minimumPasswordLength = 8` | 注册表单 | 先报"太短"再报"不一致"（顺序有意义） |
| `ForgotPasswordForm` | `struct`；`email` | 重置表单 | 成功态 `emailSent` 不在表单里 |
| `PhoneNumberForm` | `struct`；`phoneNumber`；`static minimumLength = 9`；`maskedPhoneNumber` | 手机号表单 | 必须已带 `+` 与区号；允许空格/横线 |
| `PhoneCodeForm` | `struct`；`phoneNumberMasked` / `code` / `codeLength`(=6) / `resendSecondsRemaining`(=60) | 验证码表单 | 倒计时是**值**不是定时器 |
| `PhoneCodeForm.sanitized(_:codeLength:)` | `static (String, Int = 6) -> String` | 只留数字并截断 | 粘贴 `" 123-456 "` → `"123456"` |
| `PhoneCodeForm.accepting(_:)` | `func (String) -> PhoneCodeForm` | 返回净化后的表单 | 调用方把结果赋回去，字段永远只有数字 |
| `PhoneCodeForm.isComplete` / `canSubmit` / `canResend` | `var Bool` | 提交/重发门 | `canSubmit == isComplete`；`canResend == (resendSecondsRemaining == 0)` |
| `maskPhoneNumber(_:)` | `func (String) -> String` | `"+14155552671"` → `"+•••••••2671"` | 与 Android 逐字符一致（区号也被遮）；≤5 字符原样返回 |

### 配置与文案

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `AuthPageConfig` | `struct: Equatable, Sendable`；`emailPasswordEnabled` / `googleEnabled` / `appleEnabled` / `phoneEnabled`（全默认 `true`） | "想给哪些方式" | 意图，不是结果 |
| `AuthPageConfig.canonicalOrder` | `static [AuthProvider] = [.password, .google, .apple, .phone]` | 渲染顺序 | `anonymous` / `unknown` 永远没有按钮 |
| `enabledProviders(from:)` | `func (Set<AuthProvider>) -> [AuthProvider]` | 意图 ∩ 可用 | 纯、顺序稳定 |
| `federatedProviders(from:)` / `showsEmailPassword(from:)` / `showsPhone(from:)` | `func -> ...` | 分区判断 | 别在屏幕里再手写一遍 |
| `AuthErrorMessages.text(for:)` | `static (AuthError) -> String?` / `static (AuthError.Kind) -> String?` | 错误文案唯一映射 | `.cancelled` → `nil` |
| `SignInResultMapper.message(for:)` | `static (AppResult<AuthUser>) / (AppResult<Void>) / (any Error) -> String?` | 把仓库结果变成 `errorMessage` | 非 `AuthError` 走 `localizedDescription` |
| `AccountSummary` | `struct: Equatable, Sendable`；`init(user: AuthUser)`、`identity`、`verificationNote` | 账号页投影 | `identity` 取 `displayName → email → phoneNumber`，空串算缺失 |

### 6 个屏幕（全部 `public struct: View`，全部无状态）

| 屏幕 | init 参数（顺序即签名） |
|---|---|
| `SignInScreen` | `form: = SignInForm(), isSubmitting: = false, errorMessage: String? = nil, providers: [AuthProvider] = [.password], passwordVisible: = false, inProgress: AuthProvider? = nil, onFormChange: = { _ in }, onSwitchMode: = { _ in }, onTogglePasswordVisibility: = {}, onProviderTap: = { _ in }, onNavigateToForgotPassword: = {}, onNavigateToPhone: = {}, onSubmit: @escaping () -> Void` |
| `SignUpScreen` | `form: = SignUpForm(), passwordVisible: = false, isSubmitting: = false, errorMessage: String? = nil, onFormChange: = { _ in }, onTogglePasswordVisibility: = {}, onSubmit: @escaping () -> Void, onNavigateBack: = {}` |
| `ForgotPasswordScreen` | `form: = ForgotPasswordForm(), emailSent: = false, isSubmitting: = false, errorMessage: String? = nil, onFormChange: = { _ in }, onSubmit: @escaping () -> Void, onNavigateBack: = {}` |
| `PhoneNumberScreen` | `form: = PhoneNumberForm(), isSubmitting: = false, errorMessage: String? = nil, onFormChange: = { _ in }, onSubmit: @escaping (String) -> Void, onNavigateBack: = {}` |
| `PhoneCodeScreen` | `form: = PhoneCodeForm(), isVerifying: = false, errorMessage: String? = nil, onCodeChange: = { _ in }, onResend: = {}, onNavigateBack: = {}` |
| `AccountScreen` | `(user: AuthUser?, signingOut: = false, onSignOut: @escaping () -> Void, onNavigateBack: = {})` 或 `(summary: AccountSummary?, signingOut:, onSignOut:, onNavigateBack:)` |

`PhoneNumberScreen.onSubmit` 收到的是**已 trim 的 E.164 字符串**；`PhoneCodeScreen.onCodeChange` 收到的是**已被 `PhoneCodeForm.accepting` 净化过**的整个表单。

## 状态与导航

### 屏幕无状态

6 屏都没有 `@State`（CLT 工具链下 `@State` 宏不可用，`../../docs/ios-agents.md` 有解释）。宿主持有全部状态：

```swift
@State private var authState: AuthState = .unknown   // 从 AuthRepository.observeState() 镜像
@State private var flow = AuthFlow()
@State private var signIn = SignInForm()
@State private var message: String?                  // 已解析成文案的错误
```

- **错误面只有一个 `String?`**：屏幕收 `errorMessage: String?`，不收 `AuthError`。解析发生在宿主侧（`AuthErrorMessages.text(for:)` / `SignInResultMapper.message(for:)`）。这样屏幕不需要 import 领域错误，也让"哪一种失败显示哪句话"只有一张表。
- **密码可见性也是值**：`passwordVisible: Bool` + `onTogglePasswordVisibility`。

### 导航是值，不是 `NavHost`

`AuthFlow` 就是整个导航态。宿主 `switch flow.top` 选屏，把用户意图翻译成 `AuthAction` 调 `flow.apply(_:)`：

- **非法边是 no-op，且不污染栈**：`apply` 先问 `AuthGraph.canApply`，不合法直接返回 `false`、`stack` 一个字节都不动。例：在忘记密码屏误发 `.codeSent(...)` 不会 push 一个验证码屏（测试 `testCodeSentFromAnyOtherScreenIsIgnored` 守着）。
- **`.signedIn` 清栈**：栈变 `[]`，`top == nil`，`isPresentingAuthGraph == false`，宿主渲染自己的内容。这是 Android `popUpTo(AuthGraphRoute) { inclusive = true }` 的等价物。
- **`.signedOut` 重置为 `[.signIn]`**：不管当时在哪一屏（包括栈空、包括账号页），都回到登录。这是"用户点登出"和"服务端作废会话"**同一条**路径——Android 的 `AuthSessionHost` 就是这个角色。
- **`.account` 在 auth 图外，且只能从空栈打开**：`showAccount` 只在 `scene == nil` 时合法；打开时栈变成 `[.account]`（单元素），`dismissAccount` 把栈清空。理由：登录成功会清掉整个图，一个"只有登录之后才有意义"的页面**不能在图里**。
- **`.goBack` 在栈根是 no-op**（`depth > 1` 才合法）。栈根出去不叫返回，叫"宿主自己导航"或"已登录"。
- **`push` / `pop` / `popToRoot` 绕过 `AuthGraph`**。它们是给"宿主自己造场景"用的逃生口：屏幕上永远不该调它们，否则"哪条边合法"这张表就有第二个答案。

`AuthFlow` 是 `Equatable` + `Sendable`，所以宿主可以把它存进 `@SceneStorage` / 快照测试 / 断言里——这是 `NavHost` 给不了的性质。

### 冷启动门禁

```swift
AuthState.unknown   →  .resolving        // 显示 splash，别渲染登录页，也别渲染首页
AuthState.signedOut →  .requiresSignIn
AuthState.signedIn  →  .signedIn
```

超时兜底（`gateAfterSplashTimeout`）把 `unknown` 降到 **`.requiresSignIn`**，不是 `.signedIn`——这条不对称是刻意的，见不变量 6。

### 登出转换

```swift
if AuthSessionTransition.reason(from: previous, to: current) != nil {
    _ = flow.apply(.signedOut)
}
```

只有 `signedIn → signedOut` 返回非 `nil`。`unknown → signedOut`（全新安装）**不是**登出：把它当登出会多一次导航、多一条 `screenView`，而登录流程本来就已经在起始位置了。

## 不变量（改代码前必读）

1. **6 个屏幕全部无状态。** 没有一个 `@State`，没有一个定时器，没有一个 router。加了会怎样：`@State` 是 SwiftUI 宏，在 Command Line Tools 工具链下不可用，`swift test` 直接编不过；同时宿主再也无法用自己的 store 驱动这一屏。
2. **导航必须是值，不许引入 `NavHost`/`NavigationPath` 当真相。** `AuthFlow` 的价值在于"整段导航态可直接断言/可持久化"，也是这些行为唯一可测的地方（Android 只能靠 instrumentation test）。想在屏幕上持有一个 `NavigationStack` 就等于把这张表埋进运行时。
3. **非法边是 no-op，不许"净化"。** `apply` 返回 `false` 就够了，**不要**顺手改成"从非法处开始重建一个合法栈"。净化会让"我发错了一个动作"变成"界面莫名其妙跳到了别处"，而调用方还拿不到失败信号。
4. **`.signedIn` 清栈、`.signedOut` 重置为 `[.signIn]`，两者都从任意位置合法。** 这两条是"会话级动作"：token 可能在用户坐在任何一屏时过期。把它们限制成"只有某些屏能发"会导致会话过期时栈卡死。
5. **`.account` 在 auth 图外，且只能从空栈打开；`dismissAccount` 回到空栈（宿主内容），不是回登录页。** 违反了会怎样：登录成功清栈后账号页被一起清掉（图内的页面必然如此），或者"返回"把已经登录的用户丢回登录表单。
6. **冷启动 `unknown` 一律先当 `.resolving`；只有超时才降级，且降级到"需要登录"。** 这条不对称是有代价算过的：猜"要登录"猜错的代价是多一帧（`AuthState` 一翻转宿主就跳走），猜"已登录"猜错的代价是把用户丢在一个需要会话的屏幕上且没有任何东西能纠正。**不要**把 `unknown` 直接映射成 `.signedOut`（冷启动会闪一帧登录页），也不要映射成 `.signedIn`。
7. **`AuthErrorMessages` 里 `.invalidCredentials` 与 `.userNotFound` 必须逐字相同，`.cancelled` 必须返回 `nil`，`.unknown` 不许带 `error.code`。** 这三条是安全需求不是文案偏好：① 开了邮箱枚举保护的后端上两者是同一个错误，文案一分开就等于告诉攻击者"这个邮箱存在"；② 用户主动关掉系统登录面板不是错误，弹条横幅是在撒谎；③ 原始 code 是给日志的，泄漏到 UI 上既无意义又可能带内部标识。
8. **客户端校验永远宽松，永远让后端说了算。** `EmailRule` 只查最明显的笔误（`a+b@example.com` 必须通过）；`SignInForm` 在 `.signIn` 模式下**不**查密码长度（老账号的密码可能早于长度规则，本地拦会把人锁在门外）；`validationMessage` 只在用户开始输入后才显示（未触碰的表单不该先喊"请输入邮箱"）。
9. **手机号只有 UI，能力层没有 `signInWithPhoneNumber`。** `AppKitAuth.AuthRepository` 提供邮箱/密码、Apple、Google、登出、删号、改密、重认证，**没有**手机号登录/确认验证码（Android `:core-auth` 有）。所以：`PhoneNumberScreen` 把 trim 过的 E.164 字符串交给宿主，`PhoneCodeScreen` 只收集 6 位码；能不能真的发短信、拿不拿得到 `verificationID`，全在宿主。**当能力层补上这两个方法时，屏幕不需要改**（它们的签名已经与能力无关），只有宿主的装配要改。
10. **码屏的路由只带脱敏号码。** `.phoneCode` 的 `phoneNumberMasked` 是 `maskPhoneNumber` 的输出，`verificationID` 原样带（它是短时句柄，约一分钟过期，且屏幕必须能处理"这个句柄已失效"）。真实的手机号留在宿主内存里。违反了会怎样：SwiftUI 宿主可以把路由值记进日志/遥测，等于把完整手机号写进分析后端。
11. **验证码倒计时是值不是定时器。** `PhoneCodeForm.resendSecondsRemaining` 由宿主递减。屏幕内跑 `Timer` 会让同一屏的截图依赖"什么时候截的"。提交门是"码够长"（Android 在够长时自动提交，iOS 也不额外要求一次点击）。
12. **`providers:` 必须是"意图 ∩ 可用"的结果。** 传原始 `Set` 或 `AuthProvider.allCases` 会让一个没配置好的 Google 登录方式出现在屏幕上，点了失败。用 `AuthPageConfig.enabledProviders(from: available)`，别在屏幕里重算。
13. **`AuthFlow` 的公开面只增不改。** `stack` 是 `private(set)`，外部不能直接改；加 case 到 `AuthScene` / `AuthAction` 会让宿主的 `switch` 变成非穷尽。要加场景就同步改 `AuthGraph.canApply`、`AuthGraph.forwardEdges` 与测试。

## 最小用法（可直接复制）

```swift
import AppKitAuth
import AppKitCommon
import FeatureAuth
import SwiftUI

struct AuthHostView: View {
    /// 宿主从自己的 `AuthRepository` 观察后镜像到这里。初值必须是 `.unknown`。
    @State private var authState: AuthState = .unknown
    @State private var flow = AuthFlow()
    @State private var signIn = SignInForm()
    @State private var signUp = SignUpForm()
    @State private var forgot = ForgotPasswordForm()
    @State private var phone = PhoneNumberForm()
    @State private var code = PhoneCodeForm()
    @State private var message: String?

    private let available: Set<AuthProvider> = [.password, .google, .apple, .phone]
    private let pageConfig = AuthPageConfig(phoneEnabled: false)

    private var gate: AuthGate { AuthEntryPolicy.gate(for: authState) }

    var body: some View {
        Group {
            switch gate {
            case .resolving:
                ProgressView()                    // splash —— 不是登录页，也不是首页
            case .requiresSignIn:
                NavigationStack { screen }
            case .signedIn:
                Text("Host content")              // 宿主自己的首页
            }
        }
        .onChange(of: authState) { previous, current in
            if AuthSessionTransition.reason(from: previous, to: current) != nil {
                _ = flow.apply(.signedOut)        // 唯一的重置路径，和「用户点了登出」同一条
            }
            if case .signedIn = current {
                _ = flow.apply(.signedIn)         // 清栈，宿主接管
            }
        }
    }

    @ViewBuilder
    private var screen: some View {
        switch flow.top {
        case .signIn, .none:
            SignInScreen(
                form: signIn,
                errorMessage: message,
                providers: pageConfig.enabledProviders(from: available),
                onFormChange: { signIn = $0 },
                onSwitchMode: { mode in
                    if mode == .signUp { _ = flow.apply(.showSignUp) }
                },
                onProviderTap: { provider in Task { await signIn(with: provider) } },
                onNavigateToForgotPassword: { _ = flow.apply(.showForgotPassword) },
                onNavigateToPhone: { _ = flow.apply(.showPhoneNumber) },
                onSubmit: { Task { await submitSignIn() } }
            )
        case .signUp:
            SignUpScreen(
                form: signUp,
                errorMessage: message,
                onFormChange: { signUp = $0 },
                onSubmit: { Task { await createAccount() } },
                onNavigateBack: { _ = flow.apply(.goBack) }
            )
        case .forgotPassword:
            ForgotPasswordScreen(
                form: forgot,
                errorMessage: message,
                onFormChange: { forgot = $0 },
                onSubmit: { Task { await sendResetLink() } },
                onNavigateBack: { _ = flow.apply(.goBack) }
            )
        case .phoneNumber:
            PhoneNumberScreen(
                form: phone,
                errorMessage: message,
                onFormChange: { phone = $0 },
                onSubmit: { e164 in Task { await requestCode(for: e164) } },
                onNavigateBack: { _ = flow.apply(.goBack) }
            )
        case let .phoneCode(_, masked):
            PhoneCodeScreen(
                form: PhoneCodeForm(
                    phoneNumberMasked: masked,
                    code: code.code,
                    resendSecondsRemaining: code.resendSecondsRemaining
                ),
                errorMessage: message,
                onCodeChange: { code = $0 },
                onResend: { Task { await requestCode(for: phone.phoneNumber) } },
                onNavigateBack: { _ = flow.apply(.goBack) }
            )
        case .account:
            AccountScreen(
                user: authState.user,
                onSignOut: { Task { await requestSignOut() } },
                onNavigateBack: { _ = flow.apply(.dismissAccount) }
            )
        }
    }

    // 真实实现里这些方法调 AuthRepository（宿主自己那个），把结果过一遍 SignInResultMapper。
    private func submitSignIn() async {
        message = signIn.validationMessage
    }

    private func signIn(with provider: AuthProvider) async {
        _ = provider
    }

    private func createAccount() async {
        message = signUp.validationMessage
    }

    private func sendResetLink() async {
        message = forgot.validationMessage
    }

    private func requestCode(for e164: String) async {
        // 能力层没有 signInWithPhoneNumber：验证会话只能由宿主自己持有。
        let verificationID = "host-verification-id"
        let masked = maskPhoneNumber(e164)
        code = PhoneCodeForm(phoneNumberMasked: masked)
        _ = flow.apply(.codeSent(verificationID: verificationID, phoneNumberMasked: masked))
    }

    private func requestSignOut() async {
        // 只发请求，不改导航：导航由上面的 onChange + AuthSessionTransition 负责。
    }
}

// ── 导航是值：这五行的结果就是文档里那张表

func navigationFacts() -> [AuthScene] {
    var flow = AuthFlow()                                          // [.signIn]
    _ = flow.apply(.showSignUp)                                     // [.signIn, .signUp]
    _ = flow.apply(.codeSent(verificationID: "v", phoneNumberMasked: "+•••2671"))   // false：非法边，栈不动
    let afterIllegalEdge = flow.stack
    _ = flow.apply(.signedIn)                                       // []
    _ = flow.apply(.showAccount)                                    // [.account]（在 auth 图外）
    _ = flow.apply(.dismissAccount)                                 // []
    return afterIllegalEdge
}
```

真实实现里 `submitSignIn()` 大概是：

```swift
private func submitSignIn() async {
    guard signIn.canSubmit else { message = signIn.validationMessage; return }
    let result = await repository.signIn(email: signIn.email, password: signIn.password)
    message = SignInResultMapper.message(for: result)   // .cancelled → nil，什么都不显示
    if case .success = result { _ = flow.apply(.signedIn) }
}
```

成功判据：

```bash
cd ios && ./tools/build-test.sh            # ✓ module graph OK
swift test   # 全量跑，按 suite 名 grep "Test Suite 'FeatureAuthTests'"       # 全绿（导航表 + 文案表 + 表单规则）
./demo/ios/run-demo.sh                         # Auth tab 底部的 devBar 可以逐条走 AuthGraph 的边，
                                           # 并把 stack 打印出来（"stack: signIn → signUp"）
```

## 常见坑 / 不要做

- **`SignInForm.mode` 不再切换屏幕。** 它只影响密码强度规则和主按钮文案。要让"Create account"真的跳屏，必须把 `onSwitchMode` 接到 `flow.apply(.showSignUp)`。反过来说：**别把 `form.mode` 设成 `.signUp` 又去 push 注册屏**，那样登录屏的按钮会写着"Create account"却已经在登录屏上（历史遗留：这个模块曾经用一个屏幕做两件事）。
- **`providers:` 传原始集合 = 会显示用不了的登录方式。** 默认值只有 `[.password]`——什么都不传就没有 Google/Apple 按钮。
- **`SignInScreen` 的 `navigationTitle` 是 "Account"**（页面内的大标题才是 "Sign in"）；`AccountScreen` 的标题也是 "Account"。宿主套 `NavigationStack` 时会看到这个不一致。想改就在这里改屏幕，别在宿主里盖一层 `.navigationTitle` 然后奇怪为什么返回按钮的标题变了。
- **`AccountScreen.onSignOut` 只"请求登出"，不导航。** 它不调 `flow.apply(.signedOut)`——那是 `AuthSessionTransition` 的事。在 `onSignOut` 里顺手重置 flow 会让"用户点登出"和"服务端作废会话"走两条不同路径，出现双重导航竞态。
- **别在屏幕里判断"能不能提交"以外的任何东西。** 表单的 `canSubmit` 只做本地校验；真正的可用性（provider 是否配置、账号是否被禁用）只能来自后端。想在本地拦"密码太短"就必须接受"老账号进不来"。
- **`errorMessage` 与校验消息不同：错误优先。** 屏幕内部的规则是 `error ?? (hasInput ? validation : nil)`（`authVisibleMessage`，`internal`）。宿主自己拼屏时必须照抄这个优先级，否则会出现"后端说密码错，界面却提示'请输入邮箱'"。注意它是 `internal`，宿主**用不了**这个函数，只能自己实现同一套规则。
- **不要把真实手机号塞进 `AuthScene.phoneCode`。** 只有 `phoneNumberMasked`。宿主自己拿 `phone.phoneNumber` 去发验证码。
- **`PhoneCodeForm` 的码长默认 6，倒计时默认 60 秒。** 后端不同就传 `codeLength:`；倒计时自己递减 `resendSecondsRemaining`（别在屏幕里跑 Timer）。
- **`AuthEntryPolicy.gateAfterSplashTimeout` 只在真的超时后调。** 每次状态变化都调等于把"还在读盘"永远降级成"需要登录"。
- **不要在屏幕里持有 `AuthRepository`。** 6 屏一个都不 import 具体仓库（只有 `SignInScreen` / `AccountScreen` import 了 `AppKitAuth` 的值类型）。把仓库塞进屏幕就等于让这一层知道后端。
- **`AuthGraph.forwardEdges` 只列了无数据的边。** 别指望它包含 `codeSent`（它的目标场景带关联值，硬造占位值会让表格撒谎）。
- **文案全硬编码英文**（含 `AuthErrorMessages` 的 16 条）。Android 用 `stringResource`。多语宿主目前只能 fork 这一层——这是已知缺口。

## 测试

`swift test   # 全量跑，按 suite 名 grep "Test Suite 'FeatureAuthTests'"`（5 个文件，全是纯逻辑）：

| 文件 | 守的是什么 |
|---|---|
| `AuthFlowTests` | 起始栈、三条前进边、`codeSent` 只从 `.phoneNumber` 合法且只带脱敏号码、非法边不污染栈、`signedIn` 清栈、`signedOut` 从任意栈（含空栈与 `.account`）重置、`.account` 只能在图外打开/关闭、栈根 back 是 no-op、`forwardEdges` 与屏幕发出的动作一致、`popToRoot` |
| `AuthEntryPolicyTests` | `unknown → resolving`（且不算登出）、`signedOut → requiresSignIn`、超时把 `unknown` 降成 `requiresSignIn` 且**不**降级已登录、`splashTimeout == 1.5`、`initialFlow` 三态、只有 `signedIn→signedOut` 算登出、`AccountSummary.identity` 的三级回退与空串、`verificationNote` 只在"有邮箱且未验证"时出现、providers 按声明序 |
| `AuthErrorMessagesTests` | `invalidCredentials == userNotFound` 且逐字相同、文案里不出现 "no account"/"unknown email"/"not found"、`.cancelled → nil`、其它 17 种都有非空文案、`.unknown` 不泄漏 `code`、`SignInResultMapper` 只吞取消、外部错误原样透出 |
| `AuthFormsTests` | 注册的两个字段、长度先于一致性、`ForgotPasswordForm` 只校验邮箱、E.164 四条错误、掩码两个阈值、`sanitized`/`accepting`、倒计时门、`AuthPageConfig` 求交/丢弃 anonymous/顺序稳定 |
| `SignInFormTests` | 空邮箱、坏邮箱、`+` 地址通过、空密码、signUp 8 位 vs signIn 不查长度、trim 后校验 |

**测试覆盖空白**：

- `authVisibleMessage(validation:hasInput:error:)`（"错误优先、未输入不喊"这条规则）没有直接测试——它只被屏幕内部用，而屏幕没有测试。
- `EmailRule.message(for:)` 单独调用没有用例（只通过表单间接覆盖），`"a@b."`、`"a.@b.com"`、纯空白等边角没断言。
- `AuthProviderLabel.text(for:)`（6 条按钮文案）没有断言。
- 6 个屏幕的渲染、`SignUpScreen`/`PhoneNumberScreen` 的 UIKit 分支（`keyboardType`/`textContentType`）一行都没测。
- `AuthFlow.push/pop/popToRoot` 绕过图的用法没测（也没有约束说"不许用"）。
- `AuthEntryPolicy.initialFlow(for: .resolving)` 是"宿主不该用"还是"该用"没有文档化断言（当前返回 `[.signIn]`）。

## 与 Android 的差异

| 方面 | Android `:feature-auth` | iOS `FeatureAuth` |
|---|---|---|
| 导航 | `NavHost` + `authGraph(navController, config, onSignedIn)`，路由是 `@Serializable` 的 `AuthGraphRoute`/`SignInRoute`/… | 导航是值：`AuthFlow`（`Equatable`,`Sendable`），宿主 `switch flow.top`。**可断言、可持久化**，也没有 `NavHost` 那种"栈里有你看不见的状态" |
| 登出清栈 | `AuthSessionHost` 包住宿主 `NavHost`，`onSignedOut` 回调里做 `navigate { popUpTo(...) inclusive }` | `AuthSessionTransition.reason(from:to:)` + `flow.apply(.signedOut)`；没有宿主回调，只有值的重置 |
| 冷启动门禁 | `AuthEntryViewModel.signInRequired: StateFlow<Boolean?>`（`null` = 不知道） | `AuthEntryPolicy.gate(for:)` 三态纯函数；超时降级是 `gateAfterSplashTimeout` |
| 账号页 | `AccountRoute` 与 auth 图平级 | `AuthScene.account`，同样在 auth 图外，且**只能从空栈打开** |
| 手机号 | `:core-auth` 有 `PhoneAuthEvent` / `PhoneVerificationId` / `confirmPhoneVerificationCode` | **只有 UI**：能力层没有这两个方法（`README.md` 待办 3），`verificationID` 由宿主产生 |
| 重发验证码 | 需要原始手机号 → 走"返回上一屏重新发送" | `PhoneCodeScreen.onResend` 直接回调，宿主自己持有号码；倒计时是值 |
| 国家区号 | 没有选择器，要求 E.164 | 同（刻意对齐） |
| 掩码 | `maskPhoneNumber` | 逐字符一致，含"≤5 字符不遮"的阈值 |
| 错误文案 | `stringResource` + `authErrorMessage(error)` | `AuthErrorMessages`（硬编码英文），**分组规则必须一致**（`invalidCredentials` ≡ `userNotFound`） |
| 账号链接 | v1 刻意不做 | 同 |
| `SignInScreen` 取消入口 | 没有返回/取消（说明见其 README） | 也没有 `onCancel`；宿主可自己包一层返回按钮，或直接 `flow.apply(.signedOut)` |
| Hilt | `XxxRoute` + `hiltViewModel()` | 无 Route 层；6 屏都是无状态 `View` |
| 截图基线 | Roborazzi（未录制） | 无（`Demo/run-demo.sh` 人工肉眼） |
