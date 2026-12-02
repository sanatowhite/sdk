# AppKitDownloadKit — 一个有并发上限的下载队列：Range 续传、暂停/恢复、进度汇总

> Android 对应：`:downloadkit`｜依赖（机检）：`AppKitCommon`, `AppKitNet`（**全仓唯一的 *Kit 例外**，ADR 0013 的镜像）｜谁依赖它：包内无（只有宿主组合根用）

## 它做什么 / 不做什么

一个 `actor`（`Downloader`）拥有全部传输状态，做这几件事：

1. **身份**：`DownloadRequest.taskID` 由 `url|fileName` 纯函数推出，重启后 `enqueue` 同一个请求会接着原来的任务，而不是开第二个。
2. **并发上限**：`DownloadConfig.maxConcurrent` 真的生效，多出来的任务停在 `.queued` 等槽位。
3. **续传**：`.part` 文件就是断点——每次尝试都重新读它的真实大小来拼 `Range`。
4. **暂停/恢复/取消**：`pause` 取消在飞传输并**等 worker 退出**（保留 `.part`）；`cancel` 先停 worker 再删 `.part`。
5. **汇总**：`DownloadSummary`（活跃数/排队数/字节加权百分比），并（可选）通过 `DownloadNotifier` 交给宿主渲染。

**不做**：

