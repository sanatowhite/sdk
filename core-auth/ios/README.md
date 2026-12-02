# AppKitAuth — 认证的协议层：会话状态、错误分类、token 存储、登出清理

> Android 对应：`:core-auth`｜依赖（机检）：`AppKitCommon`｜谁依赖它：`FeatureAuth`、Tier-3 桥 `AppKitAuthNetBridge`（把 `AuthTokenProvider` 接到 HTTP/WS 上），以及宿主

## 它做什么 / 不做什么

做四件事：

1. **值类型** —— `AuthUser`、`AuthState`（`.unknown` / `.signedOut(reason:)` / `.signedIn`）、`SignOutReason`、`AuthProvider`。
2. **协议** —— `AuthRepository`（邮箱密码/联邦登录/会话管理）、`AuthTokenProvider`（网络层要的 token）、`SessionScopedStore`（登出时清什么）、`TokenStore`（token 持久化）。
3. **错误** —— `AuthError`（struct + 18 个 `Kind`，带 `email`/`conflictID`/`provider`/`code`/`underlying`）。
4. **三个可直接用的实现** —— `SessionScopedRegistry`（登出清理登记表 + `ClosureSessionScopedStore`）、`InMemoryTokenStore` 与 `KeychainTokenStore`（+ 可注入的 `KeychainBackend` / `SecurityKeychainBackend`）、以及 `InMemoryAuthRepository`（完整 `AuthRepository` + `AuthTokenProvider` 的内存实现，**只给 preview / 测试 / demo**，见下面"在 preview / 测试 / demo 里用内存实现"）。

**不做**：

