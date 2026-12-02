# :downloadkit

## 这是什么 / 不是什么

断点续传下载库：HTTP Range 续传、任务队列（并发上限 + 优先级）、磁盘持久化
（进程重启后可恢复）、可选前台服务 + 通知栏进度。入口是 `Downloader`（一个
按 `Context` 分进程单例的门面，形状照抄 `android.app.DownloadManager`/
`androidx.work.WorkManager` 的 `getInstance(context)` 惯例）。

**不是**：不是通用 HTTP 客户端（那是 `:core-net`），不做图片/视频解码或播放，
不做文件校验以外的内容处理，不管理下载完成后的文件生命周期（下载到哪、什么
时候删，由消费方通过 `DownloadRequest.destDir` 和自己的业务逻辑决定）。

## 独立引入

```kotlin
implementation("com.github.sanatowhite.sdk:downloadkit:<version>")
```

零 Hilt。`Downloader.getInstance(context)` 一行拿到可用实例，不需要任何 DI
框架。想要 Hilt 一键接线（`@Inject constructor(downloader: Downloader)`）,
额外引入 `:downloadkit-hilt`（见其 README）。

## 为什么这个模块依赖 :core-net（不是零依赖自包含）

本仓其余 `*kit` 模块（`:updatechecker`、`:backupkit`、`:logkit`）都是零内部
依赖、纯 `HttpURLConnection`/`android.*` 的自包含库。`:downloadkit` 是第一个
例外——`docs/adr/0013-downloadkit-depends-on-core-net.md` 记录了完整取舍，
核心理由：Range 续传需要流式响应体 + 连接池，用 `HttpURLConnection` 手写会
重新发明 OkHttp 已经踩过的所有坑（连接复用、TLS 会话缓存、chunked 传输）。
代价是发布 POM 会带上 okhttp + retrofit + kotlinx-serialization 三条传递链
——这是 ADR 0013 里权衡后接受的成本，不是疏漏。

## AI 接入指南（可直接执行）

### 最小可用：手动构造，零 DI

```kotlin
val downloader = Downloader.getInstance(context)  // context 会被转成 applicationContext
val id = downloader.enqueue(
    DownloadRequest(url = "https://example.com/file.zip", fileName = "file.zip"),
)
downloader.observe(id).collect { state -> /* DownloadState.Queued/Running/Paused/Completed/Failed/Canceled */ }
```

`enqueue()` 用 `url` + `fileName` 派生一个**确定性** id（`taskIdFor`，SHA-256
截断）——同一对 `url`/`fileName` 再次 `enqueue()`（比如进程重启后）是幂等的：
直接续接已有任务的进度，不会开一个重复任务。这是"断点续传"在 API 层面的
真正含义，不只是"Range 头写对了"。

### 自定义并发上限 / 重试策略 / 通知开关

```kotlin
val config = DownloadConfig(
    downloadDir = File(context.filesDir, "downloads"),
    maxConcurrent = 3,               // 默认 3
    retryPolicy = DownloadRetryPolicy(maxAttempts = 5),   // 指数退避 + 抖动
    notificationsEnabled = true,      // false = 只在进程内跑队列，不拉前台服务/不发通知
)
val downloader = Downloader.getInstance(context, config = config)
```

⚠️ `getInstance()` 是"第一个调用者说了算"——`config`/`client`/`notifier`
只在进程首次调用时生效。想要自定义配置，在 `Application.onCreate()` 里尽早
调一次；晚于其他调用方的 `getInstance()` 调用不会改变已经创建的实例。

### 重定向：默认只允许同源，跨源要显式放行

`3xx` 不再交给 OkHttp 默认的"跟到哪算哪"。引擎派生一个
`followRedirects(false)` 的 client 自己走每一跳，规则是：

- **同 scheme + 同 host**（端口不比较）→ 跟随。`Range`/`If-Range`/调用方头
  原样带到下一跳，续传语义不变。