- **不管下载完之后的文件生命周期**：放哪由 `DownloadRequest.destinationDirectory` / `DownloadConfig.downloadDirectory` 决定，删不删是宿主的事。
- **没有前台服务 / 没有 URLSession 后台会话**。iOS 没有 Android 那种前台服务；这里用普通的 `URLSession`（一次尝试一个 session），**锁屏/切后台后传输不会继续**（`URLSessionConfiguration` 可注入，但要后台续传得宿主自己用 background configuration 并接受"完成事件在下次启动才到"的语义——本模块没有为它写任何代码）。
- **不发通知**：`NoOpDownloadNotifier` 是默认值。库不能自己去申请通知权限。
- **不提供"观察"流**：没有 `AsyncStream`、没有 `observe(id:)`。想要实时刷新 UI，只有两条路——轮询 `allTasks`/`summary` 快照，或在 `DownloadNotifier.notifyProgress` 里收到变化后自己去读快照（`notifyProgress` 只在 summary **变化**时被调用，正好可以当"该刷新了"的信号）。
- **不解析内容、不解码媒体、不做图片缓存**。
- **不做蜂窝/计费网络判断**（`allowsCellular` / `allowsMeteredNetwork` 目前是死字段，见"已知缺口"）。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `DownloadRequest` | `struct`：`url: URL`、`fileName: String`、`destinationDirectory: URL?`、`sha256: String?`、`headers: [String: String]`、`allowsMeteredNetwork: Bool`、`priority: Int` | 一个下载请求 | `sha256` 是**整文件**校验；`priority` 越大越先跑 |
| `DownloadRequest.taskID` | `var taskID: String` / `static func taskID(url: URL, fileName: String) -> String` | 稳定 id | `SHA256(url + "\|" + fileName)` 前 8 字节的 16 位小写 hex。**不是随机 id** |
| `DownloadConfig` | `struct`：`downloadDirectory: URL`、`maxConcurrent: Int`、`retryPolicy: DownloadRetryPolicy`、`allowsCellular: Bool`；`static var defaultDirectory: URL` | 队列配置 | `maxConcurrent` 被钳到 `>= 1`；默认目录是 `<caches>/appkit-downloads` |
| `DownloadRetryPolicy` | `struct`：`maxAttempts: Int`（钳到 `>= 1`，默认 3）、`baseDelaySeconds: Double`（默认 0.5）；`func delaySeconds(attempt: Int) -> Double` | 每任务的重试预算 | 退避是 `base * 2^(attempt-1)`，**没有抖动**（与 Android 不同，见差异） |
| `DownloadError` | `enum { http(code:); network(any Error); io(any Error); unexpectedResponse(httpCode:detail:); checksumMismatch(expected:actual:); cancelled; maxAttemptsExceeded(attempts:underlying:) }` | 失败分类 | `LocalizedError` |
| `DownloadState` | `enum { queued; running(bytesDownloaded:totalBytes:); paused(…); completed(fileURL:totalBytes:); failed(error:bytesDownloaded:totalBytes:); canceled }` | 任务状态 | `.failed` **不是**终态（`.part` 还在，可 `resume`）；只有 `.completed`/`.canceled` 是终态 |
| `DownloadState.progress` | `var progress: Double?` | `0...1` | **`.queued`/`.running`/`.paused`/`.failed`/`.completed` 都读得到**（暂停的任务仍然要画进度条，值是暂停那一刻的）；总大小未知（`total <= 0`）时 `nil`；`.queued`/`.canceled` 也是 `nil` |
| `DownloadTask` | `struct { let id: String; let request: DownloadRequest; var state: DownloadState }` | 一行任务 | — |
| `DownloadSummary` | `struct`：`activeCount`、`queuedCount`（**iOS 独有**）、`totalCount`、`overallPercent`、`canPause`、`canResume`；`init(…, queuedCount: Int = 0)`；`static func make(from tasks: [DownloadTask]) -> DownloadSummary` | 队列级汇总，纯函数 | `overallPercent` 与 Android 逐字对齐：只算 `.running`、任一 running 总大小未知即 `-1`、其余按**字节加权**整数截断 |
| `FileChecksum` | `static func sha256Hex(of url: URL) throws -> String` / `static func sha256Hex(of data: Data) -> String` | 校验 | 按 1 MiB 分块流式算，不把多 GB 文件读进内存 |
| `Downloader` | `actor`，`init(config: DownloadConfig, notifier: any DownloadNotifier = NoOpDownloadNotifier.shared, metricsSink: (any NetworkMetricsSink)? = nil, sessionConfiguration: URLSessionConfiguration = .default, transport: (any DownloadTransport)? = nil)` | 队列本体 | 一个 actor 拥有全部状态；`transport` 注入是测试确定性的唯一入口 |
| `Downloader.enqueue` | `@discardableResult func enqueue(_ request: DownloadRequest) -> DownloadTask` | 登记 | **不启动**。已有 `.part` 时直接返回 `.paused`（这就是"可续传"在 API 上的样子）；terminal（`.completed`/`.canceled`）会被重建成新的 `.queued`；`.failed` **原样返回**（要重下用 `resume(id:)`） |
| `Downloader.task` | `func task(id: String) -> DownloadTask?` | 查一个 | — |
| `Downloader.allTasks` | `var allTasks: [DownloadTask] { get }` | 全部任务 | 顺序 = `priority` 降序、同优先级按提交序（与调度顺序一致） |
| `Downloader.summary` | `var summary: DownloadSummary { get }` | 当前汇总 | 与 notifier 看到的**同源**（`DownloadSummary.make(from: allTasks)`） |
| `Downloader.start` / `startAll` | `func start(id: String) async` / `func startAll() async` | 提交到队列不等结果 | `.paused`/`.failed` 会被重新排队；`.running`/terminal 是 no-op |
| `Downloader.resume` | `func resume(id: String) async` | `.paused`/`.failed` → 排队 | 字节偏移**不收参数**，从 `.part` 读回来 |
| `Downloader.run` | `@discardableResult func run(id: String) async throws -> URL` | 跑到终态并返回文件 URL | 同一 id 的**并发调用共享同一个终态**；暂停期间调用者保持 park，取消则抛 `DownloadError.cancelled` |
| `Downloader.pause` | `func pause(id: String) async` | 停传输、留 `.part` | `.running` 时**真的取消在飞传输并等 worker 退出**才让出槽位 |
| `Downloader.cancel` | `func cancel(id: String) async` | 停传输、**删 `.part`**、`.canceled` | 先停 worker 再删文件（顺序不能反）；`.failed` 也可 cancel |
| `Downloader.cancelAll` | `func cancelAll() async` | 按提交序逐个 cancel | — |
| `DownloadNotifier` | `protocol { func notifyProgress(_ summary: DownloadSummary); func notifyPausedBySystem(); func clear() }` | 通知栏接缝 | 队列已做去重，实现**不要**再加节流 |
| `NoOpDownloadNotifier` | `static let shared` | 默认实现 | 什么都不做 |
| `RecordingDownloadNotifier` | `init()`；`var recorded: [String]`、`var summaries: [DownloadSummary]`、`var clearCount: Int` | 测试/自实现参考 | — |
| `DownloadTransferRequest` | `struct`：`url`、`headers`、`resumeFrom: Int64`、`destination: URL` | 一次尝试的输入 | `resumeFrom > 0` 表示"发 `Range` 并**追加**"，transport 绝不截断 |
| `DownloadTransferResult` | `struct`：`statusCode: Int`、`bytesOnDisk: Int64`、`totalBytes: Int64`（`-1` = 未知） | 一次尝试的结果 | 续传请求回 `200` 必须由 transport 报 `unexpectedResponse` |
| `DownloadTransport` | `protocol { func transfer(_ request: DownloadTransferRequest, onProgress: @Sendable (Int64, Int64) async -> Void) async throws -> DownloadTransferResult }` | 字节怎么落盘 | 一次调用 = 一次尝试；尝试、退避、槽位全归队列管 |
| `URLSessionDownloadTransport` | `init(configuration: URLSessionConfiguration = .default)` | 真实现 | `dataTask` + delegate 流式写盘（不是 `downloadTask`，见"常见坑"） |

