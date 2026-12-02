# AppKitNetTelemetryBridge — 把 HTTP 耗时与 WebSocket 生命周期接进 `Telemetry`（两个 Sink，一张跨平台字段表）

> Android 对应：`:net-telemetry-hilt`｜依赖（机检）：`AppKitNet`、`AppKitTelemetry`（正好这两个 Tier-1 侧）｜谁依赖它：**只有宿主的组合根**（包内任何 target 依赖它都会被图脚本判为违规）

它只做一件事：**字段搬运**。`NetworkMetricsSink` 归 `AppKitNet`，`Telemetry` 归 `AppKitTelemetry`，两边不许互相依赖——这座桥是唯一同时知道两者的地方。所有字段名与 Android 的 `:net-telemetry-hilt` 逐项一致，所以一张看板可以同时服务两个平台。

## 它做什么 / 不做什么

**做**：

- `TelemetryNetworkMetricsSink`：`NetworkRequestMetrics` → `NetworkRequestReport`，交给 `Telemetry.networkRequest(_:)`。
- `TelemetryWebSocketMetricsSink`：`WebSocketMetricEvent` → `Telemetry.eventIfEnabled(name, params)`，四个事件 `ws_opened` / `ws_reconnecting` / `ws_closed` / `ws_failed`。

**不做**：

- 不做采集：什么时候上报由 `AppKitNet` 的 `URLSessionHttpClient` / `ManagedWebSocketConnection` 决定（一次请求一次回调；一次连接尝试**恰好**一个终态事件）。
- 不做门控/采样：`isEnabled` 的判断是后端自己的事（见不变量 5）。
- 不做字段改名/裁剪/单位换算：`totalMillis` 就是毫秒，`session_millis` 就是毫秒，不做秒转换。
- 不给 `Telemetry` 加新的强类型方法（WS 走 `eventIfEnabled` 这条既有逃生口，理由见"常见坑"）。
- 不构造 endpoint：`endpoint` 由 `AppKitNet` 生成（`host + path`，永不含 query）。
- 不缓存、不聚合、不重试：它是同步透传，调用在连接的既有线程上。

## 公开 API 速查

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `TelemetryNetworkMetricsSink.init` | `(telemetry: any Telemetry)` | 构造 | `telemetry` 直接持有（`AnyObject`） |
| `onRequestCompleted(_:)` | `func (NetworkRequestMetrics)` | `NetworkMetricsSink` 实现 | 同步、无 `isEnabled` 判断 |
| `TelemetryWebSocketMetricsSink.init` | `(telemetry: any Telemetry)` | 构造 | — |
| `onWebSocketEvent(_:)` | `func (WebSocketMetricEvent)` | `WebSocketMetricsSink` 实现 | 线程安全由"只转发"保证；可能在连接自己的 task 上被调 |

`internal`（宿主拿不到，测试用 `@testable`）：
`TelemetryWebSocketMetricsSink.params(for: WebSocketMetricEvent) -> [String: String]`。

### HTTP 字段映射（1:1，逐字段）

| `NetworkRequestMetrics` | → `NetworkRequestReport` | 说明 |
|---|---|---|
| `routeTemplate: String` | `routeTemplate` | 模板（`"GET /v1/users/{id}"`），不是具体路径 |
| `method: String` | `method` | |
| `httpStatus: Int?` | `httpStatus: Int?` | **`nil` = 传输失败** |
| `totalMillis: Int64` | `totalMillis` | 毫秒 |
| `failed: Bool` | `failed` | `failed == true` 且 `httpStatus == nil` 就是"没拿到响应" |

### WebSocket 事件与字段（与 Android 逐项一致）

| 事件（来自 `WebSocketMetricEvent.name`） | 字段 |
|---|---|
| `ws_opened` | `endpoint`, `handshake_millis`, `attempt` |
| `ws_reconnecting` | `endpoint`, `attempt`, `delay_millis`, `reason` |
| `ws_closed` | `endpoint`, `code`, `session_millis`, `messages_in`, `messages_out`, `bytes_in`, `bytes_out`, `clean` |
| `ws_failed` | `endpoint`, `reason`, `session_millis`, `attempt` |

