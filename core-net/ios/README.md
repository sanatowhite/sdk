# AppKitNet — HTTP 传输 + 重试 + 错误分类 + 长连接 + 网络状态

> Android 对应：`:core-net`｜依赖（机检）：`AppKitCommon`（唯一的内部依赖；**不许**依赖 `AppKitAuth`/`AppKitTelemetry`/任何桥）｜谁依赖它：`AppKitDownloadKit`、Tier-3 桥 `AppKitAuthNetBridge` 与 `AppKitNetTelemetryBridge`，以及宿主

## 它做什么 / 不做什么

做五件事：

1. **HTTP 传输** —— `HttpClient` 协议 + `URLSessionHttpClient`；`HttpRequest`/`HttpResponse` 是本模块自己的货币（不是 `URLRequest`）。
2. **重试** —— `RetryPolicy` + `RetryInterceptor.decide(...)`（纯函数，可单测），退避与 `Retry-After` 的实际等待由 client 执行。
3. **错误分类** —— `AppError`（`http`/`timeout`/`noConnectivity`/`ssl`/`serialization`/`unknown`）+ `safeApiCall`。
4. **长连接** —— `WebSocketFactory` / `WebSocketConnection` / `ManagedWebSocketConnection`（自带重连循环）+ `WebSocketMetricsSink`（唯一埋点出口）。
5. **接缝** —— `HTTPRequestInterceptor`（凭证/追踪）、`NetworkMetricsSink`（耗时）、`WebSocketTokenProvider`（握手凭证）、`NetworkMonitor`（在线状态）。

**不做**：

- **不认识 `AppKitAuth`、也不认识 `AppKitTelemetry`。** 凭证接缝是 `AppKitNet` 自己拥有的协议，实现放在 Tier-3 桥里（Android：`:auth-net-hilt` / `:net-telemetry-hilt`）。给 `AppKitNet` 加一条指向桥的边，会让它传递依赖 auth，"不用登录的网络栈"当场不存在——图脚本会 `forbidden edge`。
- **不定义具体后端的 API/DTO。** 没有 Retrofit 的等价物：调用方自己拼 `HttpRequest`、自己 `decode`。
- **不暴露 `URLRequest`。** 它的 API 面跨 OS 版本漂移过；要改 `cachePolicy` 这类 `URLRequest` 专有属性目前做不到（刻意边界）。
- **不做下载队列/断点续传**（那是 `AppKitDownloadKit`，它从本模块拿 `longLivedURLSession` 与 `NetworkMetricsSink`）。
- **不自动重连 raw 连接。** `makeConnection` **一次尝试，永不重试**；要重连必须显式用 `makeManagedConnection`。
- **不做 TLS pinning / 请求签名**（见 ADR 0014，Android 侧的签名与设备注册在 iOS 没做）。

## 公开 API 速查

### 请求 / 响应 / 客户端

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `HTTPMethod` | `enum: String { get, post, put, patch, delete, head, options }` | 方法 | 幂等集合 = `get/head/options/put/delete` |
| `HttpRequest` | `struct { var url: URL; var method: HTTPMethod; var headers: [String: String]; var body: Data?; var timeout: TimeInterval?; var routeTemplate: String? }` | 请求货币 | `routeTemplate` 是**指标标签**，写模板不写具体路径 |
| `HttpRequest.json` | `static func json<T: Encodable>(_ url: URL, method: HTTPMethod = .post, body: T, headers: [String: String] = [:], routeTemplate: String? = nil, encoder: JSONEncoder = JSONEncoder()) throws -> HttpRequest` | 编码 JSON body | `Content-Type` 只在调用方没设时才补；**不设 `timeout`** |
| `HttpResponse` | `struct { var status: Int; var headers: [String: String]; var body: Data }` + `isSuccessful`（200…299） | 响应货币 | `header(_:)` 大小写不敏感 |
| `HttpResponse.decode` | `func decode<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder()) throws -> T` | 解码 | 失败一律抛 `AppError.serialization` |
| `HttpResponse.bodyString` | `var: String?` | UTF-8 文本 | — |
| `HttpClient` | `protocol: AnyObject { func send(_:) async throws -> HttpResponse; func sendAcceptingHTTPErrors(_:) async throws -> HttpResponse }` | 唯一 HTTP 入口 | `send` 对非 2xx 抛 `AppError.http` |
| `URLSessionHttpClient` | `init(session: URLSession = .shared, retryPolicy: RetryPolicy = RetryPolicy(), metricsSink: NetworkMetricsSink? = nil, requestInterceptor: (any HTTPRequestInterceptor)? = nil, redirectPolicy: HTTPRedirectPolicy = .followAny, sleeper: @escaping @Sendable (Double) async -> Void = URLSessionHttpClient.realSleep)` | 唯一实现 | 可选参数默认 `nil`/`.followAny`/真实 sleep，旧调用点行为不变 |
| `HTTPRedirectPolicy` | `enum { followAny; sameOrigin }` | `3xx` 策略 | 默认 `.followAny` = 旧行为（跟到任何源站）；`.sameOrigin` 拒绝换 scheme/host 的跳转，把 `3xx` 本身作为响应返回。见不变量 20 |
| `URLSessionHttpClient.realSleep` | `static let realSleep: @Sendable (Double) async -> Void` | 生产用的真实等待 | 测试注入自己的 sleeper，不要 sleep |
| `HttpClient.request` | `func request<T: Decodable>(_ request: HttpRequest, as type: T.Type, decoder: JSONDecoder = JSONDecoder()) async throws -> T`（扩展） | send + decode 一步 | 仍然经过 `send`（非 2xx 抛） |

