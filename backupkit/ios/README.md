# AppKitBackupKit — 加密备份/恢复编排：快照 + 增量 entry + 独立媒体通道

> Android 对应：`:backupkit`｜依赖（机检）：无（零内部依赖）｜谁依赖它：包内无（宿主组合根 `../../docs/examples/ios/Composition.swift` 用 `LocalFileBackupStore` + `BackupOrchestrator`）

## 它做什么 / 不做什么

四个传输单元，两个方向：

| 单元 | 远端对象名 | 内容 | 谁写 |
|---|---|---|---|
| 快照 | `backup-<createdAtMillis:013d>.sbki` | 全部记录（只有 manifest，无媒体字节） | `writeSnapshot()` |
| 增量 entry | `entry-<percent-encoded recordId>.sbki` | 一条记录（manifest only） | `writeEntry(recordId:)` / `writeChangedEntries()` |
| 媒体 | `media-<percent-encoded name>.sbki` | 一个媒体对象的密文分块 | `BackupMediaChannel`（由上两者驱动） |
| 恢复 | — | 最新快照 + 全部 entry，逐个交给宿主 `accept()` | `restore()` |

外加：自描述加密容器（`BackupContainer`，magic `SBKI`）、纯增量的决策函数（`BackupIncrement.plan`）、多口令回退（`BackupPassphraseFallback`）、一个零依赖的本地目录后端（`LocalFileBackupStore`）。

**不做**：

- **不实现任何云盘。** `RemoteBackupStore` 只有 5 个方法（`list` / `uploadIfAbsent` / `upload` / `download` / `delete`）；Google Drive / Dropbox / S3 都要自己的 vendor target（`AppKitBackupDrive` **没有创建**，见 `../../docs/ios-architecture.md` "vendor 实现的唯一合法位置"）。iCloud Drive 理论上可以用 `FileManager` 的 ubiquitous container 实现，但也没有写。
- **不解析 `BackupRecord.body`。** 它是宿主的 JSON 字符串，SDK 只透传。
- **不做业务去重。** `accept(record:resolvedMedia:) -> Bool` 返回 `false` 就是"我不要这条"。
- **不管密钥从哪来。** `PassphraseProvider` 是唯一入口；模块不知道"账号""口令强度"。
- **不做删除传播。** 没有墓碑（见不变量 3）。
- **不做 UI/通知/前台服务/锁。** 定时、重试整轮、通知都是宿主的（Android 侧在 `JournalBackupService`，iOS 侧留给宿主）。
- **不与 Android `SBK1` 互通。** 见不变量 2 与差异 1。

## 公开 API 速查

### 数据结构与宿主接口

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `BackupRecord` | `struct`（`Codable`）：`id: String`、`createdAtMillis: Int64`、`modifiedAtMillis: Int64`、`body: String`、`mediaNames: [String]` | 一条业务记录 | `body` 对 SDK **完全不透明** |
| `RecordSummary` | `struct`：`id`、`createdAtMillis`、`modifiedAtMillis` | 增量比对用的轻量视图 | 不允许为了算指纹去 `loadRecord` |
| `ManifestHeader` | `struct`（`Codable`）：`manifestVersion`、`payloadSchema`、`payloadSchemaVersion`、`recordCount`、`createdAtMillis` | 交给 `onRestoreStart` | `payloadSchema` 是"这不是我的备份"的唯一判据 |
| `BackupDataSource` | `protocol`：`payloadSchema: String`、`payloadSchemaVersion: Int`、`listRecordSummaries() async throws -> [RecordSummary]`、`loadRecord(id:) async throws -> BackupRecord?`、`resolveLocalMedia(name:) async throws -> URL?` | 导出侧 | `resolveLocalMedia` 返回 `nil` 表示"找不到"，**记录照样备份** |
| `BackupRestoreTarget` | `protocol`：`mediaDirectory() -> URL`、`onRestoreStart(header:) async`（默认空实现）、`accept(record:resolvedMedia:) async throws -> Bool`、`onRestoreFinish(restoredCount:) async`（默认空实现） | 恢复侧 | **没有事务**：`accept` 抛错不回滚已接受的记录 |
| `BackupLogger` | `protocol { info(_:); warn(_:error:) }`；`NoBackupLogger.shared`；`RecordingBackupLogger`（`var recorded: [String]`） | 日志接缝 | 模块内**不**调 `os.Logger`/`print` |
| `PassphraseProvider` | `protocol { func passphrase() async throws -> Data }`；`StaticPassphraseProvider(Data)` / `StaticPassphraseProvider(String)` | 口令来源 | 全链路唯一装密钥的地方 |
| `PasswordPassphraseDerivation` | `struct`，`init(iterations: Int = 120_000)`，`func derive(password: String, salt: Data) -> Data` | 口令 → 口令字节 | ⚠️ 注释说 PBKDF2，实现是**迭代 SHA-256**，见"已知缺口" |
| `LogHash` | `enum { static func sha256(_ data: Data) -> Data }` | 不泄漏 CryptoKit 类型的 SHA-256 | 无 CryptoKit 时退化成 FNV-1a（非密码学，仅让模块编得过） |
| `TransferPhase` | `enum: String { uploading, downloading, compressing }` | 进度阶段 | — |
| `BackupProgress` | `struct { phase; completed; total }`，`var fraction: Double?` | 进度 | 单位是**文件数**，不是字节 |
| `ProgressListener` | `protocol { func onProgress(_ progress: BackupProgress) }`；`ClosureProgressListener(_:)` | 进度接缝 | 同步回调，别在里面做 IO |