- **跨源** → 立即以 `DownloadError.UnexpectedResponse` 终止，**不会**把请求
  发给那个 host。理由不是洁癖：`Range`/`resumeFrom` 是相对**初始** URL 算的，
  跟到另一个源站就可能把另一份文件的字节拼进以初始 URL 命名的 `.part`；
  同时请求头（私有文件的 `Authorization`）也就交给了 `Location` 指名的任何
  一方。
- **预签名 URL → CDN** 这种合法的跨源跳转，用
  `DownloadConfig.allowedRedirectHosts` 显式放行（host 大小写不敏感、不比端口）：

  ```kotlin
  val config = DownloadConfig.default(context).also {
      it.allowedRedirectHosts = setOf("cdn.example.com")
  }
  ```

- `https` → `http` 的跳转即使 host 在白名单里也拒绝——那是静默降级。

⚠️ `allowedRedirectHosts` 是**类体里的 `var`，不是主构造参数**：
`DownloadConfig` 是已发布的 `data class`，加主构造参数会删掉现有的
`copy(...)` JVM 签名和旧构造器（二进制不兼容）。代价是 `copy()`/`equals()`
不带它——复制出来的 config 退回"只允许同源"，即**往更严的方向**失效。
它是每跳实时读取的，构造完 `Downloader` 之后再改也生效。

### 多个 `Downloader` 实例(两个互不干扰的下载通道)

`getInstance()` 只是"进程内一个"的便利入口。需要第二个隔离实例时直接用公开
构造函数——每个实例有自己的队列、自己的磁盘 `TaskStore`、自己的
`CoroutineScope`：

```kotlin
val appDownloads = Downloader(
    context,
    DownloadConfig(downloadDir = File(context.filesDir, "downloads")),
)
val modelDownloads = Downloader(
    context,
    DownloadConfig(
        downloadDir = File(context.cacheDir, "model-downloads"),  // 必须不同目录
        maxConcurrent = 1,                                        // 独立并发上限
        notificationsEnabled = false,
    ),
)
// 一个实例的在途任务不会出现在另一个实例的 tasks 里。
```

**什么时候用哪个**

- 用 `getInstance()`：App 的"主下载"。它是一切共享设施的锚点——`DownloadService`
  由系统实例化,只能按 `getInstance()` 找回实例,所以**前台服务+通知只驱动
  单例的那条队列**。
- 用构造函数：测试夹具、Demo 里两条独立传输通道、某个模块自己的私有缓存目录、
  需要不同并发/重试策略的第二条通道。

**共享的 / 不共享的**

| | 说明 |
|---|---|
| 不共享 | 队列、任务表(`tasks`)、`.part`/`.meta` 落盘目录、协程作用域、并发上限、重试策略 |
| 共享 | 你传进去的 `OkHttpClient`(同一条连接池/dispatcher 会互相排队,需要彻底隔离就各自 `downloadOkHttpClient(...)` 派生);通知渠道与那条聚合通知 id;`DownloadService` 本身(只服务单例) |

⚠️ **两个实例绝不能指向同一个 `downloadDir`**——它们会争抢同一批 `.part`/`.meta`
文件,任务表也会互相覆盖。目录唯一性是"第二个实例安全"的唯一前提。

### 进度

`Running`、`Paused`、`Completed` 都有 `progress: Float`，语义完全一致：已下载
比例,`-1f` 表示服务端还没给出总大小。不用自己写 `if (total > 0) … else -1f`
这种helper——暂停态正是要画进度条的时候,`Completed` 在知道总大小时恒为 `1f`。

### 暂停 / 恢复 / 取消

```kotlin
downloader.pause(id)      // 取消正在跑的传输，保留 .part 文件，状态 → Paused
downloader.resume(id)     // Paused/Failed → 重新排队
downloader.cancel(id)     // 删除 .part/.meta，状态 → Canceled（不可恢复）
downloader.cancelAll()
```

### 安全边界（磁盘上的四件事）

`:downloadkit` 会在 `downloadDir` 里留下 `.part`（字节）和 `<id>.meta`（JSON
checkpoint）。这个目录里的内容**每次启动都按不可信输入处理**，原因和规则如下。