## 不变量（改代码前必读）

1. **`taskID` 必须是 `url|fileName` 的纯函数。** 一旦改成随机/带时间的 id，"重启后 `enqueue` 接着原来的 `.part` 继续"立刻失效，表现是每次冷启动都从 0 重下。`DownloadRequestTests` 守这一点。
2. **`.part` 文件存在就是可续传。** `enqueue` 用它的真实大小把任务标成 `.paused`；`runWorker` **每次尝试都重新读**它（不能缓存），因为暂停可能发生在两次尝试之间。
3. **续传必须拿到 `206`。** 收到 `200` 就是"服务端要你从头来"，必须报 `unexpectedResponse` 而不是静默追加（追加一个完整 body 到一个半截文件上会得到**看起来成功、内容损坏**的结果）。`206` 的 `Content-Range` 起点与请求不符也算这一类。
4. **校验失败不重试。** `checksumMismatch` 直接进 `.failed`：同样的字节再下一次还是错的。
5. **`maxConcurrent` 由 `workers.count` 决定，且只在一个地方决定。** `pump()` 是**唯一**创建 worker 的地方（`while workers.count < config.maxConcurrent`）；一个并发槽 == `workers` 里的一个 entry。**不要**在旁边加 `Semaphore`/`Mutex`——"谁启动下一个"有两个决策点就一定会超发。`pump()` 里还有一条"没进展就退出"的防御:防止将来改成 `startWorker` 可能不占槽时在 actor 内死循环（那是不可杀的挂起）。
6. **出队 = 优先级降序 + 同优先级提交序。** `waiting` 是提交序数组，`nextCandidate()` 只被**严格更大**的优先级替换，所以 FIFO 是"同优先级"的子集。把它简化成纯 FIFO 会丢掉 `priority`，而 `priority` 是公开 API。
7. **`pause` 必须真的取消在飞传输并 `await` worker 退出。** `stopWorker` 里那个 `await worker.value` 不是多余的：不等，就可能出现**两条传输同时往一个 `.part` 追加**——本队列唯一不能允许的损坏。`cancel` 同理，**先停 worker 再删文件**（否则刚删的文件会被还在写的那次传输重建）。
8. **可重试失败保持 `.running` 占着槽位。** 它不回队尾、不放槽、不新开传输，只在退避后自己重试，`maxAttempts` 用完才 `.failed` 并让出槽位。改成"回队尾"会让重试既能插队也能被饿死。
9. **`run(id:)` 的并发调用共享同一个终态。** 所有调用者 park 在 `waiters[id]`，终态时一起 resume（成功给 URL，失败给同一个 error）。同一个 id 并发 `run` **不再**抛 "already running"。
10. **暂停期间 park 的等待者不会被唤醒。** 这是刻意的（`.paused` 不是终态）：resume 后继续等，cancel 才以 `.cancelled` 收尾。
11. **`enqueue` 对 terminal（`.completed`/`.canceled`）任务会重建。** 否则一个被取消的请求永远无法重新入队（id 是纯函数，永远撞回那个死任务）。
12. **worker 事件靠 `generation` 过滤。** 每次交给新 worker 或拆除时自增；`applyProgress`/`noteRetry`/`finish*` 都先比对 generation，否则旧的迟到的进度回调会覆盖新状态。
13. **`overallPercent` 的口径不能改**：只算 `.running`；任一 running 的 `total <= 0` → 整体 `-1`；否则 `Int((sum(done) * 100) / sum(total))`（**整数截断**，不是四舍五入）。两端展示同一个数字，公式不同会被当成 bug。
14. **通知要合并。** `publish()` 丢掉与上一个**完全相同**的 summary（一个任务完成会同时"释放槽位 + 启动下一个"，不合并就会给用户一个从未存在过的状态发两次通知）；队列彻底空闲（`activeCount == 0 && queuedCount == 0 && !canResume`）时调 `notifier.clear()`。
15. **`enqueue` 不启动传输。** 这个拆分正是"`enqueue` 能先告诉你'有 `.part`，可续传'"的原因。
16. **`progress` 在 `.paused` 上也必须可读，且等于暂停那一刻的值。** `DownloadState.paused` 带着 `bytesDownloaded`/`totalBytes`，`progress` 与 `.running` 走同一条公式——暂停把一个正在动的进度条冻住，不是把它清零。宿主列表里暂停中的行仍然要显示"已下 50%"。Android 侧的 `DownloadState.Paused` 有同一个访问器（同一轮改动加上去的）；两边唯一的差别是**未知总大小的哨兵**：iOS 是 `nil`，Android 是 `-1f`。

