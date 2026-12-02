# :core-auth

## 这是什么 / 不是什么

Provider 无关的身份/会话抽象:`AuthUser`/`AuthState`/`AuthError`/`AuthRepository`/`AuthTokenProvider`/`SessionScopedStore`。

**不是**:不含任何具体登录后端的实现——Firebase 是唯一已发布的实现(`:auth-firebase`),但这个模块对它一无所知。不含 UI(那是 `:feature-auth`)。不含网络层粘合(那是 `:auth-net-hilt`)。

## 一行接入

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-auth:1.0.0")
    // 至少还要引一个实现,目前只有:
    implementation("com.github.sanatowhite.sdk:auth-firebase:1.0.0")
}
```

⚠️ **只引 `:core-auth` 不会有任何登录功能可用**——它只是接口。`:auth-firebase` 提供 Hilt 绑定;不引它(也不自己写 `@Binds`)会在 `hiltJavaCompile` 阶段报 `MissingBinding`。这是刻意的:一个 no-op 默认实现会让"登录一直失败"变成运行期谜题,而不是编译期错误。

## AI 接入指南(可直接执行)

**要不要用这个模块**:消费方需要用户登录/会话状态时用。只需要网络栈或只需要设置存储的消费方不需要这个模块。

**接入步骤**:
1. 加坐标(见上方"一行接入"的两行——`:core-auth` 本身 + 一个实现)。
2. 注入 `AuthRepository`,监听 `authState: StateFlow<AuthState>` 决定 UI 该显示登录页还是已登录内容(`AuthState.Unknown` = 还不知道,配合 `splashScreen.setKeepOnScreenCondition`;`SignedOut`/`SignedIn` 才是确定态)。
3. 需要网络请求带上登录态的 token,加 `:auth-net-hilt`(见该模块 README)。
4. 需要现成登录 UI,加 `:feature-auth`(见该模块 README)。

**验证**:`./gradlew :app:hiltJavaCompileDebug` 编译通过即代表绑定聚合正确;运行时调用一次 `signInWithEmail`,确认 `authState` 翻转为 `SignedIn`。

**不要做的事**:见"已知限制"。

## 公开 API

- `AuthUser` — data class:`uid`/`email`/`displayName`/`photoUrl`/`phoneNumber`/`isEmailVerified`/`isAnonymous`/`providers: Set<AuthProvider>`/`createdAtMillis`/`lastSignInAtMillis`。
- `AuthProvider` — 枚举:`Password`/`Google`/`Apple`/`Phone`/`Anonymous`/`Unknown`。
- `AuthState` — sealed interface:`Unknown`(还不知道,冷启动初值)/`SignedOut(reason: SignOutReason)`/`SignedIn(user: AuthUser)`。
- `SignOutReason` — 枚举:`UserInitiated`/`SessionExpired`/`AccountDisabled`/`AccountDeleted`/`NeverSignedIn`。只是文案依赖,不是正确性依赖——拿不到具体原因时导航仍然正确,只是提示词退化成通用文案。
- `PhoneVerificationId` — `value class`,不透明句柄,包装手机验证会话 id。
- `PhoneAuthEvent` — sealed interface:`CodeSent`/`AutoRetrieved`(同设备自动填码,已直接登录)/`AutoRetrievalTimeout`/`Failed`。手机验证码流程结构性地是多次发射,唯一不返回 `AppResult` 的入口。
- `AuthRepository` — 接口:邮箱+密码(`signInWithEmail`/`signUpWithEmail`/`sendPasswordResetEmail`/`sendEmailVerification`/`updatePassword`)、Google/Apple(`signInWithGoogle(activity)`/`signInWithApple(activity)`)、手机验证码(`signInWithPhoneNumber`/`resendPhoneVerificationCode`/`confirmPhoneVerificationCode`)、会话管理(`signOut`/`deleteAccount`/`reauthenticateWithPassword`/`reloadUser`/`availableProviders`)。
- `AuthTokenProvider` — 接口:`currentIdToken(forceRefresh)`(挂起)/`cachedIdToken()`(非挂起,只读缓存,供 OkHttp Interceptor 用)/`invalidateToken()`。
- `SessionScopedStore` — `fun interface`,登出时清空用户态数据的 multibinding 挂钩(`@IntoSet`,同 `Set<Telemetry>`/`Set<AppInitializer>` 的套路)。
- `drainSession(stores)` — 上面那条契约的**唯一实现**:逐个调用 `clearForSignOut()`,顺序与重试语义都写死在这里。两个 `AuthRepository` 实现(`InMemoryAuthRepository` 和 `:auth-firebase` 的 `FirebaseAuthRepository`)都调它,所以"先清数据再翻状态"不会在两边分叉。
- `AuthError` — sealed class(`Throwable` 子类):`InvalidEmail`/`InvalidCredentials`/`UserNotFound`/`UserDisabled`/`EmailNotVerified`/`EmailAlreadyInUse`/`WeakPassword`/`AccountExistsWithDifferentCredential`/`ProviderNotEnabled`/`InvalidPhoneNumber`/`InvalidVerificationCode`/`VerificationCodeExpired`/`Cancelled`/`NoCredentialAvailable`/`RequiresRecentLogin`/`NotSignedIn`/`TooManyRequests`/`Network`/`Unknown`。
  `EmailNotVerified` 与 `InvalidCredentials` 刻意分开:密码是对的、只是邮箱没确认——报成"密码错"会让用户去重输一个能用的密码。它对已经证明过密码(或刚注册)的调用方才可见,所以不放大邮箱枚举面。
- **`InMemoryAuthRepository`** — 可直接用的内存实现(`AuthRepository` + `AuthTokenProvider`),**只给 preview / 测试 / demo 用**,见下面"在 preview / 测试 / demo 里用内存实现"。
- **testFixtures**:`FakeAuthRepository` — 纯内存实现(`AuthRepository` + `AuthTokenProvider`),`MutableStateFlow` 驱动,`Activity` 参数一律忽略,`nextResult`/`nextUnitResult`/`nextPhoneEvents`/`token` 可配置驱动测试场景。仓库里 `:core-data` 是唯一先例,这是第二个真的发布 `-test-fixtures.aar` 的模块。

## 在 preview / 测试 / demo 里用内存实现

`:auth-firebase` 是唯一的生产实现,但**预览一个"已登录"界面、写 UI 测试、跑 demo** 不该被迫接 Firebase。
`InMemoryAuthRepository` 就是一个真的能用的实现(15 个方法 + `AuthTokenProvider`),语义与本文档一致:

```kotlin
// ① preview / demo:确认过的账号 + 一个 token,不碰网络、不碰钥匙串、不碰时钟。
val repo = InMemoryAuthRepository(
    accounts = listOf(InMemoryAuthRepository.Account(email = "demo@plaud.ai", password = "demo")),
    idToken = "demo-token",
)

