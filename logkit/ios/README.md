# AppKitLogKit — 加密滚动日志管道：非阻塞写入、单写者保序、`LKF1` 落盘（与 Android 双向兼容）

> Android 对应：`:logkit`｜依赖（机检）：无（零内部依赖，连 `AppKitCommon` 都不许碰）｜谁依赖它：包内只有可执行工具 `LogKitDecrypt`（`swift run logkit-decrypt`）；库一律不许依赖它

## 它做什么 / 不做什么

一条**管道**，不是探测器：

1. `v/d/i/w/e` 五级 + `tag`，任意线程可调，调用方**永不阻塞**（一次锁内打 `seq` + 入队）。
2. 一个串行写线程把队列排空，按 `maxFrameBytes` 切帧：每帧 **raw deflate + AES-256-GCM**，每帧独立（截尾不会毁掉整个文件）。
3. 每文件一个随机内容密钥，用 **ECIES-P256**（P-256 ECDH + HKDF-SHA256）包裹给一个收件方公钥；私钥离线，只有拿到私钥的人能解。
4. 按 `maxFileBytes` 滚动，按 `maxFileCount` / `totalBudgetBytes` **最旧优先**淘汰。
5. `fatal()` 写完立刻 `fsync`；`flushBlocking(timeout:)` / `flush()` 供"马上要崩/马上退出"用。
6. `export(to:)` 打一个 zip（每档一个 entry + `manifest.txt`）；`archiveURLs()` 给分享面板。
7. `LogArchiveReader` 反方向读回来（给运维/支持用，也是 CLI 的实现）。

**不做**：