- **不含任何真实登录后端。** Firebase/OAuth 一个都没有（`dependencies: []`）；`AuthRepository` 的生产实现要么由宿主自己写，要么等将来的 vendor leaf target（`../README.md` 的"vendor 实现的唯一合法位置"）。`InMemoryAuthRepository` 不是生产后端（明文内存、token 不过期、重启即丢），名字与文档都刻意写明这一点。
- **没有 no-op 实现。** 不给 `AuthRepository` 一个空实现——那会把"登录一直失败"变成运行期谜题。Android 侧同一取舍（它的 `MissingBinding` 是编译期错误；iOS 没有 DI，所以更需要在文档里说清"你必须提供一个实现"）。
- **不含 UI。** 登录页在 `FeatureAuth`。
- **不粘网络层。** 往请求里塞 `Authorization`、401 刷新重放，全在 Tier-3 桥 `AppKitAuthNetBridge` 里；`AppKitAuth` 不知道 HTTP 存在。
- **不做手机验证码流程。** 没有 `PhoneAuthEvent` / `PhoneVerificationId`（`../README.md` 待办 3）。
- **不做账号链接/匿名升级/邮箱枚举**（`linkWith*` / `unlink` / `fetchSignInMethodsForEmail` / `updateEmail` / `signInAnonymously`），理由同 Android README。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `AuthUser` | `struct`：`uid`/`email`/`displayName`/`photoURL`/`phoneNumber`/`isEmailVerified`/`isAnonymous`/`providers: Set<AuthProvider>`/`createdAtMillis`/`lastSignInAtMillis` | 已登录身份快照 | **不含 token** |
| `AuthProvider` | `enum: String, CaseIterable { password, google, apple, phone, anonymous, unknown }` | 登录方式 | 未知 provider 归 `.unknown`，不抛 |
| `AuthState` | `enum { case unknown; case signedOut(reason: SignOutReason); case signedIn(AuthUser) }` | 会话状态 | 冷启动初值**必须**是 `.unknown` |
| `AuthState.user` | `var: AuthUser?` | 已登录时取用户 | — |
| `AuthState.isSignedOut` | `var: Bool` | 确定登出？ | `.unknown` **不算**登出 |
| `SignOutReason` | `enum: String { userInitiated, sessionExpired, accountDisabled, accountDeleted, neverSignedIn }` | 登出原因 | 只是文案依赖，导航不靠它正确性 |
| `AuthError` | `struct`：`kind`/`email`/`conflictID`/`provider`/`code`/`underlying` | 认证域错误 | `Kind` 共 18 个 case（见下） |
| `AuthError.Kind` | `invalidEmail`, `invalidCredentials`, `userNotFound`, `userDisabled`, `emailNotVerified`, `emailAlreadyInUse`, `weakPassword`, `accountExistsWithDifferentCredential`, `providerNotEnabled`, `invalidPhoneNumber`, `invalidVerificationCode`, `verificationCodeExpired`, `cancelled`, `noCredentialAvailable`, `requiresRecentLogin`, `notSignedIn`, `tooManyRequests`, `network`, `unknown` | 分类 | `.invalidCredentials` 的文案必须中立；`.emailNotVerified` 是"密码对、邮箱没确认"，**不许**折进 `.invalidCredentials` |
| `AuthRepository` | `protocol: AnyObject`，见下面"方法清单" | 身份/会话契约 | 全部返回 `AppResult`，**从不 throw** |
| `AuthTokenProvider` | `protocol: AnyObject { func currentToken() async throws -> String; func refreshToken() async throws -> String }` | 给网络层的 token | 两个都是 `async`；`refreshToken` 失败抛 `AuthError` |
| `SessionScopedStore` | `protocol: AnyObject { func clearForSignOut() async }` | 登出要清的会话态 | **必须幂等、必须不抛** |
| `SessionScopedRegistry` | `init(_ stores: [any SessionScopedStore] = [])`、`register(_:)`、`var count: Int`、`func clearAll() async` | 登记表 | `clearAll()` 在锁外 `await`；不去重 |
| `ClosureSessionScopedStore` | `init(_ handler: @escaping () async -> Void)` | 用闭包当 store | 同上两条约束 |
| `StoredAuthToken` | `struct: Codable { accessToken: String; refreshToken: String?; expiresAt: Date? }` | 持久化的 token 对 | `isExpired`：`expiresAt == nil` **视为未过期** |
| `TokenStoreError` | `enum { keychainFailed(status: Int32); encodingFailed }` | token 存储错误 | `LocalizedError` |
| `TokenStore` | `protocol: AnyObject { save(_:forAccount:) throws; load(forAccount:) throws -> StoredAuthToken?; delete(forAccount:) throws }` | token 存储契约 | 仅这几处会 **throw**（与 `AppResult` 约定不同，见不变量 7） |
| `InMemoryTokenStore` | `init()` | 测试/预览 | **不要**用于上线 |
| `KeychainBackend` | `protocol { set/get/delete }`（返回 `OSStatus`） | 钥匙串原语接缝 | 让 `KeychainTokenStore` 可在无钥匙串的进程里测 |
| `SecurityKeychainBackend` | `init(accessGroup: String? = nil)` | `SecItem*` 实现 | `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` |
| `KeychainTokenStore` | `static let defaultService = "io.sanato.appkit.auth"`；`init(backend: any KeychainBackend = SecurityKeychainBackend(), service: String = defaultService)` | 生产实现 | 整个类型在 `#if canImport(Security)` 内 |
| `InMemoryAuthRepository` | `final class: AuthRepository, AuthTokenProvider`；`init(accounts: [Account] = [], federatedAccount: Account? = nil, sessionStores: [any SessionScopedStore] = [], token: String = "in-memory-token", signInDelay: Duration = .zero, initialUser: AuthUser? = nil)`；`func confirmEmail(_:) async` | **preview / 测试 / demo 用的完整实现** | 不是生产后端：明文内存、token 永不过期、不碰钥匙串 |
| `InMemoryAuthRepository.Account` | `struct: email, password, uid, displayName, isEmailConfirmed, provider`；`init(email:password:uid:displayName:isEmailConfirmed:provider:)` | 一个账号 | `uid` 缺省等于 `email`；`password` 缺省 `""`（联邦账号用） |