1. **默认目录是内部存储**：`DownloadConfig.default(context)` 是
   `context.filesDir/downloadkit`。不再是 `getExternalFilesDir`——API 24–28 上
   任何持 `READ_EXTERNAL_STORAGE` 的应用都能读 `/sdcard/Android/data/<pkg>/…`，
   而 `.meta` 会带上请求头。要放到外部存储（比如换张 SD 卡存大文件）是宿主的
   显式选择：自己构造 `DownloadConfig(downloadDir = …)`。
2. **外部存储上不落凭据头**：当 `DownloadConfig.isOnExternalStorage(context, dir)`
   为真时，`.meta` 里的 `Authorization` / `Cookie` / `Proxy-Authorization` /
   `Set-Cookie`（大小写不敏感）会被剥掉，并给该 checkpoint 标上"凭据已被剥离"。
   **代价**：这样的任务在进程重启后无法续传，恢复出来就是
   `DownloadState.Failed(DownloadError.CredentialsUnavailable)`，不会拿空请求头
   去撞一串 401。要让带凭据的下载跨重启，`Downloader.enqueue` 重新入队一次
   （带上新请求头）即可——`enqueue` 对这类失败任务是**替换**而不是幂等跳过。
   内部存储目录不受影响，凭据头照常持久化、照常续传。
3. **文件名是文件名，不是路径**：`DownloadRequest.fileName` 在构造时就校验
   （`IllegalArgumentException`）——不允许路径分隔符、`.`/`..`、控制字符、
   超长、空串。要放到子目录请用 `DownloadRequest.destDir`。同一条规则在
   `TaskStore.destinationFile` 和恢复路径上各执行一次（`store/FileNamePolicy.kt`）。
4. **恢复不执行任何东西**：`TaskStore.loadAll()` 只接受文件名与 id 一致、
   id 与 `url`+`fileName` 推导结果一致、`fileName` 合规、`destDir` 落在
   `downloadDir` 内的 checkpoint，并且**一律把 `QUEUED` 降级为 `PAUSED`**
   （`QUEUED` 只存在于内存里）。也就是说：别的应用往目录里塞一个 `.meta`
   不会导致宿主机下次启动自动下载/自动写入，也不会被执行。

**完成发布是原子的**：`.part` 变成最终文件是一次 `rename`（同目录时直接改名，
跨目录时先写目标目录里的临时文件再改名）。`File.copyTo(overwrite = true)`
那种"先删旧的再逐块写"的语义在这里是禁止的——中途被杀/磁盘满会同时丢掉旧文件
和新字节。失败时旧文件保持完好，任务进 `Failed`，`.part` 还在，可以 `resume`。

### 进程重启之后会发生什么

- 有 `.part` 的任务恢复成 `Paused`（字节数从磁盘读回），**不会自动开始**：
  `resume(id)` 才继续；`enqueue` 同一个请求是幂等的（不会重复下载，也不会
  替你启动）。
- 凭据被剥离过的任务恢复成 `Failed(CredentialsUnavailable)`：需要重新
  `enqueue` 带上请求头。
- 目录里不合规的 `.meta` 直接忽略（不恢复、不报错、不删除）。

### 不要做的事

- **不要**自己拼 `Range`/`If-Range` 头调用 `OkHttpDownloadEngine`——那是
  `internal` 实现细节，公开入口只有 `Downloader`。
- **不要**把 `HttpClientFactory.okHttpClient()` 的返回值直接传给
  `Downloader.getInstance(client = ...)`——它的 `callTimeout(30s)` 会杀掉任何
  超过 30 秒的下载。要传自定义 `OkHttpClient`，先过一遍
  `Downloader.downloadOkHttpClient(base)`（同 `:core-net` `WebSocketFactory`
  的派生 client 模式）。
- **不要**假设 `DownloadState.Failed` 是终态——`.part` 文件还在，`resume()`
  可以从断点继续；真正不可恢复的终态只有 `Completed`/`Canceled`。
  （唯一例外是 `CredentialsUnavailable`：见上面的安全边界第 2 条。）