- **不检测崩溃/ANR/卡顿。** 那是 `AppKitTelemetry` 的活；它通过组合根里的 `LogKitDiagnosticLogSink` 往这里写。给 `AppKitLogKit` 加一条指向遥测的边方向是反的（Tier 0 铁律 + `../../docs/ios-agents.md` 第 2 条）。
- **不做同意门控。** 没有任何 `telemetryEnabled` 检查——上线前宿主自己决定要不要装。
- **不做 PII 过滤/脱敏。** 加密保护的是传输与静态存储，挡不住你自己把 token 写进日志。
- **没有 `shutdown()`。** 进程随时会被杀，而公开 API 只增不减：一个设计错的 `shutdown()` 就是永久的。持久性靠 `flushBlocking`。
- **不按时间滚动**，只按字节。
- **不上报、不重传、不联网。**

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `LogKit` | `final class: @unchecked Sendable`，`static let shared`，`init()`，`static var defaultDirectory: URL` | 管道 | 默认目录是 `<caches>/appkit-logkit`（caches 而非 Documents：诊断数据可被系统回收） |
| `LogKit.install` | `@discardableResult func install(directory: URL = LogKit.defaultDirectory, config: LogKitConfig = LogKitConfig()) -> Bool` | 装管道 | **永不抛**。已装 → `false`；目录建不出来 → `false` 且保持未安装（之后所有写都是 no-op） |
| `LogKit.isInstalled` | `var isInstalled: Bool { get }` | — | — |
| `LogKit.isHealthy` | `var isHealthy: Bool { get }` | 上一次写是否失败过 | 未安装时返回 `false`（`store == nil`）：没在持久化就不算健康，这是刻意的且有测试守着 |
| `LogKit.v/d/i/w/e` | `func verbose(_ message: String, tag: String = "app")` 等五个（`warning`、`error`） | 写一行 | 未安装 → 静默 no-op；低于 `minLevel` → 直接丢 |
| `LogKit.log` | `func log(_ level: LogLevel, tag: String, message: String)` | 带级别写 | 同上 |
| `LogKit.fatal` | `@discardableResult func fatal(tag: String, message: String, error: (any Error)? = nil) -> Bool` | 崩溃入口：写 `.error` + 立刻 flush | 返回值是 `flushBlocking(timeout: 0.5)` 的结果（超时写死 0.5s，没有配置项） |
| `LogKit.flushBlocking` | `@discardableResult func flushBlocking(timeout: TimeInterval) -> Bool` | 阻塞调用线程直到排空 + `fsync` | 未安装返回 `true`（空真）；**不要在 UI 线程调**；超时**或**自上次成功以来有写失败都返回 `false`；在 writer 队列上调用会原地排空（不排队、不死锁） |
| `LogKit.flush` | `@discardableResult func flush() async -> Bool` | 异步版 | 返回 `storeSnapshot?.lastWriteFailed == false` |
| `LogKit.stats` | `func stats() -> LogKitStats` | 快照（文件列表/字节/丢弃计数/健康） | 内部**先 flush**，再 `writerQueue.sync`；在 writer 队列上调用时原地执行（不 `sync`） |
| `LogKit.droppedRecordCount` | `func droppedRecordCount() -> Int` | 队列溢出累计丢了多少条 | 单调递增，不清零（`purge` 也不清） |
| `LogKit.purge` | `@discardableResult func purge() -> Int` | 删掉所有档案 | 返回删了几个文件；同时清空内存队列并把文件序号归 0 |
| `LogKit.archiveURLs` | `func archiveURLs() -> [URL]` | 现有档案（按 fileSeq 排序） | 给分享面板用 |
| `LogKit.export` | `@discardableResult func export(to destination: URL) -> Bool` | 打 zip | 未安装 → `false` 且不建文件；会**先关当前文件**再打包；IO 量 ≈ 整个预算（~5 MB），别在主线程调 |
| `LogKitConfig` | `struct`：`minLevel`（默认 `.debug`）、`queueCapacity`（4096）、`maxFileBytes`（1 MiB）、`totalBudgetBytes`（5 MiB）、`maxFileCount`（24）、`maxFrameBytes`（32 KiB）、`maxMessageBytes`（8192）、`mirrorToOSLog`（false，**release 里被忽略**——见不变量 20）、`recipientPublicKeyBase64`、`recipientKeyID`、`metadata` | 配置 | `init` 里全部有下界钳位；`with { … }` 是流式改法；`install` 会**拷贝**这个值 |
| `BuiltInRecipientKey` | `static let keyID: UInt32 = 3_176_004_453`、`static let publicKeyBase64: String` | 默认收件方公钥（**模板钥匙**） | 私钥从未入库：**不换掉它，没人能解你的日志**（见"常见坑"） |
| `LogLevel` | `enum: Int, CaseIterable, Sendable, Comparable`：`verbose=0 … error=4` | 级别 | **冻结在这五个**：加一个 case 会破坏所有消费方的穷尽 `switch`，而公开 API 只增不减 |
| `LogKitStats` | `struct`：`files: [LogFileInfo]`、`totalBytes`、`budgetBytes`、`queuedRecords`、`nextSequence`、`droppedRecords`、`evictedFiles`、`persistenceHealthy`、`keyID`、`formatVersion` | 快照 | ⚠️ `nextSequence` 是下一个**文件**序号，不是下一条记录的 `seq`（记录序号没有对外暴露） |
| `LogFileInfo` | `struct { name; sizeBytes; fileSeq }` | 一行文件 | — |
| `LogArchiveReader.header` | `static func header(url: URL) throws -> (keyID: UInt32, metadata: [String: String], formatVersion: UInt8)` | **不需要私钥**的分诊 | 明文头就是为此存在的（设备型号、app 版本） |
| `LogArchiveReader.read` | `static func read(url: URL, privateKey: P256.KeyAgreement.PrivateKey) throws -> [DecodedLogRecord]` / `read(data:privateKey:)` | 解出记录 | 需要私钥；`keyID` 不符抛 `.keyIDMismatch` |
| `LogArchiveReader.scan` | `static func scan(url: URL, privateKey: …) throws -> LogArchiveScan` / `scan(data:privateKey:)` | 全字段 + 诊断 | CLI 用的就是它；定义在 `LogArchiveExport.swift` 的 `LogArchiveReader` 扩展里（additive，不改原类型） |
| `LogArchiveScan` | `struct { records: [LogArchiveRecord]; frames; resyncs; authenticationFailures; truncatedTailBytes; var hasDiagnostics }` | 一份档案的解码结果 | `hasDiagnostics` = 这档"不干净" |
| `LogArchiveRecord` | `struct`：`seq`、`timestampMillis`、`elapsedNanos`、`threadID`、`threadName`、`level`、`tag`、`message` | 工具视角的全字段记录 | `seq` 是唯一全序 |
| `DecodedLogRecord` | `struct { level; tag; message; timestampMillis }` | 宿主视角的精简记录 | 刻意不含 `seq`/线程（那是发布 API 的形状） |
| `LogFormatError` | `enum { truncated; badMagic; unsupportedVersion(UInt8); unsupportedAlgorithm(id:kind:); keyIDMismatch(expected:found:); invalidRecipientKey; decryptionFailed; corruptRecord }` | 读侧错误 | CRC 失败报 `.truncated`（不加新 case 是刻意的：加 case 会破坏消费方的穷尽 switch） |
| `LogKeyPair` | `static func generate() -> Generated`（`privateKey` / `publicKeyBase64SPKI` / `keyID`）、`static func publicKey(fromBase64SPKI:) throws -> P256.KeyAgreement.PublicKey` | 换钥匙用 | 与 `tools/logkit-keygen.swift` 同源 |