// ② 驱动"未确认邮箱"这条流程:signUp 建出来的账号是未确认的,登录会被拒。
val fresh = InMemoryAuthRepository()
fresh.signUpWithEmail("new@plaud.ai", "pw")   // 成功,但 user.isEmailVerified == false
fresh.signOut()
fresh.signInWithEmail("new@plaud.ai", "pw")   // Failure(AuthError.EmailNotVerified)
fresh.confirmEmail("new@plaud.ai")            // 模拟用户点了验证链接
fresh.signInWithEmail("new@plaud.ai", "pw")   // Success

// ③ 测"慢/卡住的登录":signInDelay 会被 runTest 的虚拟时间跳过,prod 里也能当骨架屏的来源。
InMemoryAuthRepository(accounts = listOf(account), signInDelay = 5.seconds)

// ④ 登出顺序有测试守着:先清会话态,再翻状态。
InMemoryAuthRepository(accounts = listOf(account), sessionStores = listOf(myStore))
```

它明确编码的规则(每条在 `InMemoryAuthRepositoryTest` 里各有一个测试):

1. 初始状态是 `Unknown`,**永远不是** `SignedOut`(否则冷启动闪一帧登录页)。只提供 `initialUser` 这一个
   启动即已登录的入口,**没有**"启动即已登出"的入口。
2. 密码错与账号不存在都是 `InvalidCredentials`(枚举保护下二者本就不可区分);账号存在但未确认邮箱是
   `EmailNotVerified`。
3. `signUpWithEmail` 建出的账号**未确认**:它像 Firebase 一样立刻登录,但 `user.isEmailVerified == false`,
   之后登录一律 `EmailNotVerified`,直到 `confirmEmail(...)`。
4. `signOut()` **先**清空 `sessionStores` **再**把状态翻成 `SignedOut`——在状态回调里读 store 的界面看到的是空的。
   清理本身走 `drainSession(stores)`(见下一节),`:auth-firebase` 用的是同一个函数。
5. 没有会话时 `currentIdToken(...)` 返回 `null`,而 `reloadUser`/`deleteAccount`/`updatePassword`/
   `sendEmailVerification` 返回 `Failure(NotSignedIn)`——不抛、不崩。
6. `authState` 是 `StateFlow`:订阅者先收到当前值,再收到每次变化;后到者也能拿到最终值。

⚠️ **它不是生产后端**:账号与 token 全在内存里、明文、永不过期,进程一重启就没了。名字里的 `InMemory`
和这一句就是为了让人别把它当后端。生产要么用 `:auth-firebase`,要么自己实现 `AuthRepository`。

⚠️ 与 testFixtures 里的 `FakeAuthRepository` 分工不同:那个是**录制型 stub**(`nextResult`/`token` 由测试
直接设定,不实现任何语义),给 ViewModel 单测用,只在测试源集可见;`InMemoryAuthRepository` 是**行为型**
实现(不设结果,自己按规则算),在生产源集里发布,给 preview / demo / 集成测试用。

## 登出清理契约(两端都由实现守着)

`SessionScopedStore` 的 KDoc 一直是**硬契约**:`signOut`/`deleteAccount` 必须清掉每一个注册的 store,
而且要在状态翻成 `SignedOut` **之前**、token 缓存被丢弃**之后**。这条契约已经踩过一次:本模块的
`InMemoryAuthRepository` 实现了它,`:auth-firebase` 的生产实现**没有**——而 `FirebaseAuthModule` 里那句
`@Multibinds Set<SessionScopedStore>` 只是让 Dagger 不报错,没有任何东西消费它,于是"注册了但永远没人清"
静默通过。用户 A 登出后,宿主 `@IntoSet` 注册的缓存 / `@Singleton` repository / 打开的 WebSocket 全部存活,
用户 B 登录读到 A 的残留。

现在的结构:

```kotlin
// 你的 store(Hilt 多绑定,每个 @IntoSet 一份)
@Provides @IntoSet
fun provideUserCache(cache: UserCache): SessionScopedStore = SessionScopedStore { cache.clear() }

