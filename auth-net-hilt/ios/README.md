# AppKitAuthNetBridge — 把 `AuthTokenProvider` 接到 HTTP 与 WebSocket 上：`Authorization` 注入 + 401 单飞刷新只重放一次

> Android 对应：`:auth-net-hilt`｜依赖（机检）：`AppKitAuth`、`AppKitNet`（正好这两个 Tier-1 侧）｜谁依赖它：**只有宿主的组合根**（包内任何 target 依赖它都会被图脚本判为违规）

它是"一对本来不许互相依赖的 Tier-1 模块"之间唯一允许知道两边的地方。行为刻意与 Android 的 `AuthInterceptor` + `AuthTokenAuthenticator` 一致，只有一处是**刻意的差异**（刷新失败抛 `AuthError`，见不变量 8）。

## 它做什么 / 不做什么

**做**：

- `AuthRequestAuthorizer`：`AppKitNet` 的 `HTTPRequestInterceptor` 实现。① 补 `Authorization: Bearer <token>`；② 收到 401 时强制刷新一次、**只重放一次**；③ 刷新拿到同一个 token 就放弃。
- `AuthWebSocketTokenProvider`：把 `AuthTokenProvider.currentToken()` 适配成 `AppKitNet` 的 `WebSocketTokenProvider`（socket 握手要 token，但 `AppKitNet` 不许认识 auth）。
- `AuthHeader`：`Authorization` / `Bearer ` 的唯一拼写处。

**不做**：

- 不实现任何 `AuthRepository` / `AuthTokenProvider`（那是 `AppKitAuth` 之后再往下的 vendor 层）。
- 不组装 HTTP 客户端本身：不动 `HttpClientFactory` 的签名、不加 `authenticator` 参数。宿主把 `AuthRequestAuthorizer` 传进 `HttpClientFactory(requestInterceptor:)`。
- 不做"哪些端点需要登录"的路由表：**默认**所有请求都会尝试带上 token，401 才自愈；想收紧就传 `allowedHosts`（见不变量 13）。
- 不管理登出/清会话：token 层自己负责（`SessionScopedStore` 在 `AppKitAuth`）。
- 不在重连时强制刷新 token（见不变量 11）。

## 公开 API 速查

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `AuthHeader.name` | `static let = "Authorization"` | header 名 | 只在这里拼 |
| `AuthHeader.bearerPrefix` | `static let = "Bearer "`（含空格） | 方案前缀 | 只在这里拼 |
| `AuthHeader.value(forToken:)` | `static (String) -> String` | `"abc"` → `"Bearer abc"` | — |
| `AuthHeader.token(fromValue:)` | `static (String?) -> String?` | 反解 token | 非 `Bearer ` 前缀（`Basic …`）或 `nil` → `nil` |
| `AuthRequestAuthorizer.init` | `(tokenProvider: any AuthTokenProvider, allowedHosts: Set<String>? = nil)` | 构造 | **每次构造都有自己的单飞域**，组合根只该造一个（见"常见坑"）；`allowedHosts` 默认 `nil` = 任何 host 都带 token（见不变量 13） |
| `decorate(_:)` | `async throws (HttpRequest) -> HttpRequest` | 第一次发送前装饰 | 调用点已有 `Authorization`（大小写不敏感）就不覆盖；host 不在白名单 → 原样发出 |
| `authorizeRetry(for:response:)` | `async throws (HttpRequest, HttpResponse) -> HttpRequest?` | 401 后决定是否重放 | 非 401 → `nil`；host 不在白名单 → `nil`；`Authorization` 不是自己发出去的那个 → `nil`；同 token → `nil`；刷新抛错 → 抛 `AuthError` |
| `AuthWebSocketTokenProvider.init` | `(tokenProvider: any AuthTokenProvider)` | 构造 | — |
| `token()` | `async throws -> String` | 握手用 token | 走 `currentToken()`，**不**刷新 |

`internal`（宿主拿不到，别在文档里当公开 API 用）：`SingleFlightTokenRefresh`（actor）、`AttachedTokenHistory`（记着自己发过哪些 `Authorization` 值）、`HttpRequest.headerValue(_:)`（大小写不敏感查找扩展）。