`internal`（改实现会碰到，不是 API）：`LogFormat`（全部格式常量）、`LogCrypto`（ECIES/HKDF/GCM）、`LogFileHeader`、`LogFrameCodec`、`LogRecordCodec`、`LogStore`（文件/滚动/淘汰，只在 writer 队列上调用）、`LogDirectory`、`LogExportArchive`、`LogWriterSeams`。

## 不变量（改代码前必读）

### 契约层

1. **`install()` 永不抛、重复安装返回 `false`。** 目录建不出来也返回 `false`（管道保持未安装，写调用继续 no-op）；"日志目录坏了"绝不能变成"app 起不来"。
2. **装之前所有写调用是静默 no-op，`flushBlocking` 返回 `true`（空真）。** 与 Android 一致：宿主不必判断是否已安装。
3. **`flushBlocking(timeout:)` 返回 `true` 当且仅当调用前被接受的记录全部落盘并 `fsync`，且自上次成功以来没有写失败。** 超时返回 `false`；调用**同时**入队的记录可能被包含也可能不被。它同时检查 `lastWriteFailed`——"排空了但有一帧没写进去"必须报 `false`，否则就是关于持久性的谎话。
4. **在 writer 队列内部调用 `flushBlocking()` / `stats()` 是合法的**（用 `DispatchSpecificKey` 认自己：原地排空 / 原地取 `stats`）。排队到自己后面会把整个 timeout 耗掉并报一个从未发生的持久化失败；`sync` 到自己身上则直接死锁。`export(to:)` / `purge()` **没有**这层保护，仍然不许在 writer 队列上调用。
5. **`drainSynchronously()` 不可重入**（`isDrainInProgress` 守卫）：`LogStore.append` 不是可重入的——内层调用会在外层还没给 `active` 赋值时再开一个文件。
6. **没有 `shutdown()`，也不要加。** 见"它做什么/不做什么"。
7. **队列满了丢最旧的。** `pending.count >= queueCapacity` → `removeFirst()` 并 `droppedRecords += 1`；丢最新的会丢掉崩溃现场，而那是日志唯一的意义。被丢的记录**仍然消耗掉了自己的 `seq`**（`seq` 在入队前分配），所以幸存记录的 `seq` 是严格递增但有缺口——`logkit-decrypt --verify-seq` 因此把缺口只当 WARN。
8. **`seq` 是格式里的唯一全序，且必须等于接受顺序。** `nextSequence` 的自增与 `pending.append` 在**同一次** `stateLock` 里完成——这正是 Android 侧那个"先打号再入队导致乱序"的 bug 的修法（`logkit/android/README.md` 的"经验教训"）。**不要**把这两步拆开。
9. **写失败绝不退化成明文。** 加密/写盘失败 → `lastWriteFailed = true` + 关闭当前文件，异常**不**向外传播（日志是旁路）。
10. **`metadata` 是明文。** 只放"app 版本/型号"这类无隐私信息；PII 进 `message`（有加密），不进 `metadata`。

### `LKF1` 磁盘格式契约（发布格式，双端共享）

`LKF1` 是 Android `:logkit` **已经发布**的格式；iOS 侧是它的 Swift 实现，读/写都必须逐字节对齐。规范在 `logkit/android/README.md` 的"归档格式"，常量在 `LogFormat`：