### 容器

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `BackupContainer` | `static let magic = Array("SBKI".utf8)`、`static let formatVersion = 2`、`static let readableFormatVersions = 1...2`、`static let payloadManifestVersion = 1` | 格式身份 | 与 Android `SBK1` **不同**，混喂立刻 `.badMagic`；`formatVersion` 只描述信封，`manifestVersion`（载荷 JSON 形状）与它解耦 |
| `BackupContainer.seal` | `static func seal(header: ManifestHeader, records: [BackupRecord], passphrase: Data) throws -> Data` | 序列化 + 加密，**总是写 v2** | v2 布局：`magic(4) ‖ version=2(1) ‖ salt(16) ‖ iterations(4, BE) ‖ nonce(12) ‖ ciphertext ‖ tag(16)`；key = `HKDF-SHA256(PBKDF2-HMAC-SHA256(passphrase, salt, 210_000), salt, info:"…/sbki/v2", 32)` |
| `BackupContainer.unseal` | `static func unseal(_ data: Data, passphrase: Data) throws -> (header: ManifestHeader, records: [BackupRecord])` | 校验 + 解密，**v1 与 v2 都能开** | v1 布局：`magic(4) ‖ version=1(1) ‖ salt(16) ‖ nonce(12) ‖ ciphertext ‖ tag(16)`，key 只有 HKDF（无拉伸）。GCM 失败一律报 `.wrongPassphrase`（**错口令与损坏不可区分**） |
| `BackupKeyDerivation` | `enum`，`static func pbkdf2HMACSHA256(password:salt:iterations:keyByteCount:) -> Data?` | 真正的 PBKDF2-HMAC-SHA256（RFC 8018） | 用 RFC 7914 测试向量钉住；CryptoKit 不可用时返回 `nil`，调用方必须拒绝而不是退化 |
| `BackupFormatError` | `enum { badMagic; unsupportedVersion(Int); wrongPassphrase; corruptPayload; invalidKDFIterations(Int) }` | 容器错误 | 只有 `.wrongPassphrase` 会让多口令回退继续；`invalidKDFIterations` **在跑 KDF 之前**抛出 |

### 远端存储

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `RemoteObject` | `struct { name: String; sizeBytes: Int; createdAtMillis: Int64? }` | `list()` 的一行 | `sizeBytes == 0` 视为"不存在" |
| `RemoteBackupStore` | `protocol { list() async throws -> [RemoteObject]; uploadIfAbsent(name:data:contentType:) async throws; upload(name:data:contentType:) async throws; download(name:) async throws -> Data; delete(name:) async throws }` | 新后端要满足的全部契约 | `uploadIfAbsent` 是"重试幂等"的前提 |
| `LocalFileBackupStore` | `init(directory: URL, fileManager: FileManager = .default)` | 内置目录后端（= Android 的 `SafBackupStore`） | 写入是 `.atomic`：半截文件不会"存在"从而被 `uploadIfAbsent` 永远跳过；四个方法都先把名字过 `BackupNamePolicy.resolveWithin(directory:name:)`，非法名字抛 `BackupNameError.rejected` |
| `BackupNamePolicy` | `enum`：`maximumSegmentBytes`、`rejectionReason(for:)`、`isValid(_:)`、`resolveWithin(_:_:)`；`BackupNameError.rejected(name:reason:)` | 名字 → 路径的唯一校验点 | 规则**与 `AppKitFiles/KeyPolicy` 同一套**（`..`/绝对路径/反斜杠/控制字符/空段/超长段），外加盘符前缀；解析父目录后还要求落在目标目录内，所以符号链接子目录也逃不出去。**两份规则必须同步，别让它们漂移**（本模块零内部依赖，不 import `AppKitFiles`） |