## 不变量（改代码前必读）

1. **`Authorization` 的名字与前缀只在 `AuthHeader` 里。** 两个地方拼 `"Bearer "` 就是"某个服务端中间件大小写/空格敏感"这类 bug 的来源，而且永远查不到（测试只覆盖一边）。宿主要自己写 interceptor 也用 `AuthHeader`。
2. **调用点自己设了 `Authorization` 就不覆盖——这条规则在 `authorizeRetry` 里同样成立。** 调用点设了 header 说明它是有意为之（服务 token、灰度 header）。`decorate` 里用**大小写不敏感**判断（`headers["authorization"]` 与 `"Authorization"` 是两个 key）；`authorizeRetry` 只重写**本 interceptor 自己发出去的那个值**（`AttachedTokenHistory` 记录），调用点自带的值一律 `nil`（接受这个 401）。违反了会怎样：宿主针对某个第三方 API 的固定 token 被悄悄换成了本 App 的登录 token——而这曾经真的会发生：`decorate` 遵守规则、`authorizeRetry` 不遵守，服务 token 收到 401 后被用户 token 顶替。
3. **未登录（`currentToken()` 抛 `AuthError`）时发裸请求，不在本地失败。** 公开端点必须能用；受保护端点由服务端用 401 回答——那才是诚实的答案，也是调用方能处理的东西。**注意这条只适用于 HTTP 侧**：WS 侧 `AuthWebSocketTokenProvider.token()` **原样抛** `AuthError`（不返回空串、不做"无凭证连接"），因为一次没有凭证的升级只会变成一个莫名的 401 加一个可能永不停止的重连循环（`testTheWebSocketHandshakeFailsLoudlyWhenThereIsNoToken` 钉住这一点）。
4. **只吞 `AuthError`，不许吞别的错误。** `decorate` 的 `catch is AuthError` 是精确匹配：token store 的传输/磁盘错误必须原样抛给调用方，否则"读不到 token"会被伪装成"未登录"。拦截器抛出的错误**不会**过 `AppError.classify`（这是 `AppKitNet` 的规则：凭证失败不是传输失败），所以抛什么类型调用方就收到什么类型。
5. **`authorizeRetry` 只在 401 时介入，且每个 `send` 最多被问一次。** 它的重试预算是**独立**的：不吃 `RetryPolicy.maxRetries`，也不受"只重试幂等方法"约束——凭证刷新不是传输重试，`POST` 也必须能带新 token 重放一次。违反了会怎样：POST 的 401 永远修不好，或者一次请求最多被重放 `1 + maxRetries` 次。
6. **同 token 不重放。** 刷新返回的 token 与请求上原来的**逐字相同** → `nil`（接受 401）。否则就是一发一发的"刷新 → 401 → 刷新"无限循环，只不过每次多一个往返。
7. **并发 401 只刷一次（单飞）。** 10 个请求同时 401 只允许打 1 次刷新。这不只是省流量：refresh token 轮换的后端上，N 个并发刷新会互相作废，最后把用户踢下线。实现要点是"一个 actor + 一个共享 in-flight `Task`"——**不要**改成 `withCheckedContinuation` + 手写等待队列，也不要改成 `class + NSLock`（`NSLock` 跨 `await` 持有是死锁，编译器也会拦）。
8. **刷新失败抛 `AuthError`，不让 401 冒泡。** 这是与 Android 的**刻意差异**（那边 authenticator 返回 `null`，让原 401 继续往上冒）。理由：refresh token 死了才是可行动的事实，把它压成 `HTTP 401` 会让"会话过期"和"这个接口就是不给权限"不可区分。`AuthError` 原样透传；刷新抛出 `URLError` 时归一化：连接类错误 → `.network`（UI 说"检查网络"），其余 → `.unknown`（`code` 里放 `URLError.Code.rawValue`）。宿主的错误处理分支**不能**照抄 Android。
9. **包内任何 target 都不许依赖这座桥。** 只有宿主的组合根可以（`tools/check-module-graph.swift` 机检，报错信息会解释为什么）。一旦 `AppKitNet` 依赖它，`AppKitNet` 就传递依赖 `AppKitAuth`，"不用登录的网络栈"当场不存在；`Feature*` 也不许，页面拿到的是协议，填哪个实现是组合根的决定。
10. **桥的依赖集合必须正好是 `AppKitAuth` + `AppKitNet`。** 少一条 = 它其实没在桥接；多一条 = 一次伪装成"桥"的跨层依赖。`bridgeSides` 与 `allowedDependencies` 两张表必须一致，否则脚本报 `bridge table drift`。
11. **WebSocket 握手用 `currentToken()`，不 `refreshToken()`。** 握手阶段没有 401 可以反应（升级失败就是失败），每次重连都强制刷新会把"网络抖一下"放大成 token 端点风暴。token 真死了就让服务端拒绝升级，由宿主的重连策略接手。
12. **HTTP 与 WS 两侧住在同一个 target。** 它们服务完全相同的一对 Tier-1 模块；拆两个 target 就意味着两条 `allowedDependencies`、两行映射表、两份 README 来记同一件事。
13. **token 只发给 `allowedHosts` 里的 host，默认 `nil` = 所有 host。** 两个钩子都要判断：`decorate` 不附加，`authorizeRetry` 直接 `nil`（不刷新、不重放）——只判 `decorate` 是不够的，`authorizeRetry` 发生在重定向之后，它看到的 host 可能压根没被装饰过，任何 host 的 401 都能换来一次"用新 token 重放请求"。默认 `nil` 是为了不改变现有宿主的行为，但它**不安全**（任何落地到这个 client 的 URL 都会拿到登录用户的 token，包括远程配置里读出来的、推送里带的、重定向目标）。比较只比 host、大小写不敏感（`URL.host` 是小写的，手写白名单未必）。