`AuthRepository` 的方法清单（全部 `async`、全部返回 `AppResult`）：

| 分组 | 方法 |
|---|---|
| 邮箱+密码 | `signIn(email:password:)`、`signUp(email:password:)`、`sendPasswordResetEmail(_:)`、`sendEmailVerification()`、`updatePassword(_:)` |
| 联邦登录 | `signInWithApple()`、`signInWithGoogle()` |
| 会话生命周期 | `currentState`（同步属性）、`observeState()`、`signOut()`、`deleteAccount()`、`reauthenticateWithPassword(_:)`、`reloadUser()` |
| 能力查询 | `availableProviders() async -> Set<AuthProvider>` |

## 不变量（改代码前必读）

1. **冷启动的初值必须是 `.unknown`，`.unknown` 不算登出。** `isSignedOut` 只在 `.signedOut` 时为 `true`。违反的后果：启动页会先闪一帧登录表单，而真实会话还在恢复中——这是 `AuthState` 是 enum 而不是 `Bool` 的唯一理由（`AuthStateTests.testUnknownIsNotSignedOut` 守着）。⚠️ 这条约束在**实现方**（宿主/vendor），模块只能靠文档和测试守住"语义"。
2. **`.invalidCredentials` 的文案必须中立。** 开启邮箱枚举保护后，"密码错"和"没这个号"在后端不可区分；文案写"没有这个账号"既是错的也是隐私泄露。`AuthErrorTests.testInvalidCredentialsCopyStaysNeutral` 精确断言了字符串，并额外断言它不含 `"no account"`。
3. **`.userNotFound` 只在没有枚举保护的 backend 上出现**，不要围绕它做 UI 分支（默认后端下它永远不出现）。
4. **`SessionScopedStore.clearForSignOut()` 必须幂等、必须不抛。** 一个行为异常的 store 不能阻断登出。违反的后果：一次失败的清理会让用户**卡在已登出但数据还在**的状态。
5. **登出顺序：先 `clearAll()`，再翻成 `.signedOut`。** 这个顺序写在协议注释里，由实现方负责；颠倒了就会漏掉上一会话的缓存/socket。`SessionScopedRegistry` 只负责"都调到"，不负责顺序之外的事。iOS 的两个实现（`InMemoryAuthRepository` 与宿主的 vendor 实现）都必须这么写；Android 侧同一条契约由 `:core-auth` 的 `drainSession(stores)` 统一实现，并在 `:auth-firebase` 的 `FirebaseAuthRepository.signOut()/deleteAccount()` 里真的被调用（它曾经只在 `InMemoryAuthRepository` 里成立，生产实现悄悄跳过了——那正是这条"由实现方负责"的规则最贵的一次翻车）。
6. **`SessionScopedRegistry.clearAll()` 必须先在锁内快照、再在锁外 `await`。** `NSLock` 跨 `await` 持有是死锁（Swift 6 模式下编译器也会报）。实现里 `storeSnapshot()` 是同步私有方法，就是为了这件事。
7. **`TokenStore` 是全模块唯一 `throws` 的接口。** `AppResult` 是"跨公开边界"的约定，但 token 存储是本地同步 IO（`SecItem*`），包成 `AppResult` 只会让调用方多拆一层；`TokenStoreError` 是它自己的错误类型。**不要**为了统一而把它改成 `AppResult`（`AppKitAuthNetBridge` 依赖它能同步抛）。
8. **`StoredAuthToken.isExpired`：`expiresAt == nil` 视为「未过期」。** "不知道过期时间"不等于"已过期"；反过来会把没有 `expiresAt` 的后端判成永远需要刷新（请求风暴）。
9. **`AuthUser` 里绝不能出现 token。** token 的生命周期（分钟级、会被刷新）与这个不可变快照完全不同，放进来就会出现"用户快照里的 token 是旧的"这类问题；token 走 `AuthTokenProvider` / `TokenStore`。
10. **`AuthError` 是 struct + `Kind`，不是带关联值的 enum。** 这样测试能断言 `error.kind == .invalidCredentials` 而不必模式匹配掉关联值，`code`/`email`/`conflictID` 也能直接读。
11. **钥匙串的可访问性策略是 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`。** 后台重启后仍可读；不会被加密备份带到另一台设备。改成默认的 `WhenUnlocked` 会让后台任务拿不到 token；改成可迁移的策略等于让 token 跟着备份跑。
12. **`Security` 的类型绝不出现在公开签名里。** 构造参数、返回值、公开属性都只有 `Data`/`String`/`Int32`/`TokenStore`。这就是 ADR 0011 条件 2 在本模块的落地（`docs/ios-architecture.md` 的 vendor 四条）。
13. **`KeychainTokenStore` 在 `#if canImport(Security)` 里。** 没有 `Security` 的平台（例如 Linux）**整个类型不存在**；引用它的代码必须同样有 `#if` 或只存在于 Apple 平台 target 里。