- 大端；`magic = "LKF1"`（帧 magic `"LKFR"`）；`formatVersion = 1`。
- **文件头**：64 字节固定 + 变长尾（`headerLength` 对齐 16，读方必须按它跳，**不得**按结构体大小推算）。`headerCrc32` 覆盖 `[0,56) ∪ [64,headerLength)`（跳过 CRC 字段自己和 `reserved1`）。
- **帧**：40 字节头 + payload；`nonce = nonceSalt(4) ‖ frameIndex(8)`，`aad = 帧头[0,36)`，`payload = AES-GCM(contentKey, nonce, aad).seal(deflate(records))`；`payloadLen` 已在 AAD 之前定稿（头永不回写）。
- **记录**：`recordLen(4) ‖ seq(8) ‖ wallMillis(8) ‖ elapsedNanos(8) ‖ threadId(4) ‖ level(1) ‖ tagLen(1) ‖ threadNameLen(2) ‖ msgLen(4) ‖ tag ‖ threadName ‖ message`（长度前缀让"部分恢复的帧"仍能吐完整记录）。
- **密钥**：每文件随机 32 字节内容密钥；`wrappedKey` 固定 125 字节 = `ephPubPoint(65) ‖ kwNonce(12) ‖ ct‖tag(48)`；`kek = HKDF-SHA256(salt="logkit/v1/salt", ikm=ECDH, info="logkit/v1/filekey"‖0x00‖keyId(4)‖fileSeq(8))`；包裹 AAD = `ephPoint ‖ keyId ‖ fileSeq`（所以一个文件的 `wrappedKey` 不能嫁接到另一个文件的头）。
- **文件命名**：`logkit-<fileSeq:%012d>-<createdAtMillis:%013d>-<processTag>.logkit`，`processTag` 只留 `[A-Za-z0-9_]`、≤ 23 字节、空则 `ios`。
- **`metadata`** 是 `k=v\n` 行（不是 JSON），iOS 按 key **排序**后写（Android 按插入序；解码端顺序无关，排序只是为了让 golden vector 可复现）。

**双端 golden vector 是这条契约的守卫**（`logkit/fixtures/`，**不在** target 目录里）：

| 文件 | 谁写 | 谁读并逐字段断言 |
|---|---|---|
| `android-written-lkf1.logkit` | Kotlin `GoldenVectors.kt`（真的 `LogWriter` 管线） | Swift `LogFormatGoldenVectorTests` |
| `ios-written-lkf1.logkit` | Swift `LogFormatGoldenVectorTests`（真的 `LogStore`/`LogFrameCodec` 路径） | Kotlin `GoldenVectorInteropTest`（独立解码器，与 `tools/logkit-decrypt` 同一条路） |

- 两个 writer 都有可注入的随机源/时钟/pid/线程身份（`LogWriterSeams`），所以"提交的 fixture 仍然等于今天 writer 的输出"是**可断言**的：`testIosWriterReproducesCommittedFixture` 不加环境变量时**断言**，加 `LOGKIT_GOLDEN_WRITE=1` 才**改写**。
- **改任何一侧的格式都必须同时重生成两份 fixture**：
  ```bash
  LOGKIT_GOLDEN_WRITE=1 ./gradlew :logkit:testDebugUnitTest --tests "io.sanato.logkit.GoldenVectorInteropTest"
  cd ios && LOGKIT_GOLDEN_WRITE=1 swift test   # 全量跑，按 suite 名 grep "Test Suite 'LogFormatGoldenVectorTests'"
  ```
  只改一侧 = 另一侧立刻红。这是唯一能防住"两边各自漂移"的机制（步骤全文见 `../../logkit/fixtures/README.md`）。
- **`Fixtures/` 不许挪进任何 target 目录**：SPM 会报 unhandled files，声明成 resources 又要改 `Package.swift`（本仓库不允许为夹具动它）。测试用 `#filePath` 往上两级找。

### 写入侧

11. **新建文件必须是 `O_CREAT|O_EXCL` 语义，永不追加已有文件。** 名字已存在就换下一个序号（`ensureActiveFile` 的 `fileExists` 检查 + `createFile` 失败也换号，最多 8 次）。原因不是洁癖：**追加进一个已有的文件会复用它的 content key 与 nonce salt，而 `frameIndex` 从 0 重新开始 = GCM nonce 重用**——这是静默且灾难性的。副产品：启动/滚动时不需要读任何旧文件，损坏文件零成本。
12. **滚动决策在 seal 之前做、用明文大小估算。** 先 `closeActive()` 再用新文件（新 key/新 salt）加密，否则会写出一个用自己的 key 解不开的帧。
13. **"最旧" = 最小 `fileSeq`，绝不用 mtime。** 用户改设备时间、NTP 校正、1 秒 mtime 粒度、`adb pull` 重写 mtime 都会让 mtime 排序反转。淘汰时**跳过当前打开的文件**，也**跳过每个 `processTag` 的最新文件**（别的进程可能还在追加它）。
14. **帧切分上限 = `min(maxFrameBytes, maxFileBytes - 头部开销)`**，且不小于 1024。一帧比文件预算还大就永远没法滚动，只会产出一个超大文件。
15. **`frameFlags` 的 flush-induced 位永远是 0。** iOS 没有 linger 定时器，写 0 才能和 Android golden fixture 逐字节一致。

### 读侧（`LogArchiveReader`）