### 增量

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `EntryFingerprint` | `struct`（`Codable`）：`key`、`sizeBytes`、`modifiedAtMillis`、`contentHash: String?`；`static func record(_ summary:)`；`static func media(name:fileURL:includeContentHash:fileManager:) -> EntryFingerprint?`；`func matches(_ other:) -> Bool` | 一份内容的廉价身份 | 记录退化成 `modifiedAtMillis`（不读 body）；媒体 = `size + mtime`，可选 SHA-256；`contentHash` **只在两侧都有时**才算数 |
| `BackupFingerprintStore` | `protocol { fingerprints() throws -> [String: EntryFingerprint]; setFingerprint(_:forKey:) throws }`；`InMemoryBackupFingerprintStore` | "已上传过什么"的索引 | 默认**内存**版 = Android 行为（远端有没有才是判据） |
| `BackupEntryLibrary` | `namePrefix = "entry-"`、`nameSuffix = ".sbki"`、`objectName(forRecordId:)`、`recordId(fromObjectName:)`、`isEntryName(_:)` | entry 对象名编解码 | 记录 id 里 `[A-Za-z0-9._-]` 之外的字节全部 percent-encode，防止宿主 id 逃出目录 |
| `BackupEntryPlan` | `struct { toUpload; unchanged; orphanEntryKeys; prunableEntryKeys; coveredBySnapshot }` + `var entriesToWrite` | 一次增量运行的决策 | `entriesToWrite = toUpload - coveredBySnapshot` |
| `BackupIncrement.plan` | `static func plan(local: [RecordSummary], uploaded: [String: EntryFingerprint] = [:], remoteEntryKeys: [String] = [], snapshotTimeMillis: Int64? = nil) -> BackupEntryPlan` | 纯函数决策 | `remoteEntryKeys` 是**解码后的记录 id**，不是对象名 |

### 多口令回退

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `BackupPassphraseFallback` | `static let defaultMaxAttempts = 4`；`shouldTryNextCandidate(after error: any Error) -> Bool`；`orderedCandidates(primary:history:maxAttempts:) -> [any PassphraseProvider]`；`unseal(_:candidates:maxAttempts:open:) async throws -> PassphraseFallbackOutcome`（另有一个直接用 `BackupContainer.unseal` 的重载） | "先试现在的口令，再试以前用过的" | 只对 `.wrongPassphrase` 继续；上限 4（`<= 0` = 不设上限，但列表本身有界） |
| `PassphraseFallbackOutcome` | `struct { header; records; attempts; succeededAtIndex }` | 用了第几个候选 | `succeededAtIndex` 是 0 基 |
| `BackupPassphraseError` | `enum { noCandidates }` | 空候选列表 | 空列表**不是**"口令错" |

### 媒体通道

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `BackupMediaLibrary` | `namePrefix = "media-"`、`nameSuffix = ".sbki"`、`objectName(for:)`、`logicalName(fromObjectName:)`、`isMediaName(_:)` | 媒体对象名 | 与 entry 同一种编码 |
| `BackupMediaPlanner.plan` | `static func plan(name:totalBytes:chunkSize:uploadedBytes:) -> MediaUploadPlan` | 纯分块算术 | 续传点**向下对齐**到块边界（半截块只能整块重发） |
| `BackupMediaPlanner.needsUpload` | `static func needsUpload(fingerprint:recorded:remoteSize:) -> Bool` | 要不要传 | 远端大小为 `nil`/`0` → 传；大小不同 → 传；大小相同但没指纹 → **不传**（present 胜出）；有指纹且不同 → 传 |
| `MediaUploadPlan` / `MediaChunk` | `struct`：`totalBytes`/`chunkSize`/`resumeOffset`/`chunks`；`index`/`offset`/`length`/`range` | 分块计划 | AAD 绑的是 `offset`，不是 `index`（换块大小也能验证） |
| `BackupMediaBytesSealer` | `protocol { sealChunk(_:name:offset:isLast:) throws -> Data; openChunk(_:name:offset:isLast:) throws -> Data }` | 媒体字节加密 | **`name`/`offset`/`isLast` 必须进 AAD**，否则可以跨对象换块或截断成前缀 |
| `PassthroughMediaBytesSealer` | `init()` | 不加密（**只**在传输本身已加密时用） | 配普通云目录 = 用户照片明文上云 |
| `BackupMediaTransport` | `protocol { listMedia(); uploadedBytes(name:); putChunk(name:offset:data:); finishUpload(name:totalBytes:); readChunk(name:offset:length:) }` | 字节怎么进云 | `putChunk` 覆盖已写区间必须是"幂等成功"（重试依赖它） |
| `MediaUploadRequest` / `MediaUploadOutcome` | `struct { name; fileURL; fingerprint }` / `struct { uploaded; skipped; bytesSent }` | 一次媒体上传的输入输出 | — |
| `BackupMediaChannel` | `init(transport:sealer:fingerprints:logger:chunkSize:maxAttemptsPerChunk:backoff:)`；`ensureUploaded(_:onProgress:)`；`download(name:to:)`；`existingObjectNames()`；`static exponentialBackoff(attempt:)` | 分块上传/下载 | 块失败**重试而不是重来**；重试用尽就抛（调用方不得写快照） |
| `RemoteBackupStoreMediaTransport` | `init(store:workDirectory:fileManager:)` | 用 whole-object store 当媒体后端 | 续传粒度是**整对象**（先 spool 再 `uploadIfAbsent`） |