## 最小用法（可直接复制）

```swift
import AppKitAuth
import Foundation

// ① 宿主自己实现两个协议（真实现是 vendor leaf，见 ../README.md「vendor 实现的唯一合法位置」）。
//    这里是一个"还没接后端"的诚实版本：每个登录方法都返回 providerNotEnabled。
final class MySession: AuthRepository, AuthTokenProvider {
    // Cold start must be `.unknown`: the start screen must not flash a sign-in form
    // while the persisted session is still being restored.
    private(set) var currentState: AuthState = .unknown

    func observeState() -> AsyncStream<AuthState> {
        AsyncStream { continuation in continuation.yield(currentState) }
    }

    var notEnabled: AuthError { AuthError(kind: .providerNotEnabled) }

    func signIn(email: String, password: String) async -> AppResult<AuthUser> { .failure(notEnabled) }
    func signUp(email: String, password: String) async -> AppResult<AuthUser> { .failure(notEnabled) }
    func sendPasswordResetEmail(_ email: String) async -> AppResult<Void> { .failure(notEnabled) }
    func sendEmailVerification() async -> AppResult<Void> { .failure(notEnabled) }
    func updatePassword(_ newPassword: String) async -> AppResult<Void> { .failure(notEnabled) }
    func signInWithApple() async -> AppResult<AuthUser> { .failure(notEnabled) }
    func signInWithGoogle() async -> AppResult<AuthUser> { .failure(notEnabled) }
    func signOut() async -> AppResult<Void> { .failure(notEnabled) }
    func deleteAccount() async -> AppResult<Void> { .failure(notEnabled) }
    func reauthenticateWithPassword(_ password: String) async -> AppResult<Void> { .failure(notEnabled) }
    func reloadUser() async -> AppResult<AuthUser> { .failure(notEnabled) }
    func availableProviders() async -> Set<AuthProvider> { [] }

    func currentToken() async throws -> String { "token" }
    func refreshToken() async throws -> String { throw AuthError(kind: .notSignedIn) }
}

// ② 组合根里：登记"登出时必须清掉的东西"（必须幂等、必须不抛）+ token 持久化。
//    登出顺序是先清会话态、再翻状态——顺序是实现方的责任。
func wireAuth() async throws {
    let session = MySession()
    let store: any TokenStore = InMemoryTokenStore()      // production: KeychainTokenStore()

    let registry = SessionScopedRegistry()
    registry.register(ClosureSessionScopedStore {
        // e.g. drop the in-memory cache / close the socket
    })

    _ = await session.signOut()
    await registry.clearAll()

    try store.save(
        StoredAuthToken(
            accessToken: "a",
            refreshToken: "r",
            expiresAt: Date().addingTimeInterval(3_600)
        ),
        forAccount: "uid-1"
    )
    let restored = try store.load(forAccount: "uid-1")
    if restored?.isExpired == true { /* refresh it via AuthTokenProvider.refreshToken() */ }
    try store.delete(forAccount: "uid-1")
}
```

