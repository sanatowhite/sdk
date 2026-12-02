# :auth-net-hilt

## 这是什么 / 不是什么

`:core-auth` 与 `:core-net` 之间的粘合桥——本仓库第二座跨 Tier-1 桥(第一座是 `:net-telemetry-hilt`)。提供:HTTP 侧的 `AuthInterceptor`/`AuthTokenAuthenticator`/`@Authenticated OkHttpClient`,以及 WebSocket 侧的 `AuthWebSocketTokenProvider`(`core-net` 的 `ws.WebSocketTokenProvider` 接口的认证实现)。

**不是**:不含任何登录后端的实现(那是 `:auth-firebase` 或其他 `AuthRepository` 实现)。不含 HTTP/WebSocket 的组装本体(那些在 `:core-net`)。

**为什么 HTTP 和 WebSocket 认证放进同一个模块**:两者服务的是完全相同的一对 Tier-1 模块(`:core-auth` × `:core-net`),没有理由为同一对模块注册两条 `allowedProjectDeps`、发布两个坐标、写两份 README。这不是"过度收敛",是仓库既有的"一对 Tier-1 模块只配一座桥"原则的直接推论。

## 一行接入

只有**同时**用了 `:core-auth`(及某个实现,如 `:auth-firebase`)和 `:core-net` 的消费方才需要它:

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-auth:1.0.0")
    implementation("com.github.sanatowhite.sdk:auth-firebase:1.0.0")
    implementation("com.github.sanatowhite.sdk:core-net:1.0.0")
    implementation("com.github.sanatowhite.sdk:auth-net-hilt:1.0.0")
}
```

## AI 接入指南(可直接执行)

**要不要用这个模块**:只有**同时**依赖 `:core-auth` 和 `:core-net` 才需要;任一边缺失都不需要加。

**接入步骤**:
1. 加坐标(见上方)。
2. 需要带认证的 HTTP 客户端:注入 `@Authenticated OkHttpClient`(而不是自己组装),它已经带上 `AuthInterceptor`(附加 token)+ `AuthTokenAuthenticator`(401 自愈,强制刷新一次)+ 可选的 `NetworkMetricsSink`。
3. 需要带认证的 WebSocket 连接:注入 `WebSocketTokenProvider`(本模块的 `@Provides` 已经绑定 `AuthWebSocketTokenProvider`),传给 `WebSocketFactory.create(tokenProvider = ...)`。
4. 想同时保留一个**不带认证**的客户端(比如打公开的状态接口)?直接注入不带 `@Authenticated` 限定符的普通 `OkHttpClient`——`:core-net`/`:net-telemetry-hilt` 提供的那条绑定完全不受这个模块影响。

**验证**:`./gradlew :app:hiltJavaCompileDebug` 编译通过;运行时发一个请求到会返回 401 的接口,确认 401 后自动重试一次(用新 token)而不是无限重试。

**不要做的事**:见"已知限制"。

## 公开 API

- `AuthInterceptor(tokenProvider, allowedHosts = null, refresher = TokenRefresher(tokenProvider))` — `okhttp3.Interceptor`,非阻塞,从 `tokenProvider.cachedIdToken()` 读缓存附加 `Authorization: Bearer <token>`;已有 `Authorization` header 时不覆盖。缓存为空**且**正好有一次刷新在飞时,会等这一次刷新(有上限,见 `TokenRefresher.awaitInFlightBlocking`)而不是发裸请求。
- `AuthTokenAuthenticator(tokenProvider, allowedHosts = null, refresher = TokenRefresher(tokenProvider))` — `okhttp3.Authenticator`,401 时强制刷新一次并重试;`response.priorResponse != null`(已经重试过一次)、host 不在白名单、拿不到新 token、或新 token 和旧的一样时放弃,不会死循环。刷新走共享的 `TokenRefresher`,**不是**每个 401 各刷一次。
- `TokenRefresher(tokenProvider)` — single-flight 刷新:同一时刻只允许一次 `invalidateToken() + currentIdToken(forceRefresh = true)`,并发的 401 全部等同一个 `CompletableDeferred`。语义与 iOS 的 `SingleFlightTokenRefresh`(actor + 共享 `Task`)一致。`@Singleton` 由 `AuthNetModule` 提供,`AuthInterceptor` 与 `AuthTokenAuthenticator` 必须共用同一个实例(否则只是不再合并刷新)。
- `@Authenticated` — Hilt qualifier,标记带认证的 `OkHttpClient`。
- `AuthWebSocketTokenProvider(tokenProvider)` — `:core-net` 的 `ws.WebSocketTokenProvider` 接口的实现,直接转发到 `AuthTokenProvider.currentIdToken(forceRefresh)`。
- `AuthNetModule` — `@Module`,提供 `TokenRefresher`/`AuthInterceptor`/`AuthTokenAuthenticator`/`WebSocketTokenProvider`/`@Authenticated OkHttpClient` 五条绑定。
- `AuthNetBindsModule` — `@Module`,`@BindsOptionalOf NetworkMetricsSink`(只有引了 `:net-telemetry-hilt` 才有真实绑定)。

## 两个安全/正确性细节(读代码前先读这段)

### 1. host 白名单默认是 `null` = 任何 host 都带 token

`AuthInterceptor(allowedHosts = ...)` 与 `AuthTokenAuthenticator(allowedHosts = ...)` 都是**可选**参数,
默认 `null` 表示"不限制"。默认值保持 `null` 是为了不改变任何现有消费方客户端的行为,但它**不安全**:
任何被打到这个 client 上的请求(重定向目标、远程配置里读出来的 URL、推送里带的链接)都会拿到登录用户的
`Authorization`。OkHttp 自己在跨 host 重定向时剥离 `Authorization`——那救不了 authenticator 那一层,
因为 authenticate() 发生在重定向之后,它看到的 host 可能压根没被 interceptor 装饰过。

```kotlin
// 知道 API host 就传进去(host 比较大小写不敏感,只比 host:不比 port/scheme)
AuthInterceptor(tokenProvider, allowedHosts = setOf("api.plaud.ai"))
AuthTokenAuthenticator(tokenProvider, allowedHosts = setOf("api.plaud.ai"), refresher = refresher)
```

不在白名单的 host:interceptor 不附加 token,**并且** authenticator 收到 401 时直接 `return null`
(不强制刷新、不重放)——否则任何一个 host 的 401 都能换来一次"用新 token 重放请求"。

`AuthNetModule` 不替你猜 host,所以默认绑定仍是 `null`。要收紧就把那两条 `@Provides` 覆盖掉,或自己 new。

### 2. 刷新是 single-flight 的(崩溃点:401 → 刷新 → 更多 401)

`AuthTokenAuthenticator` 以前每次 `authenticate()` 都独立 `invalidateToken()` + `currentIdToken(true)`,
而 `AuthInterceptor` 在缓存为空时**发裸请求**——`invalidateToken()` 恰好把缓存清空。于是刷新 RTT 窗口内
所有新请求必然 401、再各自触发一次刷新:正反馈。`IdTokenCache` 的 epoch 守卫让并发刷新只有最后一次写进
缓存,前面的全白刷;对轮换 refresh token 的后端,N 路并发刷新还能互相作废、把用户踢下线。

现在:`TokenRefresher` 里 `Mutex` 守住一个共享的 `CompletableDeferred`,10 个并发 401 只产生 **1 次**刷新,
其余 9 个等同一个结果(失败也是同一个失败——与 iOS 共享 `Task` 的语义一致);interceptor 在缓存为空且
有刷新在飞时等这次刷新(默认上限 10s,超时退回"发裸请求"而不是无限挂起)。

## 已知限制 / 不要做的事

- **不要**指望这个模块自动在登出时关闭你自己创建的 `WebSocketConnection`——本模块不持有任何具体的连接实例(URL/消息类型都是业务方决定的),你需要自己注册一个 `@IntoSet SessionScopedStore` 在其中调用你那个连接的 `close()`。
- **不要**给 `HttpClientFactory.okHttpClient()` 加 `authenticator` 参数来"更方便地"接入认证——那个签名被 `apiCheck` 冻结,且哪怕加的是带默认值的重载,也会让所有现有调用点的具名/位置参数解析出现歧义,是源码层面的破坏性变更(`apiCheck` 的 javap 快照看不出来,但真实会破坏调用方编译)。正确做法就是本模块这样:`HttpClientFactory.okHttpClient(...).newBuilder().authenticator(...).build()`,`:core-net` 一个字节不用改。
- `AuthInterceptor` 在正常路径上**不** `runBlocking`(每个请求都会被拖慢);唯一的例外是"缓存为空 **且** 已有一次刷新在飞"——那时它等这次刷新(默认 10s 上限),因为不等就会发裸请求、必然再 401、把刚触发刷新的那个循环重新点燃。`AuthTokenAuthenticator` 里的一次 `runBlocking` 是刻意的,因为 `okhttp3.Authenticator.authenticate()` 的官方契约本就允许阻塞,且从不在调用方原始线程上执行。