// 两个实现内部都只调这一个函数,顺序不再有第二份抄写:
//   token/缓存先失效 → drainSession(stores) → 状态翻成 SignedOut
suspend fun drainSession(stores: Iterable<SessionScopedStore>)
```

`drainSession` 的规则(由 `DrainSessionTest` 守着):

- 每个 store 都**会被调用**,不提前退出;
- store 抛异常**不阻断**登出,也不影响后面的 store(KDoc 说的 "must never throw" 由这里兜底)——一个宿主
  cache 的 bug 不该把登出变成永久失败、让会话半拆;
- `CancellationException` 例外,照常上抛(那是调用方协程没了,不是 store 在捣乱)。

对应地,`:auth-firebase` 那边 `FirebaseAuthRepository` 现在接受 `Set<SessionScopedStore>`,`signOut()` /
`deleteAccount()` 在 `tokenCache.invalidate()` 之后、状态翻成 `SignedOut` 之前 drain 全部 store。
iOS 侧对应物是 `SessionScopedRegistry` + 各实现的 `clearSessionStores()`(见 `ios/Docs/modules/AppKitAuth.md`)。

## 已知限制 / 不要做的事

- **不要**给 `AuthRepository` 加 `signInAnonymously()`/`linkWithGoogle()`/`unlink()`/`fetchSignInMethodsForEmail()`/`updateEmail()`——这些是 v1 刻意排除的能力(账号链接、匿名升级、邮箱枚举都各自有一整套边界问题),需要时另开设计讨论,不要顺手加。
- **不要**把 `AuthError` 提升到 `:core-common`——领域错误跟着能力模块走(同 `:core-net` 的 `AppError`),不应该上升。
- **不要**新建 `:core-auth-hilt`——这个模块唯一的生产实现在 `:auth-firebase`,Hilt 绑定必须跟实现走,建一个只有空壳/`@Multibinds` 的 `-hilt` 模块是纯粹的清单同步负担。
- **不要**把 `InMemoryAuthRepository` 当生产实现(或给它在 `:app` 里 `@Binds` 成 `AuthRepository` 的默认绑定)——它是 preview/测试/demo 用的,账号和 token 明文放在内存里、永不过期,重启即丢。