16. **头坏了整档就废**（不做部分头恢复：头是几百字节一次写完的）。`keyID` 不符 = "钥匙不对"，不是"格式不对"。
17. **单帧认证失败只丢这一帧**，其余照读；**帧头 CRC 失败**会做逐字节重同步扫描，找下一个 CRC 通过的 `LKFR`。
18. **任何长度字段在 CRC 通过之前不得用于 seek/分配**（还额外有 `maxPlaintextBytes = 4 MiB` 的硬上限：收件方公钥在 app 里，任何人都能造出语法合法的巨型帧）。
19. **`truncatedTailBytes` / `resyncs` / `authenticationFailures` 必须如实反映**，因为 CLI 会把它们打到 stderr，支持工程师据此判断"这份日志本身是否可信"。
20. **`mirrorToOSLog` 在 release 里必须失效，而且是编译期失效。** 镜像那一路把 `message` 和 `tag` 以 `privacy: .public` 写进 unified log——那是**明文用户文本进了系统级日志**，而这个模块存在的意义就是这段文本是加密的。"实践上只在 debug 用"曾经只是注释。现在的机制：`LogKit.shouldMirrorToOSLog(requested:compiledInDebug:)` 是整条规则，`install` 用 `LogKit.osLogMirroringCompiledIn`（`#if DEBUG` 的编译期常量，不是运行时判断）喂它。为什么不用运行时判断：`AppKitLogKit` 是零内部依赖的 Tier-0 模块，够不着 `AppKitCommon` 的 `BuildEnvironment`；而且这里要问的不是"app 现在可调试吗"，而是"这个二进制里到底有没有那条写系统日志的调用"——必须是**编译期**能答的问题。release 里把它设成 `true` 不报错，就是不生效。

## 最小用法（可直接复制）

```swift
import AppKitLogKit
import CryptoKit
import Foundation

func logPipeline() throws {
    // ① 用测试钥匙对（生产里换成 BuiltInRecipientKey 或你自己的公钥；私钥离线保存）
    let keys = LogKeyPair.generate()
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("appkit-logkit-demo", isDirectory: true)

    let logKit = LogKit()
    let config = LogKitConfig(
        minLevel: .debug,
        mirrorToOSLog: false,
        recipientPublicKeyBase64: keys.publicKeyBase64SPKI,
        recipientKeyID: keys.keyID,
        metadata: ["app": "com.example.app", "version": "1.2.3", "build": "45"]  // ⚠️ 明文，别放 PII
    )
    guard logKit.install(directory: directory, config: config) else { return }

    // ② 写 + 立即确认落盘（崩溃/退出路径才这么用；普通调用点用 await logKit.flush()）
    logKit.info("started", tag: "boot")
    logKit.warning("network flaky", tag: "net")
    logKit.fatal(tag: "crash", message: "uncaught", error: NSError(domain: "demo", code: 1))
    _ = logKit.flushBlocking(timeout: 1.0)

    // ③ 给分享面板 / 打 zip
    let archive = logKit.archiveURLs().first
    let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("logs.zip")
    if logKit.export(to: zipURL) { print("exported \(zipURL.path)") }

    // ④ 读回来（宿主侧自检；运维侧用 CLI）
    if let archive {
        let header = try LogArchiveReader.header(url: archive)   // 不需要私钥
        print("keyID=\(header.keyID) v\(header.formatVersion) meta=\(header.metadata)")
        let records = try LogArchiveReader.read(url: archive, privateKey: keys.privateKey)
        print(records.map { "\($0.level) \($0.tag): \($0.message)" })
        let scan = try LogArchiveReader.scan(url: archive, privateKey: keys.privateKey)
        print("frames=\(scan.frames) clean=\(!scan.hasDiagnostics) seq=\(scan.records.map(\.seq))")
    }
}
```

`LogKit.shared` 是"进程级一个实例"的便捷写法（demo 与很多宿主用它）；组合根里 `let logKit = LogKit()` 也一样——**但一个目录只能有一个实例**（见"常见坑"）。

运维/支持侧（离线解密 CLI，参数与退出码与 Android `tools/logkit-decrypt` 逐字相同）：

```bash
cd ios
swift run logkit-decrypt --private-key ~/.logkit-keys/recipient-private.pem --in ~/Downloads --verify-seq
swift run logkit-decrypt --private-key k.hex --in a.logkit --json > records.jsonl
# 退出码：0 正常 / 1 用法 / 2 密钥不匹配 / 3 格式版本不支持 / 4 --verify-seq 失败
```