### 工厂 / 重试 / 错误

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `HttpClientFactory` | `init(retryPolicy: RetryPolicy = RetryPolicy(), metricsSink: NetworkMetricsSink? = nil, requestInterceptor: (any HTTPRequestInterceptor)? = nil, baseConfiguration: URLSessionConfiguration = .default)` | 组装入口 | 超时只在这里决定 |
| `HttpClientFactory.defaultRequestTimeout` / `.defaultReadTimeout` | `static let: TimeInterval` = 30 / 15 | 默认超时 | 对应 OkHttp 的 `callTimeout` / `readTimeout` |
| `.retryPolicy` / `.metricsSink` / `.requestInterceptor` / `.baseConfiguration` | `let` | 只读暴露 | **不是**可写属性（改了就影响已发出的 client） |
| `.httpClient()` | `func -> HttpClient` | 普通 client | 重试开、标准超时 |
| `.longLivedHttpClient()` | `func -> HttpClient` | 长传输（下载/长轮询） | `RetryPolicy.disabled`；resource timeout = `.greatestFiniteMagnitude`；拦截器**仍然生效** |
| `.urlSession` / `.longLivedURLSession` | `var: URLSession` | 需要 `URLSessionTask` 能力的调用点 | WS/下载用后者 |
| `HTTPRequestInterceptor` | `protocol: AnyObject { func decorate(_:) async throws -> HttpRequest; func authorizeRetry(for:response:) async throws -> HttpRequest? }`（两个都有默认实现） | 凭证/追踪接缝 | 见不变量 5 |
| `RetryPolicy` | `init(maxRetries: 3, baseDelaySeconds: 0.5, maxDelaySeconds: 8, idempotentMethods: [.get, .head, .options, .put, .delete])` | 重试策略 | `maxRetries` 是**额外尝试次数** |
| `RetryPolicy.disabled` | `static let: RetryPolicy`（`maxRetries: 0`） | 关闭重试 | — |
| `RetryDecision` | `enum { stop; retry(afterSeconds: Double) }` | 决策结果 | — |
| `RetryInterceptor` | `init(policy: RetryPolicy = RetryPolicy())` | 决策器 | 无状态，纯函数 |
| `.decide` | `func decide(method: HTTPMethod, attempt: Int, status: Int, retryAfterHeader: String? = nil) -> RetryDecision` | 是否重试、等多久 | `attempt` = 已重试次数（首个响应是 0） |
| `.exponentialBackoff` | `func exponentialBackoff(attempt: Int) -> Double` | `base * 2^attempt`，封顶 | 负 attempt 当 0 |
| `RetryInterceptor.retryAfterSeconds` | `static func retryAfterSeconds(_ raw: String?) -> Double?` | 解析 `Retry-After` | **只认整数秒**；HTTP-date / `12.5` / 负数 → `nil` |
| `AppError` | `struct`：`kind`/`code`/`body`/`underlying` | 网络域错误 | `LocalizedError` |
| `AppError.Kind` | `enum: String { http, timeout, noConnectivity, ssl, serialization, unknown }` | 分类 | 断言 `error.kind` 即可 |
| `AppError.http` | `static func http(code: Int, body: String? = nil) -> AppError` | 非 2xx | body 截断到 4KB + `…` |
| `AppError.timeout` / `.noConnectivity` / `.ssl` / `.serialization` / `.unknown` | `static func (_ underlying: any Error) -> AppError` | 构造 | 保留 `underlying` |
| `AppError.bodyTruncationLimit` | `static let = 4 * 1024` | 截断阈值 | 防止把 HTML 错误页留在每个 `AppResult` 里 |
| `AppError.isRetryableStatus` | `var: Bool` | 5xx | 只对 `.http` 有意义 |
| `AppError.classify` | `static func classify(_ error: any Error) -> AppError` | `URLError`/`DecodingError` → 分类 | 已是 `AppError` 的原样返回（幂等） |
| `AppError.isCancellation` | `static func isCancellation(_ error: any Error) -> Bool` | 取消判定 | 认 **两种**形状：`CancellationError` 与 `URLError(.cancelled)` |
| `safeApiCall` | `func safeApiCall<T>(_ block: () async throws -> T) async throws -> AppResult<T>` | 裸调用 → `AppResult` | **只**在取消时 `throw` |