## 最小用法（可直接复制）

```swift
import AppKitDownloadKit
import Foundation

func downloadOne() async throws {
    let downloader = Downloader(
        config: DownloadConfig(
            downloadDirectory: DownloadConfig.defaultDirectory,
            maxConcurrent: 2,                                   // 同时最多 2 条传输
            retryPolicy: DownloadRetryPolicy(maxAttempts: 3, baseDelaySeconds: 0.5)
        )
    )

    // ① 登记（不启动）。有 .part 时会直接返回 .paused。
    let task = await downloader.enqueue(
        DownloadRequest(
            url: URL(string: "https://example.com/a.zip")!,
            fileName: "a.zip",
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            priority: 10
        )
    )

    // ② 看汇总（同优先级按提交序，priority 高的先跑）
    let summary = await downloader.summary
    print("active=\(summary.activeCount) queued=\(summary.queuedCount) percent=\(summary.overallPercent)%")

    // ③ 跑到终态。失败时 state 里也有原因，两条路都要看。
    do {
        let fileURL: URL = try await downloader.run(id: task.id)
        print("saved to \(fileURL.path)")
    } catch {
        let state = await downloader.task(id: task.id)?.state
        print("failed: \(error) state=\(String(describing: state))")
    }

    // ④ 暂停 / 恢复 / 取消
    await downloader.pause(id: task.id)     // 保留 .part，状态 .paused
    await downloader.resume(id: task.id)    // 从 .part 的真实大小续传
    await downloader.cancel(id: task.id)    // 删掉 .part，状态 .canceled
}
```

纯函数汇总（demo 的"Runs"页就是这段，不碰网络）：

```swift
let tasks = [
    DownloadTask(id: "big", request: DownloadRequest(url: URL(string: "https://e.com/big.bin")!, fileName: "big.bin"),
                 state: .running(bytesDownloaded: 100_000_000, totalBytes: 1_000_000_000)),
    DownloadTask(id: "small", request: DownloadRequest(url: URL(string: "https://e.com/small.bin")!, fileName: "small.bin"),
                 state: .running(bytesDownloaded: 10_000_000, totalBytes: 10_000_000)),
    DownloadTask(id: "queued", request: DownloadRequest(url: URL(string: "https://e.com/q.bin")!, fileName: "q.bin"),
                 state: .queued),
]
let summary = DownloadSummary.make(from: tasks)   // percent == 10（不是 55），active == 2，queued == 1
```

## 常见坑 / 不要做