### 编排

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `BackupOrchestrator` | `init(store:dataSource:restoreTarget:passphraseProvider:logger:unsealPassphraseProviders:mediaTransport:mediaSealer:fingerprintStore:maxPassphraseAttempts:mediaChunkSize:maxMediaAttemptsPerChunk:mediaBackoff:fileManager:now:)` | 编排层 | 除前四个外都有默认值；`now` 注入让快照名与 prune 截止点可测 |
| `writeSnapshot` | `@discardableResult func writeSnapshot(listener: (any ProgressListener)? = nil) async throws -> String` | 写全量快照 + 剪掉它覆盖的 entry | 返回远端对象名 |
| `writeEntry` | `@discardableResult func writeEntry(recordId: String, listener: …) async throws -> Bool` | 单条增量 | 记录已不存在 → `false`，什么都不传 |
| `writeChangedEntries` | `@discardableResult func writeChangedEntries(listener: …) async throws -> Int` | 批量增量 | 跳过"最新快照已覆盖"的记录；返回写了几个 |
| `restore` | `@discardableResult func restore(listener: …) async throws -> Int` | 最新快照 + 全部 entry | `payloadSchema` 不符**直接失败**；返回宿主接受了多少条 |
| `latestSnapshotName` | `func latestSnapshotName() async throws -> String?` | 最新快照名 | 靠零填充的文件名字典序，不信任远端排序 |
| `BackupOrchestratorError` | `enum { snapshotVerificationFailed(name:sizeBytes:) }` | 上传后没在列表里看到 | — |

## 不变量（改代码前必读）