CLI 读的就是 `LogArchiveReader.scan(url:privateKey:)`；私钥只从**文件**读（PKCS#8 PEM 或 64 位 hex 标量，也可用 `LOGKIT_PRIVATE_KEY_FILE`），拒绝 `--private-key-inline`（私钥不该进 shell history）。`--verify-seq` 断言 `seq` 严格递增无重复（**有缺口只 WARN**，因为队列溢出会留缺口）；`--strict` 让"头不可用"变成整轮失败。

## 常见坑 / 不要做

- **不要在 UI 线程调 `flushBlocking`。** 它存在的意义就是"马上就要崩/马上要退出"，平时用 `await flush()`。
- **不要在 writer 队列上调 `export(to:)` / `purge()`。** 这两个仍然 `writerQueue.sync`，在同一队列上调用就是死锁。（`stats()` 与 `flushBlocking()` **已经**认自己、原地执行——那两个在队列内调用是合法的，别把它们也加进禁止名单。）
- **不要给 `AppKitLogKit` 加内部依赖**（尤其别加 `AppKitCommon` 去用 `AppResult`）。图脚本会报 `illegal edge: AppKitLogKit → AppKitCommon`，理由写在 forbid 规则里：logkit 是零依赖管道，遥测桥住在组合根。
- **不要加 `shutdown()`**，也不要加会破坏"只增不改"的公开 API（给 `LogLevel` 加第六级、给 `LogFormatError` 加新 case 都会破坏消费方的穷尽 `switch`）。
- **不要"优化"成追加写已有文件**，也不要给 `ensureActiveFile` 的 `fileExists` 检查加缓存。见不变量 11。
- **不要在同一个目录上跑两个 `LogKit` 实例**（包括 `LogKit.shared` 与自建实例并存）。两者的记录序号各自从 0 开始 → 同一目录里两份档案的 `seq` 会重复、`logkit-decrypt --verify-seq` 直接报 FAILED（退出码 4）。一个进程一个目录一个实例。
- **不要把 `Fixtures/` 挪进 target 目录**，也不要为它改 `Package.swift`。
- **不要只改一侧的格式。** 改 `LogFormat`/`LogFrameCodec`/`LogRecordCodec`/`LogFileHeader` 之后必须同时重生成两份 fixture，并跑两侧测试（命令见不变量节）。
- **不要随便换 `BuiltInRecipientKey`。** 换了之后**旧私钥仍然能解旧档**——别把旧私钥丢了，否则历史日志永久不可读。新公钥必须自己生成（`swift tools/logkit-keygen.swift --out-dir ~/.logkit-keys`）并**只**提交公钥。
- **不要往 `metadata` 塞 PII / token。** 文件名和头都是明文。
- **不要在高频回调里打日志**（下载进度、每帧渲染）：几秒就能把 5 MB 预算刷掉，正好把想留住的崩溃现场挤出去。
- **不要指望队列被裁时有"合成 WARN 记录"。** iOS 只累加 `droppedRecords`（`stats()` / `droppedRecordCount()` 能看到），不写占位记录——CLI 注释里那句"says so in a synthetic WARN record"对 iOS **不成立**（见"已知缺口"）。

### 已知缺口（写在这里，别以为是实现）

- ⚠️ **尾部诊断比 Android 粗一档**：这里只有 `truncatedTailBytes`，没有 `incompleteFinalFrameBytes` / `damagedTailBytes` 的区分，也没有 `seq` 空洞（`seqGaps`）——见"与 Android 的差异"第 7 条。想让宿主能说"这份日志可能被裁剪过"而不是"有 N 字节没写完"，得把 Android 那三条诊断搬过来。
- ⚠️ **`mirrorToOSLog` 的 release 行为只在编译期可证**：`OSLogMirroringGateTests` 覆盖了规则本身（`shouldMirrorToOSLog(requested:compiledInDebug:)`）与编译期常量，但"release 二进制里真的没有那条调用"只有一次 `swift test -c release` 才能验证，本仓库的常规测试跑的是 debug。