换成真钥匙串只需要一行（service 默认为 `KeychainTokenStore.defaultService`）：

```swift
let keychain: any TokenStore = KeychainTokenStore()      // needs the app's entitlement/access group
```

要在**没有钥匙串的进程**（CI、CLI 测试）里测 `KeychainTokenStore` 的逻辑，实现一个 `KeychainBackend` 假件传进去——`core-auth/ios/Tests/AppKitAuthTests/AuthTests.swift` 里的 `FakeKeychainBackend` 就是模板（`errSecItemNotFound == -25300`）。

## 在 preview / 测试 / demo 里用内存实现

包内没有生产后端，但**预览一个"已登录"界面、写 UI 测试、跑 demo** 不该被迫自己手写 13 个方法。
`InMemoryAuthRepository` 是一个真的能用的实现（`AuthRepository` + `AuthTokenProvider`），语义与本文件一致：

```swift
import AppKitAuth

// ① preview / demo：确认过的账号 + 一个 token。不碰网络、不碰钥匙串、不碰时钟。
let repo = InMemoryAuthRepository(
    accounts: [.init(email: "demo@plaud.ai", password: "demo")],
    token: "demo-token"
)

// ② "未确认邮箱"这条流程：signUp 建出来的账号是未确认的，登录会被拒。
let fresh = InMemoryAuthRepository()
_ = await fresh.signUp(email: "new@plaud.ai", password: "pw")   // 成功，但 isEmailVerified == false
_ = await fresh.signOut()
_ = await fresh.signIn(email: "new@plaud.ai", password: "pw")   // .failure(.emailNotVerified)
await fresh.confirmEmail("new@plaud.ai")                        // 模拟用户点了验证链接
_ = await fresh.signIn(email: "new@plaud.ai", password: "pw")   // .success

// ③ 测"慢/卡住的登录"：signInDelay 是唯一的等待来源，默认为 .zero。
let slow = InMemoryAuthRepository(accounts: [.init(email: "a@b.c", password: "pw")], signInDelay: .seconds(5))

// ④ 登出顺序有测试守着：先清会话态，再翻状态。
let withStores = InMemoryAuthRepository(accounts: [...], sessionStores: [myStore])
```

它明确编码的规则（每条在 `core-auth/ios/Tests/AppKitAuthTests/InMemoryAuthRepositoryTests.swift` 里各有一个测试）：

1. 初始状态是 `.unknown`，**永远不是** `.signedOut`。`initialUser` 是唯一"启动即已登录"的入口，**没有**"启动即已登出"的入口。
2. 密码错与账号不存在都是 `.invalidCredentials`（枚举保护下本就不可区分）；账号存在但未确认邮箱是 `.emailNotVerified`。
3. `signUp` 建出的账号**未确认**：它像 Firebase 一样立刻登录，但 `isEmailVerified == false`，之后登录一律 `.emailNotVerified`，直到 `confirmEmail(_:)`。
4. `signOut()` **先** `await` 清空 `sessionStores` **再**把状态翻成 `.signedOut`——在状态回调里读 store 的界面看到的是空的。
5. 没有会话时 `refreshToken()` 抛 `.notSignedIn`（不是 `.sessionExpired`——那个 case 不存在，也不是崩溃）；
   `reloadUser`/`deleteAccount`/`updatePassword`/`sendEmailVerification` 返回 `.failure(.notSignedIn)`。
6. `observeState()` 先发当前值、再发每次变化；后到者也能拿到最终值（`bufferingNewest(1)`，与 Android 的 `StateFlow` 同一种合并语义）。

⚠️ **不是生产后端**：账号与 token 全在内存里、明文、永不过期，进程一重启就没了。名字里的 `InMemory`
与这一句就是为了让人别把它当后端。生产要么接 vendor leaf target，要么宿主自己写 `AuthRepository`。