1. **`body` 对 SDK 完全不透明。** 模块只做 `Codable` 透传，不解析、不校验、不索引。任何"顺手解析一下按内容算指纹"的想法都会把宿主的 schema 冻进 SDK。
2. **容器 magic 是 `SBKI`，与 Android `SBK1` 不兼容——这是刻意的。** 两个不同的 magic 让跨平台误用**大声失败**（`.badMagic`），而不是解出垃圾。对齐成本 > 900 行（AES-CTR 要 `CommonCrypto`），落地顺序写在 `../../docs/ios-architecture.md` 待办 1；**别把 magic 改成 `SBK1` 假装兼容**。
3. **没有墓碑、删除不传播、孤儿 entry 永不 prune。** `prunableEntryKeys` 只包含"本地还有这条记录 **且** 快照时间 ≥ 它的 `modifiedAtMillis`"的远端 entry；本地已删除的记录对应的 entry 永远保留（`orphanEntryKeys`）——那可能是这条记录唯一存活的副本。恢复时它会被重新写回宿主（`restore` 是"向备份收敛"，从不删除本地多出来的东西）。要删除传播得宿主自己在 `accept` 里拒绝，**不要**发明第二套格式。
4. **`payloadSchema` 不匹配必须直接失败。** 恢复时 `outcome.header.payloadSchema != dataSource.payloadSchema` → 抛错。把别人的备份写进宿主库是不可逆的脏数据。（⚠️ 抛的是 `BackupFormatError.corruptPayload`，语义上应该是"schema 不符"，见"已知缺口"。）
5. **`accept()` 抛异常不回滚已接受的记录。** 靠幂等收敛，不靠事务（`BackupRestoreTarget` 的注释写死了这条）。宿主需要更强保证就自己在 `accept` 里做。
6. **记录的指纹退化成 `modifiedAtMillis`**（`EntryFingerprint.record`：`sizeBytes = 0`、`contentHash = nil`）。**不要**为了"更准"去 `loadRecord` 读 body 再 hash——那会让 `listRecordSummaries()` 这个廉价视图彻底失去意义。
7. **`contentHash` 只在两侧都有时才算数。** 一边有一边没有时退回 `size + mtime`。否则"一侧碰巧带了 hash"会被判成"变了"，导致未变的媒体被永久重传。
8. **没有指纹就当"变了"（保守）。** `plan` 里 `recorded.map { !matches } ?? true`：只要这个记录没有记住的指纹，即使远端已经有 entry 也要重写。默认 `InMemoryBackupFingerprintStore` 一重启就空，所以正常表现就是"每次启动第一次增量会重写全部 entry"——这是安全问题上的正确默认。想要"跳过远端已有的"必须宿主提供**持久化**的指纹存储。
9. **`remoteEntryKeys` 必须是解码后的记录 id**（`BackupEntryLibrary.recordId(fromObjectName:)` 的返回值），**不是**对象名。传对象名会**静默退化**成"远端什么都没有、每条都算孤儿"——不报错、只是行为错。`BackupIncrement.plan` 的注释和 demo（`Demo/Sources/SanatoDemo/CapabilitiesDemo.swift`）都特意写了这一点（这是跑 demo 抓出来的真坑，ADR 0017 记了）。
10. **顺序：媒体先传、再写快照、再读回校验、最后才 prune。** ①`ensureMediaUploaded` 必须在 `seal` 之前；②上传后必须 `store.list()` 里看到该对象且 `sizeBytes > 0`（"`upload()` 没抛"不是证据）；③只剪本次快照可证明覆盖的 entry；④新媒体单元就位之前不删旧的。改这个顺序会让"某条记录的唯一副本"出现真空窗。
11. **媒体字节永不进 manifest。** `BackupRecord.mediaNames` 只放名字；字节走分块通道。恢复时媒体名解析不到只记 warn，**不能**让整条记录恢复失败。
12. **没有 sealer 时媒体通道直接关闭。** `mediaTransport != nil && mediaSealer == nil` → `mediaChannel = nil`（构造期就决定，不是每传一个文件才炸）。此时只记媒体名、不传字节：宁可少传，也不能把用户照片明文写进云。
13. **分块续传点向下对齐到块边界。** 半截块无法验证，只能整块重发（`BackupMediaPlanner.plan` 的 `alignedStart`）。改成"从 uploadedBytes 精确继续"会让 AAD 的 `offset` 对不上。
14. **口令回退只对 `.wrongPassphrase` 继续。** `badMagic`/`unsupportedVersion`/`corruptPayload`/其它错误**立刻中止**——结构坏掉的容器去烧 4 次 KDF 只会把"文件损坏"误报成"口令错"。上限 4 是防 KDF 打爆（SBKI 用 GCM，损坏与错口令在字节上不可区分，所以损坏档确实会消耗候选）。
15. **候选顺序确定**：`primary` 第一，`history` 按给定序，**按对象身份去重**（`===`），截断到 `maxAttempts`。不排序、不按集合遍历——同一份输入必须每次试同样的顺序，否则用户的"口令历史"变成抽奖。
16. **任何"名字→路径"的转换都必须过 `BackupNamePolicy`。** 媒体名来自**解密后的容器内容**（`BackupRecord.mediaNames`），是数据不是路径；`LocalFileBackupStore` 的名字来自调用方。`resolveWithin` 先按规则校验、再解析父目录（跟随符号链接）要求落在目标目录内——只做字符串检查挡不住 `media/evil -> /elsewhere`。不合规的媒体名**丢弃并 warn**，记录正文照常恢复（媒体缺一个不能让整条记录失败）。
17. **口令必须先拉伸再加盐扩展。** v2 = `PBKDF2-HMAC-SHA256(≥210_000)` → `HKDF`（只做 expand + 域分隔）。**不要把 HKDF 当成口令拉伸**：它是两个 HMAC 的确定性函数，对离线字典攻击的成本和一次 SHA-256 同数量级（这正是 v1 的问题，也是 v2 存在的原因）。头部的 `iterations` 是**未认证**的（在 MAC 之前被用到），所以读侧只接受 `100_000...1_000_000`，越界直接 `.invalidKDFIterations`，一个字节都不派生。
18. **对象名必须编码，不能直接拼宿主 id。** `LocalFileBackupStore` 用 `appendingPathComponent` 解析名字，一个含 `/` 或 `..` 的记录 id 就能写到目录外。`BackupNameCodec` 只放行 `[A-Za-z0-9._-]`。

## 最小用法（可直接复制）

先给两个最小宿主实现（真实项目里换成自己的库；`accept` 是宿主唯一写数据的地方）：

```swift
import AppKitBackupKit
import Foundation

final class HostDataSource: BackupDataSource {
    var payloadSchema: String { "com.example.app.journal" }
    var payloadSchemaVersion: Int { 1 }
    func listRecordSummaries() async throws -> [RecordSummary] { [] }        // ← 你自己的库
    func loadRecord(id: String) async throws -> BackupRecord? { nil }
    func resolveLocalMedia(name: String) async throws -> URL? { nil }
}

final class HostRestoreTarget: BackupRestoreTarget {
    let directory: URL
    init(directory: URL) { self.directory = directory }
    func mediaDirectory() -> URL { directory }
    func accept(record: BackupRecord, resolvedMedia: [String: URL]) async throws -> Bool {
        true    // 去重/旧版本覆盖规则全在这里；返回 false 就是"不要这条"
    }
}
```

再接线（组合根里的写法，见 `../../docs/examples/ios/Composition.swift`）：

```swift
func runBackup() async throws {
    let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let orchestrator = BackupOrchestrator(
        // 真正的云盘换成一个 RemoteBackupStore 实现；本地目录是内置的零依赖后端
        store: LocalFileBackupStore(directory: documents.appendingPathComponent("backups", isDirectory: true)),
        dataSource: HostDataSource(),
        restoreTarget: HostRestoreTarget(directory: documents.appendingPathComponent("restored", isDirectory: true)),
        passphraseProvider: StaticPassphraseProvider("user-chosen-passphrase"),
        logger: RecordingBackupLogger()
    )

    let snapshotName = try await orchestrator.writeSnapshot()   // "backup-0001700000000000.sbki"
    let entries = try await orchestrator.writeChangedEntries()   // 只有变化过、且快照没覆盖的记录
    let restored = try await orchestrator.restore()              // 最新快照 + 全部 entry
    print("\(snapshotName) entries=\(entries) restored=\(restored)")
}
```