- ⚠️ **`LogKitStats.nextSequence` 是下一个文件序号**（来自 `LogStore.nextSequence`），不是下一条记录的 `seq`；记录序号（`LogKit.nextSequence`）**没有**对外暴露，只能靠导出后 `logkit-decrypt --verify-seq` 间接验证。
- ⚠️ **`LogArchiveReader` 的类注释说"Still missing versus Android: a standalone decrypt CLI"**——已经过时：CLI 就在 `Sources/LogKitDecrypt`（ADR 0017 §8 记了这件事）。
- ⚠️ **`LogCrypto` 的注释把 fixture 路径写成 `logkit/ios/Tests/AppKitLogKitlogkit/fixtures/`**，实际是 `logkit/fixtures/`。
- ⚠️ **`LogKitDecrypt/main.swift` 的注释说队列溢出会写一条合成 WARN 记录**，iOS 并不写（只有计数）。
- `LogArchiveReader.Diagnostics` 是 `public` 但没有 public 入口返回它（`readDetailed` 是 `internal`）；工具侧走的是 `LogArchiveScan`。
- CLI 的 `--strict` 失败用的是**退出码 3**，而 usage 文本把 3 描述成"unsupported format version"——"头不可用"和"版本不支持"共用 3，只靠 stderr 文案区分。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'LogKitTests'"                     # 14 个：写读往返/密文落地/错钥匙/头分诊/并发保序/滚动淘汰/未装 no-op/级别过滤/fatal/截断/purge/export/未装 export/装不上
swift test   # 全量跑，按 suite 名 grep "Test Suite 'LogFormatGoldenVectorTests'"      #  9 个：钥匙自洽、读 Android 档逐字段、公开读者一致、截尾保帧、篡改帧跳过、错钥匙、iOS 档可复现、iOS 档读回、公开管线产出 LKF1
swift test   # 全量跑，按 suite 名 grep "Test Suite 'LogQueueAndConcurrencyTests'"     #  6 个：满队列丢最旧（含丢计数与 seq 缺口）、并发不交错+seq 唯一、多线程混调入口、多字节截断、截断边界精确、超长 tag
swift test   # 全量跑，按 suite 名 grep "Test Suite 'LogFlushSemanticsTests'"          #  7 个：flushBlocking 真落盘、超时丢零条、writer 队列上 stats 不死锁、writer 队列上 flushBlocking 返回 true、写失败即 flush 失败、async flush 与 blocking 一致、未装时每个入口都静默
swift test   # 全量跑，按 suite 名 grep "Test Suite 'LogStoreRotationTests'"           #  9 个：文件名从 0 起且字典序=写序、maxFileBytes 上限、maxFileCount 淘汰最旧、总预算上限、撞名换序号、滚动撞名、外来文件被拒、processTag 清洗、purge 清空并重启序号
swift test   # 全量跑，按 suite 名 grep "Test Suite 'LogCorruptionRecoveryTests'"      # 17 个：全字段往返、错钥匙 vs 空档、篡改 wrappedKey、坏头整档废、坏帧丢一保余、帧头坏重同步、垃圾段跳过、截尾保帧、边界切齐无损伤、荒谬长度不分配、荒谬 recordCount、越界记录、帧边界停、unsupported 头按名拒、无钥匙读 metadata、公开 scan 与内部诊断一致
swift test   # 全量跑，按 suite 名 grep "Test Suite 'LogExportTests'"                  #  6 个：zip 含全部档案 + 诚实 manifest、导出先封住活动文件、空目录与 Android 一致、不可写目标不留残留文件、重复导出覆盖、manifestExtra 追加位置
LOGKIT_GOLDEN_WRITE=1 swift test   # 全量跑，按 suite 名 grep "Test Suite 'LogFormatGoldenVectorTests'"   # 只在"有意改格式"时跑，会改写 ios-written-lkf1.logkit
```

成功判据：`Executed N tests, with 0 failures`（末一条命令会改写 fixture，跑完必须确认 `git diff` 只有那两个 `.logkit`）。

- 测试文件：`logkit/ios/Tests/AppKitLogKitTests/` 下 7 个（`LogKitTestSupport.swift` 提供 `LogKitTestCase` 基类：临时目录、每次生成新钥匙对、可注入 seams、内置不 shell-out 的 zip 读取器）；共享跨端夹具在 `logkit/fixtures/`（见 `../../logkit/fixtures/README.md`）。
- **没测到的**（改这些地方要自己补）：
  - 多 `processTag` 的淘汰例外（"不删每个 tag 的最新文件"）——只有 `processTag` 的**命名清洗**有测试，淘汰规则的这条豁免没有。
  - `maxFrameBytes` 切帧的边界（帧数断言只在 golden fixture 上间接体现）。
  - `LogCompression` 的"不可压缩输入不压缩"分支（deflate 反而变大时走 `flags = 0` 那条）。
  - `LogKeyPair.publicKey(fromBase64SPKI:)` 的失败路径（`invalidRecipientKey`）。
  - 两个 `LogKit` 实例指向同一目录时 `seq` 会重复（见"常见坑"）——这条是**设计约束，没有测试拦着**。
  - `LogKit.shared` 单例本身。

## 与 Android 的差异

按 `../../docs/ios-architecture.md` 差异清单（编号引用它）与 `logkit/android/README.md`：

1. **帧边界是"每个 drain 批次"，不是"每 200ms linger"**（`../../docs/ios-architecture.md` 差异 8）：iOS 没有常驻写线程，一次 drain 的批次就是一个（或按 `maxFrameBytes` 切开的几个）帧。磁盘格式不受影响（帧本来就允许任意 `recordCount`）。所以 **iOS 没有 `frameLingerMillis` 配置项**，`maxFrameBytes` 有。
2. **`processTag` 来源不同**（差异 9）：Android 取进程名（多进程宿主靠它互不覆盖），iOS 取 `ProcessInfo.processInfo.processName` 并做同样的清洗；格式里位置与规则一致，Android 读 iOS 的档案不需要特判。
3. **`metadata` 字节序不同**（差异 10）：Android 按插入序写 `k=v\n`，iOS 按 key 排序后写。解码与顺序无关，排序只为了让 golden vector 可复现。
4. **`export` 的 zip entry 压缩方法不同**（差异 11）：Android 是 deflate level 0，iOS 是 STORED。内容一致、字节不同；两个平台都不程序化解析这个 zip。
5. **配置项改名/缺失**：`mirrorToLogcat` → `mirrorToOSLog`；没有 `fatalFlushTimeoutMillis`（`fatal()` 里写死 0.5s）；没有 `frameLingerMillis`。
6. **`install` 的形状不同**：Android 是 `install(context, config)`（要能在 `attachBaseContext` 里调），iOS 是 `install(directory:config:)`（默认落在 caches）。iOS 没有 `Context`，也就不存在"早期安装时 `applicationContext` 还是 null"那个坑。
7. **尾部诊断粒度不同（Android 已经更细，iOS 还没跟上）。** Android `:logkit` 把 `truncatedTailBytes` 拆成两半——`incompleteFinalFrameBytes`（最后一帧没写完，进程被杀）与 `damagedTailBytes`（帧头 CRC 不过且重同步失败，形状上不可能是半截帧），并新增 `LogArchive.seqGaps` / `missingRecordCount`（按 `processTag` 分组算 `seq` 空洞）。iOS 这里仍是单个 `truncatedTailBytes`（`LogArchiveScan` / `LogArchiveReader.Diagnostics`），也就是说 iOS 侧"进程被杀"和"有人裁掉一截"仍然长得一样，也还看不到 `seq` 空洞。磁盘格式没变，只是诊断口径落后一档；两边对齐是待办（见"已知缺口"）。
8. **`mirrorToOSLog` 在 iOS 是编译期失效**（`#if DEBUG`）；Android 的对应物 `mirrorToLogcat` 只受运行时配置控制，没有"release 强制关闭"这一层。
7. **`e(tag, message, throwable)` → `fatal(tag:message:error:)`**：iOS 没有单独一个 "error with throwable" 方法，`fatal` 承担"写错误 + 立刻 flush"。`error(String)` 只有 message。
8. **`stats()` 的字段宽度不同**：iOS 的 `queuedRecords`/`droppedRecords`/`evictedFiles`/`persistenceHealthy`/`formatVersion` 是结构体字段，Android 是 `LogKitStats` 的属性；`nextSequence` 在 iOS 上指文件序号（见"已知缺口"）。
9. **读侧多了一层公开 API**：`LogArchiveReader`（`header`/`read`/`scan`）+ `DecodedLogRecord`/`LogArchiveScan`/`LogArchiveRecord`。Android 的解码器在 `tools/logkit-decrypt` 与 `format/` 里，不在库的公开面上——iOS 需要它是因为**同一条代码路径要同时喂宿主和 CLI**。
10. **HKDF 是 CryptoKit 给的**（`sharedSecret.hkdfDerivedSymmetricKey`），Android 是手写 RFC 5869。参数（salt/info/L）必须逐字节相同，靠 golden vector 锁住。
11. **`BuiltInRecipientKey` 只存公钥 base64（SPKI DER）**，没有 Android 侧那种"刻意签入 throwaway 私钥对"的 debug 便利（`logkit/android/keys/`）。代价是：默认配置的档案**没人**能解——包括你自己，所以开发期必须显式传自己的钥匙对（`LogKeyPair.generate()` 或 `logkit-keygen`）。