## 最小用法（可直接复制）

```swift
import AppKitAuth
import AppKitAuthNetBridge
import AppKitNet
import AppKitNetTelemetryBridge
import AppKitTelemetry
import Foundation

enum NetworkWiring {
    static func httpClientFactory(
        telemetry: any Telemetry,
        tokenProvider: (any AuthTokenProvider)?
    ) -> HttpClientFactory {
        HttpClientFactory(
            retryPolicy: RetryPolicy(),
            metricsSink: TelemetryNetworkMetricsSink(telemetry: telemetry),
            requestInterceptor: tokenProvider.map(AuthRequestAuthorizer.init(tokenProvider:))
        )
    }

    static func webSocketFactory(
        httpClientFactory: HttpClientFactory,
        telemetry: any Telemetry,
        tokenProvider: (any AuthTokenProvider)?
    ) -> WebSocketFactory {
        WebSocketFactory(
            session: httpClientFactory.longLivedURLSession,
            tokenProvider: tokenProvider.map { AuthWebSocketTokenProvider(tokenProvider: $0) },
            metricsSink: TelemetryWebSocketMetricsSink(telemetry: telemetry)
        )
    }

    static func authenticatedClient(tokenProvider: any AuthTokenProvider) -> any HttpClient {
        HttpClientFactory(requestInterceptor: AuthRequestAuthorizer(tokenProvider: tokenProvider)).httpClient()
    }

    /// 同一个 token 名字只从 `AuthHeader` 拼，不要自己写 "Bearer "。
    static func header(for token: String) -> String {
        AuthHeader.value(forToken: token)
    }
}
```

要点：

- `tokenProvider` 传 `nil`（宿主没接登录）时，`requestInterceptor` 也是 `nil`：**零装饰、401 不重试**，行为与这个桥存在之前完全一样。
- 组合根里**只造一个** `AuthRequestAuthorizer`，然后让 `HttpClientFactory` 分发给它产出的所有 client（`httpClient()` / `longLivedHttpClient()` 共用同一个实例）。造两个就有两个单飞域。
- 换成自己的 `HTTPRequestInterceptor` 也完全可以：协议在 `AppKitNet` 里，桥只是它的一个实现。

成功判据：