- **不要**把 `fileName` 当成相对路径传（`"sub/dir.bin"`、`"../x"`）——构造
  请求时就会抛 `IllegalArgumentException`。
- **不要**把 `downloadDir` 指到外部存储后又指望带凭据的下载能跨重启续传。
- **不要**为了让预签名 URL 能用就把 `allowedRedirectHosts` 放成"任意 host"
  的等价物（比如把常见 CDN 全塞进去）——它的意义是"这个 host 是我知道并且
  信任的跳转目标"。真要多个，就一条条列。默认值（空集 = 只允许同源）是唯一
  不需要任何人做决定就安全的那一档。

## 公开 API

- `Downloader` — 门面。`tasks: StateFlow<List<DownloadTask>>`、
  `enqueue`/`pause`/`resume`/`cancel`/`cancelAll`/`observe`、
  `hasNotificationPermission()`、公开构造器 `Downloader(context, config, client, notifier)`
  (独立实例)、`companion.getInstance()`(进程单例)/`downloadOkHttpClient()`。
- `DownloadRequest` — `url`/`fileName`/`destDir`/`sha256`/`headers`/`allowMetered`/`priority`。
  `fileName` 是**文件名**，构造时校验（见"安全边界"第 3 条）。
- `DownloadTask` / `DownloadState`（`Queued`/`Running`/`Paused`/`Completed`/`Failed`/`Canceled`，sealed）。
  `Running`/`Paused`/`Completed` 都有 `progress: Float`（`-1f` = 总大小未知）。
- `DownloadConfig` / `DownloadRetryPolicy`；`DownloadConfig.default(context)`（内部存储）与
  `DownloadConfig.isOnExternalStorage(context, dir)`（要不要剥凭据头的判据）。
  `DownloadConfig.allowedRedirectHosts`（跨源重定向白名单，默认空 = 只允许同源，见上面的重定向一节）。
- `DownloadError`（sealed，`Http`/`Network`/`Io`/`UnexpectedResponse`/`ChecksumMismatch`/`Canceled`/`CredentialsUnavailable`/`MaxRetriesExceeded`/`Unknown`）。
- `notify.DownloadNotifier` — 通知栏渲染接口，`notify.AndroidDownloadNotifier` 是默认实现，均可替换。

## 已知限制 / 不要做的事

- 前台服务在 API 31+ 若 App 处于后台会被系统拒绝启动（`ensureStarted` 已捕获
  并吞掉这个异常）——下载不受影响，只是没有可见通知，直到下次进前台。
- API 35+ 的 `dataSync` 前台服务类型有约 6 小时执行上限；到点后
  `DownloadService.onTimeout` 会自动暂停所有任务并优雅退出前台，不会崩溃。
- 通知栏是**一条汇总通知**（"下载中 2/5 · 43%"），不是每任务一条——见
  `notify/DownloadService.kt` 的 KDoc。
- 断点续传依赖服务端支持 `Range`/`If-Range`；服务端不支持时会整段重下（有先
  例保护：不会因为不支持续传就报错，只是效率退化）。
- ⚠️ `DownloadRequest.allowMetered` 目前**存了但没人读**（`TaskMetadata` 里有，
  `DownloadQueue` 不判断）——"仅 Wi-Fi 下载"在 Android 侧还是假开关。iOS 侧
  （`AppKitDownloadKit`）已经通过 `URLSessionConfiguration.allowsCellularAccess`
  真的生效；Android 要接得往 `DownloadQueue.scheduleNext` 注入
  `ConnectivityManager` 的网络状态，本轮没做（不在这次安全修复的范围内，
  不想留一个"有时生效"的半截判断）。
- ⚠️ `destDir` 指向 `downloadDir` 之外的目录时，任务**不能跨进程重启续传**：
  `TaskStore.loadAll()` 只恢复落在 `downloadDir` 内的任务（安全边界第 4 条），
  这样的 checkpoint 会被忽略，重新 `enqueue` 会从头下一遍。