### 指标 / 在线状态

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `NetworkRequestMetrics` | `struct { let routeTemplate, method; let httpStatus: Int?; let totalMillis: Int64; let failed: Bool }` | 一次尝试的耗时 | `httpStatus == nil` = 传输失败 |
| `NetworkMetricsSink` | `protocol: AnyObject { func onRequestCompleted(_ metrics: NetworkRequestMetrics) }` | 耗时落点 | 归本模块所有（不依赖 telemetry） |
| `ClosureNetworkMetricsSink` | `init(_ handler: @escaping (NetworkRequestMetrics) -> Void)` | 闭包适配 | — |
| `RecordingNetworkMetricsSink` | `init()`、`var recorded: [NetworkRequestMetrics]` | 测试/调试 | 不是默认 sink（否则永远留存） |
| `NetworkMonitor` | `protocol: AnyObject { var currentIsOnline: Bool { get }; func isOnline() -> AsyncStream<Bool> }` | 在线状态 | `currentIsOnline` 在首次 path 更新前是 `false` |
| `NWPathNetworkMonitor` | `init(monitorFactory: @escaping () -> NWPathMonitor = { NWPathMonitor() })` | 真实实现 | `init` 不创建 monitor；**每次订阅各建一个** |
| `AlwaysOnlineNetworkMonitor` | `init()` | 测试 / 已知在线 | 首个值立刻是 `true` |

### WebSocket

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `WebSocketMessage` | `enum { text(String); binary(Data) }` + `var metricByteCount: Int` | 消息 | 字节数：UTF-8 长度 / `Data.count` |
| `WebSocketState` | `enum { connecting; open; closing; closed(code: Int, reason: String?) }` | 连接状态 | **没有 `.reconnecting`**（见不变量 9） |
| `WebSocketConnection` | `protocol: AnyObject { var state: WebSocketState { get }; var messages: AsyncStream<WebSocketMessage> { get }; func send(_:) async throws; func close(code: Int, reason: String?) }` | 一条活连接 | `messages` 是**同一个**流，不要多处并发迭代 |
| `WebSocketTokenProvider` | `protocol: AnyObject { func token() async throws -> String }` | 握手凭证 | 只有 `token()`，**没有** `forceRefresh` |
| `WebSocketConfig` | `init(url: URL, headers: [String: String] = [:], subprotocols: [String] = [])` | 连接配置 | `subprotocols` 当前不生效（见常见坑） |
| `WebSocketFactory` | `init(session: URLSession, tokenProvider: WebSocketTokenProvider? = nil, metricsSink: WebSocketMetricsSink? = nil, retryPolicy: WebSocketRetryPolicy = WebSocketRetryPolicy())` | 建连接 | `session` 必填，通常传 `factory.longLivedURLSession` |
| `.makeConnection` | `func makeConnection(_ config: WebSocketConfig) async throws -> WebSocketConnection` | 一次尝试，无重试 | 握手失败同步抛 |
| `.makeManagedConnection` | `func makeManagedConnection(_ config: WebSocketConfig) -> WebSocketConnection` | 自带重连循环 | **不抛**；失败是 `ws_failed` 指标 |
| `ManagedWebSocketConnection` | `init(config:retryPolicy:metricsSink:nowMillis:sleepMillis:randomValue:makeConnection:)` | 重连状态机 | 注入时钟/睡眠/抖动，测试不 sleep |
| `.connect()` | `func connect()` | 启动循环 | **幂等**；`close()` 之后调用无效 |
| `.close(code:reason:)` | `func close(code: Int, reason: String?)` | 正常关闭 | 同步抢下终态事件并让循环沉默 |
| `.state` / `.messages` / `.endpoint` | `var` | 状态 / 消息流 / `host+path` | `endpoint` 永不含 query |
| `.send(_:)` | `func send(_ message: WebSocketMessage) async throws` | 发消息 | 无活连接时抛 `WebSocketConnectionError.notConnected` |
| `WebSocketRetryPolicy` | `init(maxAttempts: .max, initialDelaySeconds: 1, maxDelaySeconds: 60, multiplier: 2, jitterRatio: 0.2, resetAfterConnectedSeconds: 30)` | 退避 | `attempt` 是 1-based 失败次数 |
| `.delaySeconds` | `func delaySeconds(attempt: Int, randomValue: Double) -> Double` | 纯算退避 | `jitterRatio <= 0` 时无抖动 |
| `WebSocketRetryPolicy.disabled` | `static let`（`maxAttempts: 0`） | 一次尝试 | — |
| `WebSocketConnectionError` | `enum { notConnected }` | 无活连接 | 刻意**不**并入 `AppError` |
| `WebSocketMetricsSink` | `protocol: AnyObject { func onWebSocketEvent(_ event: WebSocketMetricEvent) }` | 长连接埋点 | 唯一出口，只在 `ManagedWebSocketConnection`/raw 连接里上报 |
| `WebSocketMetricEvent` | `enum { opened(endpoint:handshakeMillis:attempt:); reconnecting(endpoint:attempt:delayMillis:reason:); closed(endpoint:code:sessionMillis:messagesIn:messagesOut:bytesIn:bytesOut:clean:); failed(endpoint:reason:sessionMillis:attempt:) }` | 生命周期事件 | `.name` = `ws_opened`/`ws_reconnecting`/`ws_closed`/`ws_failed` |
| `.endpoint` / `.name` | `var: String` | 字段 / 事件名 | 事件名只有一个来源（这里） |
| `WebSocketMetrics.endpointLabel` | `static func endpointLabel(for url: URL) -> String` | `host + path` | 丢 query（可能带 token）与 fragment |
| `ClosureWebSocketMetricsSink` / `RecordingWebSocketMetricsSink` | `init(_ handler:)` / `init()`、`recorded`、`reset()` | 适配 / 测试 | — |