- **不要在 `Downloader` 旁边再加 `Semaphore`/`Mutex`/第二个"启动下一个"的地方。** 见不变量 5：`workers.count` 是唯一计数器，违反就是超发或永久少一个槽。
- **不要用 `URLSession.downloadTask` 换掉 `URLSessionDownloadTransport`。** `downloadTask` 只在整体完成时才交出字节，一取消/一暂停磁盘上什么都没有——"暂停后 `Range` 续传"当场失效。流式 `dataTask` + delegate 是这条能力的前提。
- **不要把 `stopWorker` 里的 `await` 去掉。** 两条传输同时追一个 `.part` 的损坏不可恢复，而且不会报错。
- **不要"顺手"把可重试失败改成回队尾。** 见不变量 8。
- **不要假设 `.failed` 是终态。** `.part` 还在，`resume(id:)` 能接着下；只有 `.completed`/`.canceled` 不可恢复（与 Android README 同一句警告）。
- **不要在 `onProgress` 回调里加自己的节流/去重。** 队列已经合并过完全相同的 summary；平台侧再加一层只会让进度条跳。
- **不要在 widget/通知扩展里 `new Downloader`。** 队列状态在进程内存里（`entries`/`workers`/`waiters`），两个进程各跑一份必然互相踩 `.part`。
- **不要指望 `pause` 后 `run(id:)` 会返回。** 它 park 到终态为止（resume 或 cancel）。
- **`run(id:)` 对未知 id 抛的是 `DownloadError.unexpectedResponse(httpCode: -1, detail: "unknown task <id>")`**——语义上有点勉强（那是"续传响应不对"的 case），宿主判断错误类型时别把它当成网络问题。

### 已知缺口（写在这里，别以为是实现）