编码约定（`Telemetry.event` 的参数是 `[String: String]`，Android 是 `Map<String, Any?>`）：

- **所有数字都渲染成十进制字符串**（`"137"`、`"4000"`），不做格式化、不带单位、不加千分位。
- **布尔 `clean` 是 `"1"` / `"0"`**，与 `TelemetryDiagnosticLogSink` 的 `has_error` 同一约定。
- `endpoint` 是 `host + path`，**永不含 query**（query 里可能带 token）。

## 不变量（改代码前必读）

1. **HTTP 侧逐字段映射，一个字段都不许丢。** 这两边是编译器帮不了你的地方（不同模块的两个 `struct`），所以映射写成一个类型而不是宿主手写的闭包：任何一侧加字段，这里都会提醒你补。丢一个字段的后果是看板上永久少一列，而没人发现。
2. **`httpStatus == nil` 表示"传输失败"，不许折算成 `0` 或 `-1`。** 折算之后仪表盘上会出现一个从未存在过的状态码，而真实失败率会被算进那个假桶里。`failed` 字段才是"失败"的判据。
3. **WS 事件名只有一个来源：`WebSocketMetricEvent.name`。** 桥里不许出现字面量 `"ws_closed"` 之类。改了名字的源头（`AppKitNet`）就改了全部，桥自动跟上；两边各写一份就会出现"Android 有 `ws_closed`、iOS 收到 `wsClosed`"这种看板对不上的事故。
4. **字段名与 Android 逐项一致（`snake_case`，`*_millis`）。** 这是"一张看板服务两个平台"的全部前提。想改字段名就得两个平台同时改，并且接受历史数据断档。
5. **HTTP 桥里不判 `isEnabled`；WS 桥用 `eventIfEnabled` 也**不是**第二道门。** 两条的实质是一样的：门控是后端的责任。
   - HTTP：直接调 `telemetry.networkRequest(...)`。桥里再判一次 `isEnabled` 会**静默丢掉**那些"采样决策住在别处"的宿主的耗时数据；而 `NoOpTelemetry.isEnabled == false` 且方法是空实现，"关掉"本来就是免费的。
   - WS：用 `eventIfEnabled(name) { params }`——它问的是后端**自己的** `isEnabled`，作用只是"关掉时连 `params` 都不构造"，不属于第二次判断。所以 `isEnabled == false` 的后端**收不到** WS 事件（有测试钉住），而 `isEnabled == true` 的后端一定收到。
6. **数字渲染成十进制字符串、`clean` 用 `"1"/"0"`。** 为了 `Sendable` 与跨平台一致。把字典改成 `[String: Any]` 能让数字保持原生类型，但会让每个调用点失去 `Sendable`——不值得。
7. **桥的依赖集合必须正好是 `AppKitNet` + `AppKitTelemetry`；包内任何 target 都不许依赖它。** 一旦 `AppKitNet` 依赖它，`AppKitNet` 就传递依赖遥测后端（"只要 HTTP 不要分析"的 App 拖上几十 KB 甚至 Firebase）；反过来也一样。不要去改 `AppKitNet` 或 `AppKitTelemetry` 让它们自己知道对面。
8. **`endpoint` 里不许有 query，桥也不许"补全"成完整 URL。** `AppKitNet` 的 `WebSocketMetrics.endpointLabel(for:)` 只取 `host + path`，因为 token 可能就在 query 里——把它推进分析后端就是推一个凭证进去。
9. **两个 sink 都必须保持无状态、可并发调用。** `WebSocketMetricsSink` 的契约写明"可能在连接自己的 task 上、也可能在 `close()` 里被调用，实现必须线程安全"；当前实现满足这一点是因为它**只做局部计算 + 一次转发**。不要加可变缓存（`var lastEvent`、`var counters`、`var dropped`），那会立刻把它变成一个需要加锁的类，而锁加在连接的回调路径上就是卡住心跳。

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
}