纯决策（demo 的"Runs"页就是这段，完全不碰 IO）：

```swift
let local = [
    RecordSummary(id: "a", createdAtMillis: 1_000, modifiedAtMillis: 1_000),
    RecordSummary(id: "b", createdAtMillis: 500, modifiedAtMillis: 2_000),
    RecordSummary(id: "c", createdAtMillis: 600, modifiedAtMillis: 3_000),
]
// ⚠️ 传的是**解码后的记录 id**，不是对象名
let remoteIds = ["a"]
let plan = BackupIncrement.plan(
    local: local,
    uploaded: ["a": EntryFingerprint.record(local[0])],
    remoteEntryKeys: remoteIds + ["ghost"],        // "ghost" 本地没有 → 孤儿，永不 prune
    snapshotTimeMillis: 2_500                       // 2.5s 的快照覆盖了 a、b
)
precondition(plan.unchanged.map(\.id) == ["a"])
precondition(plan.entriesToWrite.map(\.id) == ["c"])
precondition(plan.prunableEntryKeys == ["a"])
precondition(plan.orphanEntryKeys == ["ghost"])
```

### 容器版本兼容矩阵

| 写入方 | 版本字节 | 读方 | 结果 |
|---|---|---|---|
| v1（已发布的旧代码） | 1 | v2 `unseal` | ✅ 能开（走 `deriveKeyV1`，HKDF 无拉伸） |
| v1 | 1 | v1-only 解析器 | ✅ 能开 |
| v2（现在 `seal` 写的） | 2 | v2 `unseal` | ✅ 能开（PBKDF2 → HKDF） |
| v2 | 2 | **v1-only 解析器** | ❌ `.unsupportedVersion(2)`——这正是版本号必须 bump 的证据，`BackupContainerV2Tests.testAV1OnlyParserRejectsAV2Container` 用一个测试内复刻的 v1 解析器钉住它 |
| 未知版本（0/3/…） | 其它 | v2 `unseal` | ❌ `.unsupportedVersion(found)`，`.badMagic` 之外唯一会中止多口令回退的结构性错误 |

**老容器一定还能打开**（v1 只读路径被 `testV1ContainerStillOpens` / `testV1WrongPassphraseIsStillJustAWrongPassphrase` 覆盖），**新写的必须是 v2**（`testSealedContainerIsVersion2AndCarriesItsIterationCount` 断言版本字节与落盘的迭代数）。v1 的派生实现保留在 `BackupContainer.deriveKeyV1`，**不要去"顺手加固"它**——改了就读不出用户云盘里的存量容器。

## 常见坑 / 不要做

- **不要把 `remoteEntryKeys` 传给对象名。** 见不变量 9：静默退化，最难查的一类 bug。
- **不要在没有 sealer 的情况下传 `mediaTransport` 并期待媒体会被传上去。** 通道是**关着的**，只有一条 warn 日志。要跑通媒体上传，得宿主自己实现 `BackupMediaBytesSealer`（模块还没有容器级的 opaque-blob API，见 `../../docs/ios-architecture.md` 待办 2）。
- **不要把 `PassthroughMediaBytesSealer` 配普通云目录。** 那是把照片明文上传。
- **不要给"删除"加墓碑。** 照 Android：没有墓碑、不传播删除、孤儿 entry 永不 prune。要传播就宿主在 `accept` 里拒绝。
- **不要为了省一次 `list()` 把 `writeSnapshot` 的"读回校验"删掉。** "`upload()` 没抛"不是"对象存在"的证据（远端最终一致、配额、权限都可能吃掉一次上传）。
- **不要让 `accept()` 变成"先全写完再校验"。** 它没有事务；要么单条幂等，要么宿主自己包一层。
- **不要在 `EntryFingerprint.media(includeContentHash: true)` 上跑大文件。** 它 `Data(contentsOf:)` 整文件读进内存（`size + mtime` 那条路径才是默认）。
- **不要指望 `restore()` 很便宜。** 它会把远端所有 entry 逐个下载 + 解密（每条一次 GCM + 一次 KDF 候选尝试），快照也在里面。记录多了以后"恢复一次"就是 N 次网络往返——想优化要在协议层做（比如加一个"只恢复某条"的入口），不要偷偷跳过 entry。
- **`LocalFileBackupStore.uploadIfAbsent` 遇到同名文件直接返回。** 一个被外部工具改坏的同名文件会永远挡住后续上传；排查时先看目录里是不是已经有那个名字。
- **不要把 `PasswordPassphraseDerivation` 当成 PBKDF2 去对齐字节**（见"已知缺口"）。