`internal`（改实现会碰）：`HttpRequest.routeLabel`、`URLSessionWebSocketConnection`、`WebSocketSessionCounters`、`WebSocketClock`。

## 不变量（改代码前必读）

1. **取消永远保持"取消"，绝不变成 `.failure`，也绝不重试。** 判定统一走 `AppError.isCancellation`，它认两种形状：Swift 的 `CancellationError` **和** `URLSession` 在任务被取消时实际抛出的 `URLError(.cancelled)`。`URLSessionHttpClient` 抓到取消会**归一化**成 `CancellationError` 抛出（这样上层只需认一种形状），并且**不上报 metrics**；`safeApiCall` 同样 rethrow。违反的后果非常具体：用户关掉的页面仍然渲染"网络错误"，或者被取消的请求被当成传输失败而重试。`AppError.classify` 自身若收到 `CancellationError` 仍会给 `.unknown`（有测试固化这个"不该走到这里"的行为），所以**分类前必须先问 `isCancellation`**。
2. **只重试幂等方法、只对 5xx/429。** 幂等集合 = `{GET, HEAD, OPTIONS, PUT, DELETE}`，与 Android 逐项一致（`testTheIdempotentSetMatchesAndroidExactly`）。`POST`/`PATCH` 重试会造成重复副作用（重复下单/重复扣款）。
3. **`attempt` 的语义是"已重试次数"，预算精确。** `maxRetries: 2` ⇒ 最多 3 个响应（attempt 0、1 可重试，attempt 2 是最终答案）。负数 `maxRetries` 视为 0（不是"无限"）。
4. **`Retry-After` 只在 429 上读，只认整数秒，且不被 `maxDelaySeconds` 截断。** 服务器自己的指示优先于本地算式；503 带着 `Retry-After` 时**不**理它（否则一次故障能让客户端停 30 秒）。`12.5` / HTTP-date / `-1` 一律落到本地退避——这条是为了和 Android 的 `toLongOrNull` 做出**同一个决定**。
5. **`decorate` 每个 `send` 只跑一次，`authorizeRetry` 每个 `send` 最多一次，两者预算与 `RetryPolicy.maxRetries` 互不相干。** 装饰放在重试循环**外**：重试时重新装饰会又读一遍刚被 401 路径作废的 token。401 的重放预算独立于传输重试预算，因为"换凭证再来一次"不是"传输抖了再试"——`POST` 也必须能被重放一次（`testRetryPolicyBudgetIsIndependentOfTheAuthorizedReplay`：401 → 503 → 200，三次都发出去）。
6. **拦截器抛出的错误不过 `AppError.classify`。** 凭证失败不是传输失败，包成 `.unknown` 会让"会话过期"和"网络断了"不可区分（`testInterceptorErrorsAreNotClassifiedIntoAppError`）。
7. **`nil` interceptor 必须保持旧行为**：零装饰、401 不重试（`testWithoutAnInterceptorNothingIsRetriedOn401`）。这是这个接缝得以 additive 的全部理由。
8. **`send` 对非 2xx 抛 `AppError.http(code:body:)`；要分支看状态码用 `sendAcceptingHTTPErrors`。** 前者对齐 Retrofit 的"非 2xx 抛 `HttpException`"，而 `safeApiCall` 就是照那个契约写的。
9. **一次连接尝试恰好一个终态事件。** `ws_closed` 或 `ws_failed`，绝不同时；`close()` 会**同步**抢下终态并让重连循环沉默（同一会话只上报一次）。这是 `ManagedWebSocketConnection` 存在的理由（`testCloseWinsOverASocketThatDiesRightAfterwards`）。分类规则：RFC 6455 的 `1000…4999` close code 才算 `closed`（`clean = code == 1000`），其它（`URLSession` 的负数 `URLError` 码，如 `-1005`）算 `failed`；对端正常关闭后**不重连**（终端）。
10. **两次尝试之间（退避期）`state` 必须是 `.connecting`，不是上一段的 `.open`。** 这段时间里没有任何活连接，`send` 会抛 `.notConnected`；如果 `state` 还停在 `.open`，界面就会显示"已连接"而每条消息都失败（`testTheStateIsNotOpenWhileTheSocketIsBetweenAttempts`）。`WebSocketState` **刻意没有** `.reconnecting` case——加一个会破坏宿主所有的穷举 `switch`。
11. **`endpoint` 永不含 query。** 有些后端的 token 就放在 query 里；把完整 URL 送进分析后端 = 把凭证送进分析后端（`testEndpointLabelNeverCarriesTheQueryString`）。
12. **失败计数器只在会话"活够久"之后清零**（`resetAfterConnectedSeconds`，默认 30s）。"连上过一次就清零"会把"接受连接然后立刻踢掉"的服务器变成退避 1 秒的热循环。
13. **`reconnecting` 事件里的 `delayMillis` 必须等于真正交给 sleeper 的毫秒数。** 指标和实际停顿不一致比没有指标更糟（`testTheBackoffHandedToTheSleeperIsWhatTheEventsAnnounce`）。
14. **`makeConnection` 不重连、不传 sink 时零埋点**；`makeManagedConnection` 才重试。managed 连接内部构造 attempt 时**必须** sink-free，否则一次失败会被上报两遍。
15. **`handshakeMillis` 只能是下界。** `URLSessionWebSocketTask` 没有握手完成回调，这里量的是到 `resume()` 返回为止的时间，不含平台不暴露的 RTT。
16. **metrics 是"每次尝试一条"**（重试 2 次的请求会产生 3 条），传输失败那条 `httpStatus` 是 `nil`——**不许**折算成 `0`/`-1`。`routeTemplate` 优先用请求里给的模板，没有就是 `"METHOD path"`（不含 query）。
17. **`HttpClientFactory` 派生而不修改。** 共享 session 与长连接 session 是两个对象（后者 `timeoutIntervalForResource = .greatestFiniteMagnitude`），`longLivedHttpClient()` 用 `RetryPolicy.disabled`。不要在运行时改共享 client 的 timeout（已发出的 client 会继续用旧值，而且没有编译期痕迹）。
18. **`currentIsOnline` 在首次 path 更新前是 `false`。** "不知道"不等于"离线"，需要权威首值就订阅 `isOnline()`（它的第一个元素来自第一次 path 更新，通常一两帧内到）。`NWPathNetworkMonitor.init` **不**创建 `NWPathMonitor`，每次订阅各建一个并在流终止时 `cancel()`。
19. **`managed` 连接持有自己的重连循环，所以只丢引用不会关闭它**——必须 `close()`（与 Android 的 scope-owned 连接同一契约）。
20. **`3xx` 的默认行为是"跟到任何源站"，收紧必须显式选。** `HTTPRedirectPolicy.followAny` 是默认值：`URLSession` 会跟着 `Location` 走，**包括换 scheme/host**，而这次重发发生在调用方的头（`Authorization`、cookie）已经附上之后，`HttpResponse` 又**不回报最终 URL**——所以这条默认值下，一次来自被劫持源站的 `3xx` 就是把请求连同凭证交给 `Location` 指名的任何一方，而调用方看到的是"从我请求的 URL 拿到的响应"。要收紧就显式传 `.sameOrigin`：换 scheme 或 host 的跳转**不跟随**，`3xx` 本身作为响应返回（`send` → `AppError.http(code:)`，`sendAcceptingHTTPErrors` → 能读 `Location`），请求绝不会发到新 host。`https`→`http` 因为 scheme 变了，天然被这条规则挡住。默认**不**收紧的理由是兼容：预签名 URL → CDN 这种跨源跳转是合法的，默认收紧会让已经工作的消费方当场失败（`testFollowAnyStillFollowsAHopToAnotherOrigin` / `testSameOriginPolicyRefusesAnOffOriginHop` 两条把两个方向都钉住）。