- ⚠️ **`DownloadConfig.allowsCellular` 和 `DownloadRequest.allowsMeteredNetwork` 从来没被读过**（`grep` 只有赋值与初始化）。也就是说"仅 Wi-Fi 下载"目前是**假开关**。Android 用 `ConnectivityManager` + `allowMetered`；iOS 要接得靠 `NWPathMonitor`（`AppKitNet` 里有 `NetworkMonitor`，这里没接）。
- ⚠️ **`DownloadNotifier.notifyPausedBySystem()` 从没被调用过。** 它在 Android 上表示"前台服务时间到期，系统把传输暂停了"；iOS 没有这个事件，于是这个协议方法是纯死接口（保留是为了协议对齐）。
- ⚠️ **退避没有抖动**：`delaySeconds` 是纯指数（`base * 2^(n-1)`），Android 侧是"指数退避 + 抖动"。一大批任务同时失败时会同步重试。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'DownloadQueueConcurrencyTests'"   # 10 个：并发上限/FIFO/取消排队/暂停续传/重试占槽/去重/queuedCount/cancel/park/resume
swift test   # 全量跑，按 suite 名 grep "Test Suite 'DownloadSummaryPercentTests'"     # 5 个：字节加权/未知总大小/queued+paused 不算/完成不算活跃/整数截断
swift test   # 全量跑，按 suite 名 grep "Test Suite 'DownloadRequestTests'"            # 2 个：taskID 稳定性与差异化
swift test   # 全量跑，按 suite 名 grep "Test Suite 'DownloaderStateTests'"            # 1 个：.part 存在 → enqueue 返回 .paused + 字节数
swift test   # 全量跑，按 suite 名 grep "Test Suite 'DownloadSummaryTests'"            # 3 个：活跃/可续传计数、未知 → -1、progress 不除零
swift test   # 全量跑，按 suite 名 grep "Test Suite 'DownloadProgressTests'"           # 3 个：暂停 50/100 → 0.5、未知总大小 → nil、真传输里 pause 后进度不丢
swift test   # 全量跑，按 suite 名 grep "Test Suite 'FileChecksumTests'"               # 2 个：标准 "abc" 向量、错误带 expected/actual
swift test   # 全量跑，按 suite 名 grep "Test Suite 'DownloadRetryPolicyTests'"        # 2 个：指数退避、maxAttempts 下限
```

成功判据：`Executed N tests, with 0 failures`。

- 测试文件：`Tests/AppKitDownloadKitTests/{DownloadQueueTests,DownloadSummaryTests,DownloadKitTests,DownloadProgressTests}.swift`。并发用例全部用 `ControlledTransport` + `TestGate`（可控闸门）驱动，**没有 `Task.sleep` 赌时序**；`baseDelaySeconds: 0` 让重试可观察。
- **没测到的**（改这些地方要补）：
  - `URLSessionDownloadTransport` 整体：真 HTTP、`Range` 请求头、`200`-on-resume 拒绝、`Content-Range` 起点校验、`OpenHandlingTruncation`、取消时 `onTermination` 真的 cancel task。`parseContentRange` 是 `internal` 且**没有任何单测**（输入如 `bytes 100-999/1000`、`bytes 100-999/*`）。
  - `checksumMismatch` 的**端到端**路径（只测了错误的 `localizedDescription` 文案，没有一次"下完但 hash 不对 → 不重试"的队列用例）。
  - 两路并发 `run(id:)` 共享同一终态（只有"cancel 唤醒等待者"那一条）。
  - `.queued` 阶段 `pause` 之后再 `resume`（FIFO 位置是否保持）。
  - `metricsSink` 上报（`report(request:status:startedAt:failed:)` 没有断言）。
  - `noProgress` 防御分支、`abandonWorker` 的 `.paused` 兜底。

## 与 Android 的差异

1. **`AppKitDownloadKit → AppKitNet` 这条边在 iOS 上不是必需的**（`URLSession` 白给了流式 body / 连接池 / TLS 会话复用），保留只为映射 1:1 + 复用 `NetworkMetricsSink`。单独用 downloadkit 时删掉这条边是安全的，但要同时改 `Package.swift`、`check-module-graph.swift`、`../../README.md` 三处（`../../README.md` 差异清单第 3 条）。
2. **`DownloadSummary` 多了 `queuedCount`**：`activeCount` 仍只表示"正在传输"，另加"等槽位的"。Android 把 Queued 折进 `activeCount`，进度条分不出"在传"和"在等"（`../../README.md` 差异清单第 12 条）。
3. **`run(id:)` 不再抛 "already running"**：并发调用共享同一终态（签名没变、行为变了）；`enqueue` 对 `canceled`/`completed` 会重建任务（`../../README.md` 差异清单第 13 条）。
4. **`overallPercent` 已对齐**（不再算差异）：只算 running、任一未知即 `-1`、字节加权、整数截断，逐字照 `DownloadService.summarize`（`../../README.md` 差异清单第 14 条）。
5. **没有前台服务、没有 `DownloadService.onTimeout`、没有通知权限检查、没有 WorkManager**；`DownloadNotifier` 是宿主自己画的接缝，默认 no-op。
6. **没有单例入口**：Android 是 `Downloader.getInstance(context, config)`（"第一个调用者说了算"），iOS 是组合根里 `new` 一个 `actor`（`../../Examples/Composition/Composition.swift`）。多实例不会互相保护——同一目录两个 `Downloader` 会抢同一个 `.part`。
7. **`DownloadError` 少了 Android 的 `Unknown`**；多了 `unexpectedResponse` 的 `detail` 字段（用于区分"回了 200"和"`Content-Range` 起点不符"）。
8. **重试退避没有抖动**（见"已知缺口"）。
9. **`allowsMetered` 语义缺失**：Android 真的用它判断蜂窝网络，iOS 只是存着。
10. **没有 `tasks: StateFlow` / `observe(id): Flow`**：iOS 侧只有快照属性（`allTasks`/`task(id:)`/`summary`）与 `DownloadNotifier` 回调。宿主做进度条要自己加一层（轮询，或把 `notifyProgress` 当刷新信号）。这是本轮**没有做**的东西，不是等价物——写新 UI 时别去找 `observe`。
11. **`progress` 的未知总大小哨兵不同：iOS `nil`，Android `-1f`。** 语义一致（"不知道总大小，画不了进度"），表达不同——iOS 用 `Double?`，Android 用 `Float` 加哨兵值。另外 iOS 的 `progress` 做了 `min(1, …)` 上限（服务端报错字节数时进度条不会溢出），`.completed` 直接返回 `1`；Android 的 `DownloadState.Completed` 目前**没有** `progress` 访问器，只有 `Completed.totalBytes`。这三处是形状差异，不是口径差异 —— 别为了"对齐"把 `nil` 改成 `-1`（Swift 里 `-1` 会被当成 0 之前的值画出来）。