### 已知缺口（写在这里，别以为是实现）

- ⚠️ **容器已经有真正的 PBKDF2 了（`BackupKeyDerivation`，v2 用），但 `PasswordPassphraseDerivation` 仍然是那条迭代 SHA-256 链**：它是**容器之前**的宿主侧 KDF（password → passphrase bytes），换实现会改变所有存量容器当初加密时用的口令字节，所以本轮只把容器侧拉伸补齐，宿主侧留给一次带迁移的改动。
- ⚠️ **`PasswordPassphraseDerivation` 的注释说 "Uses PBKDF2 from CommonCrypto-free SHA-256 iterations"，实现是 `derived = sha256(password ‖ salt)` 再重复 `sha256(derived)` N 次**——没有 HMAC、没有 PBKDF2 的结构、也没有每轮重新混入 salt。它是一条迭代哈希链，强度大致可比（慢哈希），但**不是 PBKDF2**，产出的字节与 Android 的 PBKDF2 完全不同。要和 Android 互通必须先改这里，而不是改注释。
- ⚠️ **媒体恢复路径要求 sealer 是"长度保持"的。** `BackupMediaChannel.download(name:to:)` 用 `uploadedBytes`（= **密文**字节数）和 `chunkSize` 切块，再把切出来的块连同 `offset`/`isLast` 交给 `openChunk`；而 `sealChunk` 当初是按**明文** offset 和块长加密的。一个会加 tag/变长的真实 AEAD sealer 在这里 `offset`/`isLast` 都对不上（AAD 校验失败）。测试用的是长度保持的 `ReversingMediaBytesSealer`，所以绿。**真正的 AEAD 媒体加密需要给容器加 opaque-blob（`sealBlob/openBlob`，按自己的帧自行解析）**，这正是 `../../docs/ios-architecture.md` 待办 2 的内容。
- ⚠️ **`payloadSchema` 不符抛的是 `BackupFormatError.corruptPayload`**（Android 有独立的 `SchemaMismatch(expected, found)`）。宿主无法从错误类型区分"别人的备份"和"文件损坏"。
- `BackupOrchestrator` 的类注释表格把 entry 名写成 `entry-<recordId>.sbki`，实际是 percent-encoded 的 id（`BackupEntryLibrary` 的注释才是准的）。
- ⚠️ **两处"Four methods"的注释已经过时**：`RemoteBackupStore` 的注释写"Four methods, deliberately"，实际是 5 个（`list`/`uploadIfAbsent`/`upload`/`download`/`delete`）；`BackupMediaTransport` 的注释同样写"Four methods"，实际也是 5 个（`listMedia`/`uploadedBytes`/`putChunk`/`finishUpload`/`readChunk`）。新增后端时按**协议声明**数，不要按注释。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'BackupIncrementTests'"              # 12 个：指纹退化、hash 优先、单侧 hash、key 不符、plan 各分支、entry 名往返
swift test   # 全量跑，按 suite 名 grep "Test Suite 'BackupPassphraseFallbackTests'"     # 10 个：只对 wrongPassphrase 继续、顺序/去重/截断、损坏即中止、上限
swift test   # 全量跑，按 suite 名 grep "Test Suite 'BackupMediaTests'"                  # 13 个：分块、续传对齐、上传决策矩阵、重试不重来、耗尽即抛、下载重组、名字编解码
swift test   # 全量跑，按 suite 名 grep "Test Suite 'BackupContainerTests'"              # 4 个：往返、错口令、外来 magic、密文不含明文
swift test   # 全量跑，按 suite 名 grep "Test Suite 'LocalFileBackupStoreTests'"         # 2 个：CRUD、uploadIfAbsent 不覆盖
swift test   # 全量跑，按 suite 名 grep "Test Suite 'BackupOrchestratorTests'"           # 3 个：备份→恢复往返、schema 不符、空远端恢复 0 条
swift test   # 全量跑，按 suite 名 grep "Test Suite 'BackupOrchestratorIncrementTests'"  # 11 个：快照∪entry、跳过已消失记录、prune 保孤儿、只重写变化、口令回退、媒体走独立通道、失败中止快照、恢复拉媒体、不删本地多余记录
swift test   # 全量跑，按 suite 名 grep "Test Suite 'BackupContainerV2Tests'"          # 10 个：新写必是 v2 且带迭代数、v2 往返、v1 能读、v1-only 解析器拒绝 v2、PBKDF2 的 RFC 7914 向量、迭代数越界在读侧/写侧都被拒
swift test   # 全量跑，按 suite 名 grep "Test Suite 'BackupNamePolicyTests'"           # 5 个：越界/绝对/盘符/控制字符被拒、正常名字（含 CJK）放行、符号链接子目录逃不出去、store 的 upload/download/delete 拒绝越界名、恢复丢弃不安全媒体名但保留记录且 warn
```

成功判据：`Executed N tests, with 0 failures`。

- 测试文件：`backupkit/ios/Tests/AppKitBackupKitTests/` 下 7 个（`BackupKitTests` 里含三个类；新增 `BackupContainerV2Tests`、`BackupNamePolicyTests`）。全部用 `InMemoryRemoteStore` / `FakeMediaTransport` / `StubDataSource` / `CollectingRestoreTarget`，**不碰真网络、不碰系统钥匙串**，临时目录在 `tearDown` 删掉。
- **没测到的**（改这些地方要补）：
  - `PasswordPassphraseDerivation`（**零用例**，且注释与实现不符，见上）。
  - `RemoteBackupStoreMediaTransport` 整个类（spool 续传、`finishUpload` 的大小校验、`readChunk` 的下载缓存）。
  - `snapshotVerificationFailed`：上传成功但列表里看不到 → 抛错这条分支。
  - "配了 `mediaTransport` 但没配 `mediaSealer` → 通道关闭"这条构造期行为。
  - 真实的变长 AEAD sealer（现在只有长度保持的 `ReversingMediaBytesSealer`，所以上面那条缺口不会被测试抓到）。
  - `BackupContainer` 与 Android `SBK1` 的互操作（**没有 fixture**，与 logkit 不同：logkit 有双向 golden vector）。
  - `BackupContainer` 没有 golden vector 文件：v2 的字节布局只用"自己 seal → 自己 unseal"和"v1 fixture 能被读"两侧钉住，没有一个写死在测试里的 v2 容器字节串。要做跨版本回归得加 fixture（像 logkit 的 `logkit/fixtures/`）。

## 与 Android 的差异

1. **容器格式不互通**（`SBKI` vs `SBK1`）：KDF、载荷编码、流式方案全不同。移植量 > 900 行，落地顺序见 `../../docs/ios-architecture.md` 待办 1 与 ADR 0017 §8。**媒体上传依赖它**（待办 2）。**但"拉伸"这一维度现在对齐了**：两侧都是 PBKDF2-HMAC-SHA256（Android `DEFAULT_PBKDF2_ITERATIONS = 120_000`，iOS `defaultPBKDF2Iterations = 210_000`），差异只剩迭代数与 `info` 标签。
2. **没有 legacy 解码器。** Android 有 `LegacySdbCodec`（SDB1/SDB2/裸 zip 只读）；iOS 不认识任何旧格式（`.badMagic`）。
3. **没有 `writeArchiveBundle`、没有 `snapshotRetention`/`bundleRetention` 清理策略**：iOS 的远端清理目前只有"剪掉快照覆盖的 entry"这一条，快照本身不设保留上限（远端会一直增加）。宿主自己要清就调 `store.delete(name:)`。
4. **没有 `backupEntryDelta` 的返回"处理条数"语义**：`writeEntry` 返回 `Bool`（记录还在不在），`writeChangedEntries` 返回写入条数。
5. **`RemoteBackupStore` 是扁平命名空间**（`list()` 不带 folder），Android 有 `FOLDER_MEDIA`/`FOLDER_SNAPSHOTS`/`FOLDER_ENTRIES`/`FOLDER_BUNDLES` 四个约定目录 → iOS 用**名字前缀**（`media-`/`backup-`/`entry-`）代替目录。
6. **后缀是 `.sbki` 而不是 `.sdb`**：Android 的清理逻辑按 `.sdb` 过滤，所以两边的远端目录**不能混用**（换了 magic 也一样打不开）。
7. **`BackupRecord` / `RecordSummary` / `ManifestHeader` 是 `struct`**（`Codable`），Android 刻意用普通 `class`。理由写在 `BackupRecord` 的注释里：要避免的是把 `copy()`/`componentN()` 冻进 ABI，Swift 的 memberwise init + `Codable` 是可增的。
8. **构造参数形状不同**：Android 是 `BackupOrchestrator(store, dataSource, restoreTarget, sealPassphrase, unsealPassphrases, workDir, codec, logger, sealedSuffix, ioDispatcher)`；iOS 是 `passphraseProvider` + `unsealPassphraseProviders`（多一层 `maxPassphraseAttempts`，默认同为 4）+ `fingerprintStore` + `now`。`maxMediaUploadRetry`（Android，默认 3）对应 `maxMediaAttemptsPerChunk`（iOS，默认 3）。
9. **`BackupFingerprintStore` 是 iOS 侧新增的接缝**，默认内存实现 = Android 行为（"远端有没有"是唯一判据，进程重启就忘）。它是 additive 的：不传就和 Android 一样。
10. **`RemoteBackupStore` 的 `upload(name:data:)` 收 `Data` 而不是 `File`**：一个后端要么在内存里拼整个容器（快照本来就整块 seal 进内存），要么自己 spool——`RemoteBackupStoreMediaTransport` 就是后者的示例。