## 最小用法（可直接复制）

```swift
import AppKitNet

// ① 组合根建一次 factory；两种 client 都从它派生（derive, don't mutate）
let metrics = RecordingNetworkMetricsSink()          // production: the Tier-3 telemetry sink
let factory = HttpClientFactory(retryPolicy: RetryPolicy(), metricsSink: metrics)
let client = factory.httpClient()

// ② 带模板的请求 + 解码：模板让每端点指标基数有界
struct Thing: Decodable { let id: String }
let request = HttpRequest(
    url: URL(string: "https://api.example.com/v1/things/7")!,
    routeTemplate: "GET /v1/things/{id}"
)
let thing: Thing = try await client.request(request, as: Thing.self)

// ③ 需要按状态码分支时不要用 send（它对非 2xx 抛 AppError.http）
let probe = try await client.sendAcceptingHTTPErrors(request)
if probe.status == 404 {
    print("not there yet")
}

// ④ 裸调用包成 AppResult：取消仍然会抛出去（CancellationError）
let result = try await safeApiCall { try await client.request(request, as: Thing.self) }
switch result {
case let .success(value): print(value.id)
case let .failure(error): print((error as? AppError)?.kind ?? .unknown)
}

// ⑤ 长任务（下载/长轮询）：另一个 session，重试关闭，凭证接缝仍然生效
let longLived = factory.longLivedHttpClient()

// ⑥ 长连接：要自己 connect()/close() 就必须持有 ManagedWebSocketConnection 这个具体类型
//    （factory.makeManagedConnection 返回的是 any WebSocketConnection，见"常见坑"）
let sockets = RecordingWebSocketMetricsSink()        // production: the Tier-3 telemetry sink
let attempts = WebSocketFactory(session: factory.longLivedURLSession)   // sink must stay nil here
let socket = ManagedWebSocketConnection(
    config: WebSocketConfig(url: URL(string: "wss://api.example.com/v1/stream")!),
    metricsSink: sockets
) { config in
    // One attempt: the managed connection owns the retry loop and the lifecycle reporting.
    try await attempts.makeConnection(config)
}
socket.connect()
for await message in socket.messages {
    if case let .text(value) = message { print(value) }
    break                                            // demo: a real consumer loops
}
socket.close(code: 1000, reason: "bye")              // dropping the reference is NOT a close

// ⑦ 在线状态：不要相信 currentIsOnline 的初值，订阅取第一个值
let monitor: any NetworkMonitor = NWPathNetworkMonitor()
var iterator = monitor.isOnline().makeAsyncIterator()
if let first = await iterator.next() { print("online=\(first)") }
```