// 传输失败在这里保持 `httpStatus == nil`
func reportTransportFailure() {
    let sink: any NetworkMetricsSink = TelemetryNetworkMetricsSink(telemetry: NoOpTelemetry.shared)
    sink.onRequestCompleted(
        NetworkRequestMetrics(
            routeTemplate: "POST /v1/orders",
            method: "POST",
            httpStatus: nil,
            totalMillis: 30_000,
            failed: true
        )
    )
}
```

要点：

- 一个 `Telemetry` 实例（通常外面套着 `SamplingTelemetry`）同时喂给两个 sink；**不要**给网络单独造一个不经采样的后端。
- 两个 sink 都是 `AnyObject` 协议实现，可以传 `nil` 给 factory：不传就零埋点（`makeConnection` 的旧行为）。
- 想让 WS 事件真的到后端，宿主必须用 `makeManagedConnection(_:)`——`makeConnection(_:)` 只报 `opened` 与一个终态，重连事件根本不会产生（见 `AppKitNet`）。

成功判据：

```bash
cd ios && ./tools/build-test.sh                       # ✓ module graph OK
swift test   # 全量跑，按 suite 名 grep "Test Suite 'TelemetryNetworkMetricsSinkTests'"    # HTTP 字段映射
swift test   # 全量跑，按 suite 名 grep "Test Suite 'TelemetrySinkWiringTests'"            # 真实 client/socket → 后端（14 个用例总量）
```

## 常见坑 / 不要做

- **不要给 `Telemetry` 加一个 `webSocket(_:)` 强类型方法。** 长连接的生命周期/频率模型和"一次请求一次回调"完全不同；加方法要同时改 `Telemetry` 协议、`NoOpTelemetry`、`SamplingTelemetry`、`CompositeTelemetry`、`OSLogTelemetry`（以及宿主的每个后端），还要让 Android 侧跟着加。Android 的 `:net-telemetry-hilt` 当初就选了 `eventIfEnabled` 这条逃生口，iOS 照做。
- **别把 `httpStatus` 的 `nil` 写成 `0`。** 见不变量 2。这是这座桥里最容易"顺手"犯的错。
- **别在 WS 桥里把数字 `String(describing:)` 一把梭。** 现在逐个 `String(handshakeMillis)` 之类，是为了让字段名与类型在改动时一眼看清；把整个事件 `String(describing: event)` 塞进一个字段会让看板彻底不可用。
- **别在 WS 桥里预先构造 `params` 再传给 `event(name:params:)`。** 那就绕过了 `eventIfEnabled` 的"关掉时不构造"，后端关闭的宿主每次连断都要付一次字典分配。
- **`params(for:)` 是 `internal`。** 想断言字段映射必须 `@testable import AppKitNetTelemetryBridge`（测试里就是这么写的），不要为了测试把它改成 `public`。
- **测试不要 mock `Telemetry` 之外的东西。** 这里的接缝是协议本身；`SpyTelemetry` 就够了（现有两个测试文件各有一个私有 spy）。
- **别在桥上做采样/去重/节流。** 一次 socket 会话本来就只有一个终态事件（`AppKitNet` 保证），再叠一层去重会让"连续失败重连"看不见。
- **别把两个 sink 合并成一个类。** 它们是两个不同的协议（`NetworkMetricsSink` / `WebSocketMetricsSink`），`HttpClientFactory` 与 `WebSocketFactory` 分别接收它们；合并会让"只想埋 HTTP"的宿主被迫实现 WS 回调。
- **`NoOpTelemetry` 是合法输入**，别在构造时断言/强制解包 `isEnabled == true`（有测试专门传它）。
- **`../../docs/ios-architecture.md` 的差异清单第 5 条已经过时**：那里写着"iOS 的 `AppKitNet` 没有 WS metrics 出口，所以桥只有 HTTP 一半"。现在 `AppKitNet` 有 `WebSocketMetricsSink` + `ManagedWebSocketConnection`，本 target 也有 `TelemetryWebSocketMetricsSink`。以本文件、`Package.swift` 与图脚本为准。
  > ⚠️ 该 README 段落未修（写文档时不允许改 `docs/ios-architecture.md`）。

## 测试

`swift test` 全量跑，按 suite 名 grep：`TelemetryNetworkMetricsSinkTests` / `TelemetryWebSocketMetricsSinkTests` / `TelemetrySinkWiringTests`（3 个文件 / 14 个用例）：

| 文件 | 守的是什么 |
|---|---|
| `TelemetryNetworkMetricsSinkTests`（4） | 五个字段逐个映射无损；传输失败保持 `httpStatus == nil` 且 `failed == true`（不许折算）；`isEnabled == false` 时**仍然**上报（桥不门控）；可以拿 `NoOpTelemetry` 当后端 |
| `TelemetryWebSocketMetricsSinkTests`（6） | 四个事件的名字与字段**逐字**断言（含 `clean: "1"`、数字的十进制字符串）；`isEnabled == false` 时后端一个事件都收不到（`eventIfEnabled` 是后端自己的门，不是第二道）；可以拿 `NoOpTelemetry` 当后端 |
| `TelemetrySinkWiringTests`（4） | 真实 `URLSessionHttpClient` + 真实 `ManagedWebSocketConnection` + shipped sink + 后端：**每次尝试**都上报（503 重试后 200 → 两条 `[503, 200]`，`failed` 为 `[true, false]`，模板/方法原样）；`nil` 状态一路保持到后端；socket 会话按 Android 事件名到达（`ws_opened` / `ws_closed`），且 **`endpoint` 丢掉 query 里的 token**（`socket.example.com/v1/stream`）；后端关闭时后端收不到任何事件而 socket 照常工作 |

**测试覆盖空白**：

- `params(for:)` 里 `clean: false` → `"0"` 没有断言（现有断言只有 `"1"`）。
- 负数/超大 `Int64`（如 `bytes_in` 超过 2^53）的字符串渲染没有用例——看板侧若按 double 解析会静默失真，这里没写明。
- 两个 sink 的**线程安全**没有任何并发测试（当前实现只转发，但这条性质没有测试守着）。
- 没有用例覆盖"`isEnabled` 在两次回调之间翻转"的情形。
- 「事件名只能来自 `WebSocketMetricEvent.name`」没有直接约束（实测是四个用例恰好在断言字面量；把桥改成自己拼字符串不会被发现）。

## 与 Android 的差异

| 方面 | Android `:net-telemetry-hilt` | iOS `AppKitNetTelemetryBridge` |
|---|---|---|
| 形态 | `NetworkTelemetryBridgeModule`（Hilt `@Module`）提供两个 `@Provides` | 两个 `final class` target 成员，组合根 `new` 出来 |
| HTTP 映射 | `NetworkMetricsSink` → `Telemetry.networkRequest` | 同，逐字段一致 |
| WS 映射 | `WebSocketMetricsSink` → `Telemetry.eventIfEnabled` | 同（`AppKitNet` 已经有 `WebSocketMetricsSink` 与 `ManagedWebSocketConnection`，两边现在是完整对齐的） |
| 参数字典类型 | `Map<String, Any?>`（数字是原生类型） | `[String: String]`（数字渲染成十进制字符串、`clean` 用 `"1"/"0"`）。**后端解析时注意** |
| `httpStatus` 缺省 | 可空 | `nil` 保持 `nil`（同语义） |
| 谁禁止依赖桥 | 靠 `:app` 是唯一消费者的约定 | `check-module-graph.swift` 直接扫所有 library target（含自然语言理由） |
| 门控 | 桥不判 `isEnabled` | HTTP 不判、WS 走后端自己的 `isEnabled`（等价，且省一次分配） |