```bash
cd ios && ./tools/build-test.sh                          # ✓ module graph OK（含"包内无人依赖桥"）
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AuthRequestAuthorizerTests'"           # 401 → 刷新 → 重放成功
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AuthInterceptorWiringTests'"           # 接缝两半对得上（真实 URLSession + 桥）
```

## 常见坑 / 不要做

- **别给 `AppKitNet` 加一条 `→ AppKitAuthNetBridge`。** 看着像"复用"，实际让 `AppKitNet` 传递依赖 `AppKitAuth`。同理别把桥的代码搬进 `AppKitNet`（`HTTPRequestInterceptor` 协议留在 `AppKitNet` 只是因为它**不认识** auth）。
- **别让"调用点 header 优先"只保护 `decorate`。** 这条曾经是真实缺陷：带服务 token 的请求收到 401 后，`authorizeRetry` 把服务 token 当 stale、刷新拿到用户 token、发现不同 → **用用户 token 重放**，服务凭据在 401 之后被顶替。现在 `authorizeRetry` 只重写自己发出去的值（`AttachedTokenHistory`），调用点自带的一律 `nil`；`testCallerSuppliedTokenIsNotOverwrittenOnRetry` 守着。要加新的凭证注入路径时别绕过这个判断。
- **`AuthRequestAuthorizer` 每实例一个单飞域。** 组合根里 `authTokenProvider.map(AuthRequestAuthorizer.init(tokenProvider:))` 只该写一次；写两次就是两个刷新域，10 个并发 401 会打 2+ 次刷新（`testConcurrentUnauthorizedResponsesShareOneRefresh` 守的是"同一个实例内"）。
- **桥的测试用 `URLProtocol` 桩，不要 mock `URLSessionHttpClient`。** 这里要断言的是"第二次真的往线上发了什么 header"，只有真 `URLSession` 能证明。桩（`StubURLProtocol`）是**静态可变状态**，每个用例的 `setUp` 必须 `reset(handler:)`，否则用例之间互相污染。
- **`SingleFlightTokenRefresh` 是 `internal`。** 宿主不能复用它来合并自己的刷新——如果你的 App 还有第二条刷新路径（例如另一个 SDK），它不会被这个单飞覆盖。
- **`HttpRequest.headerValue(_:)` 是 `internal` 扩展。** 宿主自己的 interceptor 要读 header 得自己写大小写不敏感查找（`HttpResponse.header(_:)` 有公开版，`HttpRequest` 没有）。
- **别在 `decorate` 里抛非 `AuthError` 的"未登录"错误。** 它会被原样抛给调用方，`safeApiCall` 会把它当业务失败——而你本来想要的是"发裸请求"。
- **别把 WS 的 token 适配器做成"重连就刷新"。** 见不变量 11；要强制刷新得先给 `AppKitNet` 的 `WebSocketTokenProvider` 加参数（那是改协议，不是改桥）。
- **不要在任何 `Feature*` 里 import 这座桥。** 页面拿到的是 `AuthRepository` / 协议；凭证注入是组合根的事。

## 测试

`swift test` 全量跑，按 suite 名 grep：`AuthRequestAuthorizerTests` / `AuthInterceptorWiringTests`（2 个文件、4 个测试类、20 个用例）：