## 常见坑 / 不要做

- **不要用 `send` 去处理 4xx 分支。** 它对 4xx/5xx 抛 `AppError.http`，你得靠 `catch` 拆 `code`；`sendAcceptingHTTPErrors` 就是为这种流程存在的（409 冲突、404 探测）。
- **不要在拦截器里 `try?` 吞掉取 token 的错误。** 桥的契约是"取不到 token 就发裸请求"（`AuthError` 被吞是刻意的）；把**传输**错误也吞掉会让 401 变成一次静默的未认证请求。
- **不要给共享 client 改 timeout，也不要复用 `urlSession` 做长连接/下载。** 用 `longLivedURLSession`（它没有 resource timeout）。
- **不要给 `WebSocketState` 加 `.reconnecting`。** 宿主所有的 `switch` 都会编译失败；退避期用 `.connecting`（不变量 10）。
- **不要在 managed 连接之外再写一套重连循环。** `ManagedWebSocketConnection` 已经管了退避/抖动/稳定期清零/终态去重；叠两套会双倍重连、双份指标。
- **⚠️ 不要指望 `factory.makeManagedConnection(...)` 能启动。** 它返回的是 `any WebSocketConnection`，而 `connect()` 只定义在具体的 `ManagedWebSocketConnection` 上、构造器也不会自动连——所以在 factory 路径上拿到的连接永远停在 `.connecting`。要重连就用 `ManagedWebSocketConnection(config:metricsSink:makeConnection:)` 直接构造（见上面第 ⑥ 段），或者自己 `as? ManagedWebSocketConnection` 再 `connect()`。
- **不要指望 `WebSocketConfig.subprotocols` 生效。** `URLSessionWebSocketTask` 不从 request 取 `Sec-WebSocket-Protocol`，必须在 `URLSessionConfiguration` 的 `httpAdditionalHeaders` 里配；factory 里那个字段目前只是"配置的形状"。
- **不要把 token 放进 query 后还指望日志干净。** `endpointLabel`/`routeTemplate` 会去掉 query，但你自己的 URL 日志不会。
- **不要在 `routeTemplate` 里塞具体 id。** 指标基数会随用户数爆炸（这正是模板存在的原因）。
- **不要在测试里真 sleep 或真打网络。** 两个既有做法：`sleeper:`/`sleepMillis:` 注入（记录退避秒数）+ `URLProtocol` 桩（`ScriptedURLProtocol`），或者 `LocalHTTPRoundTripTests` 的 loopback 服务器（只在需要证明"真的上线了"时用）。
- **不要并发迭代同一个 `messages` 流。** `AsyncStream` 只有一个迭代器，第二个消费者会立刻结束。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'HTTPRequestInterceptorTests'"  # 7 个：装饰生效、401 只重放一次、拦截器错误不分类、装饰失败不发送、无拦截器不重试、两套预算独立、factory 下发给两个 client
swift test   # 全量跑，按 suite 名 grep "Test Suite 'HttpClientTransportTests'"     # 19 个：headers/body/超时上线、5xx 重试、预算耗尽、幂等、4xx 不重放、传输失败分类且不重放、解码失败、Retry-After 三种形态、退避封顶、disabled 只发一次、sendAcceptingHTTPErrors、每次尝试一条 metrics、nil status、无 sink、取消
swift test   # 全量跑，按 suite 名 grep "Test Suite 'HttpClientFactoryTests'"       # 6 个：标准超时、长连接无 resource 超时、派生 client 不共享 session、普通重试/长连接不重试、retryPolicy 生效、sink 下发
swift test   # 全量跑，按 suite 名 grep "Test Suite 'RetryPolicyDecisionTests'"     # 14 个：幂等集合、状态码、预算、disabled、负数预算、退避封顶、无抖动、负 attempt、整数秒解析、不可用形态、Retry-After 优先与不封顶、只对 429、不能绕过预算
swift test   # 全量跑，按 suite 名 grep "Test Suite 'RetryInterceptorTests'"        # 8 个：旧决策用例（与上面有重叠，保留）
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AppErrorClassificationTests'"  # 14 个：timeout/连通性/证书/HTTP 状态/分类幂等/解码/未知/两种取消形状/分类兜底/文案/截断/两处 safeApiCall 行为
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AppErrorTests'"                # 3 个：classify 映射、已分类透传、body 截断
swift test   # 全量跑，按 suite 名 grep "Test Suite 'SafeApiCallTests'"             # 3 个：成功包装、失败分类、取消 rethrow
swift test   # 全量跑，按 suite 名 grep "Test Suite 'HttpResponseTests'"            # 2 个：header 大小写、decode 失败 → serialization
swift test   # 全量跑，按 suite 名 grep "Test Suite 'NetworkMonitorTests'"          # 4 个：AlwaysOnline 首值、path monitor 未启动前 false、init 不创建、每次订阅各一个
swift test   # 全量跑，按 suite 名 grep "Test Suite 'WebSocketLifecycleTests'"      # 17 个：流结束无终态 → failed、未打开即失败、传输码 → failed、异常 RFC 码 → unclean closed、close 无会话不上报、close 抢终态、连接中 close、connect 幂等/close 后无效、放弃是终态、失败计数重置条件、退避=事件值、退避期 state、计数器、重连后消息继续、无活连接 send 抛错、handshake 用注入时钟、endpoint 无 query
swift test   # 全量跑，按 suite 名 grep "Test Suite 'WebSocketMetricsTests'"        # 10 个：一次失败→一次重连→放弃、用户 close 只一条 clean closed、异常结束无双终态、对端 1000 关闭即终端、无会话 send、退避增长/封顶/抖动、endpoint、字节数、事件名、nil sink
swift test   # 全量跑，按 suite 名 grep "Test Suite 'LocalHTTPRoundTripTests'"      # 5 个：真实 loopback 往返解码、headers/body 真的上线、5xx 重试是第二条连接、超时是平台的超时、WS 握手带 Bearer token
```

成功判据：XCTest 输出 `Executed N tests, with 0 failures`。

- 测试文件：`core-net/ios/Tests/AppKitNetTests/`（9 个文件；`TransportTestSupport.swift` 是共用的 `ScriptedURLProtocol` / `Signal` / `DelayRecorder`，没有用例）。
- **没测到的**（改这些地方要自己补）：
  - `URLSessionHttpClient.realSleep` 的**真实**等待（所有用例都注入 sleeper）；真实退避总时长只在 `LocalHTTPRoundTripTests` 里被间接证明"会发生"。
  - `retryAfterSeconds` 之外 `Retry-After` 的 HTTP 头大小写（`header(_:)` 覆盖了大小写，但 `Retry-After` 走的是同一个方法，没有专门用例）。
  - `NWPathNetworkMonitor` 的**值变化**：`NWPath` 没有公开构造器，无法伪造 path 去驱动 `pathUpdateHandler`，所以 `isOnline()` 的 transition 语义（含 `distinctUntilChanged` 的承诺）**没有**用例。⚠️ 而且这条承诺目前在实现里也不成立：`pathUpdateHandler` 每次更新都 `yield`，没有去重（见汇报）。
  - `WebSocketFactory` 在没有 `tokenProvider` 时不设 `Authorization`（只有"带了 token"那半边被 loopback 测了）。
  - `HttpRequest.json` 的 `Content-Type` 默认与自定义 encoder。
  - `AppError.classify` 对 `.cancelled` 之外其余 `URLError` 代码的完备性（只覆盖了有代表性的几个）。

## 与 Android 的差异

1. **OkHttp/Retrofit → `URLSession`。** 没有 Retrofit service 接口、没有 DTO 注解、没有 `ConverterFactory`：调用方自己拼 `HttpRequest`、自己 `as:` 解码。`HttpResponse.decode` 把"解码失败"统一成 `AppError.serialization`（Android 侧由 `SerializationException` 分类达到同样效果）。
2. **公开货币是 `HttpRequest`/`HttpResponse`，不是 `URLRequest`。** 想改 `URLRequest` 专有属性（`cachePolicy`、`allowsCellularAccess`…）目前做不到——这是刻意的边界（`../README.md` 差异清单第 6 条）。
3. **`HTTPRequestInterceptor` 一个协议两个钩子 = OkHttp 的 `Interceptor` + `Authenticator`。** Android 上凭证注入是两处（`AuthInterceptor` 同步读缓存 token；`AuthTokenAuthenticator` 里刻意 `runBlocking`），iOS 两个钩子都是 `async`，实现是 Tier-3 桥 `AppKitAuthNetBridge`。401 之后刷新失败时两端给的错误不同（Android 返回 `null` 让原 401 上冒；iOS 抛 `AuthError`），见 `../README.md` "同一件事，两边语义不同"第 1 条。
4. **`safeApiCall` 的取消判定要认两种形状。** Android 只有 `CancellationException`；iOS 的真实取消是 `URLError(.cancelled)`，只认 `CancellationError` 会把"关掉页面"变成 `.failure(.unknown)`。这就是 `AppError.isCancellation` 存在的原因。
5. **`HttpClientFactory` 用"派生两个 session"取代 OkHttp 的"派生两个 client"。** Android 是 `downloadOkHttpClient()` / `webSocketOkHttpClient()`（ADR 0013/0012）；iOS 是 `urlSession`（标准超时）与 `longLivedURLSession`（无 resource timeout），并且 `longLivedHttpClient()` 直接关掉重试——因为 `AppKitDownloadKit` 自己实现了 attempt/backoff，叠两套会把重试次数相乘。
6. **没有 `TelemetryEventListenerFactory`。** 埋点走 `NetworkMetricsSink`（本模块所有）+ Tier-3 桥 `AppKitNetTelemetryBridge`（映射到 `Telemetry.networkRequest`）。Android 侧同一个桥在 `:net-telemetry-hilt` 里。
7. **`NetworkMonitor` 用 `NWPathMonitor`，且 `currentIsOnline` 在首更新前是 `false`**（Android 的 `registerDefaultNetworkCallback` 会同步种初值）——`../README.md` 差异清单"`NetworkMonitor.currentIsOnline`"那一条。另外 iOS 的每次订阅都新建一个 `NWPathMonitor`，Android 是一个 callback。
8. **WS 的 `handshakeMillis` 只能是下界**（`URLSessionWebSocketTask` 没有握手回调，不含 RTT；Android 的 OkHttp 事件能拿到真实握手时长）。
9. **WS 拿不到对端 close code。** `URLSessionWebSocketTask.receive` 不暴露对端 RFC 6455 关闭码，所以 raw 连接把"对端关闭/传输失败"一律报 `ws_failed`（不伪造一个 `closed(clean: false)`）；managed 连接则按 `WebSocketState.closed` 的 code 是否落在 `1000…4999` 来分类。对端 `1000` 正常关闭是终端、不重连。
10. **WS 没有 ping/keepalive 参数**（Android 的 `webSocketOkHttpClient` 会设 `pingInterval`），也没有 `forceRefresh` 的 token 刷新（`WebSocketTokenProvider.token()` 无参数）。
11. **HTTP 退避无 jitter**（与 Android 一致：只有 WS 的 `WebSocketRetryPolicy` 有抖动）。给 HTTP 加抖动必须**两侧同时**加，并通过注入的随机源实现，否则两端的重试时间线会分叉（`testBackoffIsDeterministicWithNoJitter` 的注释写的就是这条）。
12. **`WebSocketState` 没有 `.reconnecting`。** Android 的 `WebSocketState` 有更细的状态枚举；iOS 刻意不加（会破坏宿主穷举 `switch`），退避期用 `.connecting` 表达。
13. **重定向策略是 iOS 独有的公开开关。** Android `:core-net` 没有对应物（`:downloadkit` 里才有 `DownloadConfig.allowedRedirectHosts`，那是下载专用）；这里 `HTTPRedirectPolicy` 在 `AppKitNet` 里，因为 `URLSession` 的"跟到任何源站"默认值对**所有** HTTP 调用都成立。两处的"同源"定义相同（scheme + host，忽略端口），实现是两份拷贝：`RedirectOrigin.isSameOrigin`（本模块）与 `DownloadRedirectPolicy.isSameOrigin`（`AppKitDownloadKit`）。必须各写一份的原因是依赖方向（`AppKitDownloadKit` → `AppKitNet`，共享工具放不到 `AppKitNet` 这一侧），改一处就要改另一处（`grep -rn "isSameOrigin" ios/Sources`）。