## 常见坑 / 不要做

- **不要把 `AuthState` 的初值写成 `.signedOut(reason: .neverSignedIn)`。** 除了闪登录页，还会让"恢复会话失败"和"从来没登录过"变得不可区分。见不变量 1。
- **不要写 `AuthError(kind: .sessionExpired)`。** ⚠️ `AuthTokenProvider.refreshToken()` 的 doc comment 说"没有 refresh 能力时抛 `AuthError(.sessionExpired)`"，但 `AuthError.Kind` **没有** `sessionExpired` 这个 case（只有 `notSignedIn` / `network` / `unknown` 等）。用 `.notSignedIn`（或 `.network`）——这是注释与实现的已知不一致，见汇报。
- **不要在 `SessionScopedStore` 里抛错或做重活。** 协议没有 `throws`，实现里塞一个会失败的清理只会变成"静默漏清"。
- **不要在 `SessionScopedRegistry` 里把 `await` 放进锁。** 见不变量 6。
- **不要把 vendor 的类型带进签名。** 任何 `FIRAuth` / `GIDSignIn` 出现在 `AuthRepository` 的公开签名里，就违反了 ADR 0011 条件 2；用方即使调遍所有方法也不该需要写 vendor 的类名。
- **不要在 `.userNotFound` 上写"该邮箱没有注册"的文案。** 见不变量 2、3。
- **不要用 `InMemoryTokenStore` 上线**（重启即丢 token，用户体验是"每次启动都要重新登录"）。
- **不要给 `AuthRepository` 加 `signInAnonymously()` / `linkWith*(...)` / `updateEmail(...)`。** 这些是 Android 侧明确排除的能力（各自有一整套边界问题），要加先另开设计评审。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'SessionScopedRegistryTests'"  # 2 个：clearAll 调到每个 store、空登记表安全
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AuthStateTests'"              # 3 个：unknown 不算登出、signedOut 带原因、signedIn 暴露 user
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AuthErrorTests'"              # 2 个：中立文案、conflict 带 linking handle
swift test   # 全量跑，按 suite 名 grep "Test Suite 'TokenStoreTests'"             # 3 个：内存往返、钥匙串（假 backend）往返、过期判定
swift test   # 全量跑，按 suite 名 grep "Test Suite 'InMemoryAuthRepositoryTests'" # 13 个：InMemoryAuthRepository 的六条规则各一条
```

成功判据：XCTest 输出 `Executed N tests, with 0 failures`。

- 测试文件：`core-auth/ios/Tests/AppKitAuthTests/AuthTests.swift`（一个文件、四个 suite）+ `core-auth/ios/Tests/AppKitAuthTests/InMemoryAuthRepositoryTests.swift`（一个 suite，一条规则一个用例）。
- **没测到的**（改这些地方要自己补）：
  - `AuthRepository` / `AuthTokenProvider` 的**vendor 实现**：包内只有 `InMemoryAuthRepository`（那是 preview/demo 用的，不是后端）。对应地，Android 侧"生产实现也 drain store"这条只能用 `mockkStatic(FirebaseAuth::class)` 打桩验证（见 `:auth-firebase` 的 `FirebaseAuthRepositorySignOutTest`），真实 Firebase 在本仓跑不起来。
  - `SecurityKeychainBackend`：真 `SecItem*`（测试用 `FakeKeychainBackend`，绝不弹钥匙串授权框）。
  - `KeychainTokenStore.save` 的 `TokenStoreError.encodingFailed` 分支（`JSONEncoder` 对 `StoredAuthToken` 基本不会失败）。
  - `SessionScopedRegistry.register` 的重复注册行为（不去重，但没有用例固化这一点）。
  - `InMemoryAuthRepository` 的 `signInDelay`（测试一律用默认 `.zero`，不赌时序）与联邦登录（`signInWithGoogle/Apple`，需要 `federatedAccount` 才成功）。

## 与 Android 的差异

1. **没有 `auth-firebase` 的等价物，也没有编译期兜底。** Android 只引 `:core-auth` 会在 `hiltJavaCompile` 报 `MissingBinding`（编译期发现"没实现"）；iOS 没有 DI，宿主的 `AuthRepository` 实现是运行期才拼上去的，忘了实现的表现是"登录一直不可用"。这是 iOS 侧**能力上更弱**的一处，`../README.md` 的 vendor 段给了将来补独立 target 的四条判据。
2. **`AuthTokenProvider` 从三个方法缩到两个，且都成了 `async`。** Android：`currentIdToken(forceRefresh)`（挂起）、`cachedIdToken()`（非挂起，给 OkHttp 同步拦截器用）、`invalidateToken()`。iOS：`currentToken()`、`refreshToken()`——`AppKitNet` 的两个拦截钩子本来就是 `async`，不需要"同步读缓存"这条缝，也就没有 `invalidateToken()`。
3. **多了 `TokenStore` / `StoredAuthToken` / `KeychainTokenStore` / `KeychainBackend`。** Android 的 token 由 Firebase SDK 自己持久化，`:core-auth` 里没有等价物。iOS 侧因为（还）没有 vendor 实现，必须自己回答"token 存哪"，且要能在测试里替换掉真钥匙串。
4. **`SessionScopedStore` 从 `@IntoSet` multibinding 变成显式登记表。** Android 是 `Set<SessionScopedStore>` + Hilt；iOS 是 `SessionScopedRegistry`（+ `ClosureSessionScopedStore` 省掉一个类型），由组合根建一次并交给登出实现。
5. **少了手机号一整条能力**：`PhoneAuthEvent` / `PhoneVerificationId` / `signInWithPhoneNumber` / `resendPhoneVerificationCode` / `confirmPhoneVerificationCode` 都没有。`FeatureAuth` 的手机号两屏只做表单与导航值，提交走宿主闭包（`../README.md` 待办 3）。
6. **联邦登录没有 `activity` 参数**（`signInWithGoogle()` / `signInWithApple()`）：Android 需要 Activity 去启动登录 intent，iOS 是 `ASAuthorizationController`/系统 sheet，由实现方持有上下文。
7. **`photoUrl` → `photoURL`**（Swift 的缩写命名习惯），字段其余逐项对齐（`uid`/`email`/`displayName`/`phoneNumber`/`isEmailVerified`/`isAnonymous`/`providers`/`createdAtMillis`/`lastSignInAtMillis`）。
8. **没有 testFixtures 的 `FakeAuthRepository`**：Android 的 `testFixtures` 里有一个**录制型** stub（`nextResult`/`token` 由测试直接设定，不实现语义，只给 ViewModel 单测用）。iOS 没有 testFixtures 机制，于是把"行为型"的实现 `InMemoryAuthRepository` 直接放进库（两端都有，同名同语义），preview / demo / UI 测试都用它；录制型 stub 在 iOS 上仍由各测试文件自己写（两三个方法的事）。
9. **`refreshToken()` 的"没有会话"是 `throw .notSignedIn`；Android 的 `AuthTokenProvider` 没有这个方法**，它的"没有会话"读作 `currentIdToken(...) == null`（Android 侧同样有 `InMemoryAuthRepository`，遵守同一组规则）。这是两个接口形状不同带来的差异，不是语义差异。
10. **`.emailNotVerified` 是两端一起新增的错误种类**：在此之前 Android 的 `AuthError` 与这里的 `Kind` **都没有**"邮箱未确认"这一档，宿主只能把它折成 `.invalidCredentials`（错的，密码是对的）。新增它会让两端 `AuthErrorMessages` 的穷尽 `switch`/`when` 各多一个分支——这是本仓库"加 case 是源兼容性破坏"的唯一实际代价。