| 测试类 / 用例 | 守的是什么 |
|---|---|
| `AuthRequestAuthorizerTests`（12） | 401 → 刷新一次 → 用新 token 重放且最终 200（断言线上真的发了两次、两次 header 不同） |
| | 刷新失败 → 抛 `AuthError(.requiresRecentLogin)`、**不重放** |
| | 刷新失败是 `URLError(.notConnectedToInternet)` → 归一化成 `AuthError(.network)` |
| | 10 个并发 401 → `refreshCount == 1`（单飞） |
| | 刷新返回同一个 token → 不重放，401 以 `AppError.http(401)` 上报 |
| | 调用点自带 `Authorization` → 不被覆盖、不刷新 |
| | 调用点自带 `Authorization` 且收到 **401** → 不刷新、不重放，401 如实上报（`testCallerSuppliedTokenIsNotOverwrittenOnRetry`） |
| | 未登录（`currentToken()` 抛 `AuthError(.notSignedIn)`）→ 请求照发、无 header |
| | host 在白名单（大小写不同也算）→ 带 token；host 不在白名单 → 不带 token（`decorate`）、收到 401 也不刷新不重放（`authorizeRetry`）；`nil` 白名单 → 保持"任何 host 都带" |
| `AuthHeaderTests`（2） | `Bearer ` 前缀往返、`Basic`/`nil` 不被误认成 token |
| `AuthWebSocketTokenProviderTests`（1） | 握手用 `currentToken()`，`refreshCount == 0` |
| `AuthInterceptorWiringTests`（5） | 401 的 `POST` 被重放**一次**，且 body / `X-Idempotency-Key` / `Content-Type` 全在（"重放时从零重建请求"会过授权断言却毁掉每个 POST） |
| | `503` 不被当成凭证问题：`refreshCount == 0`、只发一次、`AppError.http(503)` 上抛 |
| | 前一个刷新结束后，**后一个** 401 仍能再刷（单飞槽位确实被释放） |
| | 调用点用**小写** `authorization` 也不被覆盖（`URLSession` 出站会规范化首字母，所以断的是值） |
| | WS 握手拿不到 token 时抛 `AuthError`（而不是静默地不带凭证去连接，让升级失败变成永无止境的重连） |

**测试覆盖空白**：

- 请求**没有** `Authorization` 却收到 401（stale == nil、fresh != nil → 会用 token 重放一次）。这条行为是对的，但没有用例守着。
- `decorate` 遇到**非** `AuthError` 时上抛（只有"吞 `AuthError`"这一半有覆盖）。
- 刷新**失败**之后下一次 401 能否再刷（成功路径已覆盖，失败路径没有）。
- `longLivedHttpClient()` 也带同一个 interceptor 这件事没有桥的用例（`AppKitNet` 自己覆盖了 factory 下发，但不含桥）。

## 与 Android 的差异

| 方面 | Android `:auth-net-hilt` | iOS `AppKitAuthNetBridge` |
|---|---|---|
| 401 刷新失败 | authenticator 返回 `null`，原 401 继续上抛 | **抛 `AuthError`**（`URLError` → `.network`，其余 → `.unknown`）。宿主的错误分支不能照抄 |
| 读 token | `AuthInterceptor` 同步读内存缓存（`cachedIdToken()`） | 两个钩子都是 `async`，`currentToken()` 可能真的走一次 IO（每个请求多一个 await 点，但不阻塞线程） |
| 并发 401 | `TokenRefresher`（`Mutex` + 共享 `CompletableDeferred`）合并成 1 次刷新——与 iOS 的 `SingleFlightTokenRefresh`（actor + 共享 `Task`）语义相同：同一个共享结果、失败同样扇出给所有等待者、槽位在尝试结束后释放 | 同 |
| 两套预算 | interceptor + authenticator + `RetryPolicy` | `decorate` 一次 + `authorizeRetry` 每 send 一次 + `RetryPolicy`，三者互不相干 |
| 接缝货币 | `okhttp3.Request` / `Response`（+ `runBlocking` 被官方允许） | 本模块自己的 `HttpRequest` / `HttpResponse`（`URLRequest` 刻意不作公开契约：它的 API 面跨 OS 版本漂移过） |
| WS token | `token(forceRefresh: Boolean)` | `token()` 无参数（`AppKitNet` 的协议就长这样），只能传 `currentToken()` |
| 装配 | Hilt `@Module` + `@Authenticated` qualifier + `AuthNetBindsModule` | 组合根里 `new` 出来塞进 `HttpClientFactory(requestInterceptor:)` / `WebSocketFactory(tokenProvider:)`；没有 DI 框架 |
| "包内不许用桥" | 靠约定（`:app` 是唯一消费者） | `check-module-graph.swift` 直接扫所有 library target，谁依赖桥就报错（含自然语言理由） |
| 登出关 socket | 本模块也不持有连接，要宿主注册 `SessionScopedStore` | 同（`AppKitAuth.SessionScopedRegistry`） |
