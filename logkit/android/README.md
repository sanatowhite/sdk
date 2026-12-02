# :logkit

## 这是什么 / 不是什么

一个轻量级 Android 日志 SDK:分级(V/D/I/W/E)、多线程写入不阻塞调用方、并发下顺序一致、压缩后加密落盘、总量 5MB 上限滚动淘汰,支持把日志文件分享出来给开发者离线排查问题。仿 `:updatechecker` 的四条铁律(见 `CLAUDE.md` "The five `:logkit` rules"),本期**不对外发布**——见 `docs/adr/0010-logkit-pipeline-vs-apm-detection.md`。

**不是**:不检测崩溃/ANR/卡顿——那是 `:core-telemetry` 的活,它检测到之后通过两条通道把信号写进这里(见同一份 ADR)。不做用户同意门控——本期决定日志无条件落盘,`UserSettings.telemetryEnabled` 没有接进来,若要用于面向消费者的生产 App,这是上线前必须先解决的一项。不做 PII 过滤或脱敏——加密保护的是传输/静态存储,挡不住开发者自己把 token/邮箱写进日志。

## 独立引入

本期没有发布坐标。想在别的项目里用,直接把 `logkit/` 目录整个复制过去,改一下 `namespace`,跑一次 `tools/logkit-keygen.sh`(见下)。

## 公开 API

```kotlin
object LogKit {
    fun install(context: Context, config: LogKitConfig): Boolean   // 已安装返回 false;永不抛
    fun isInstalled(): Boolean
    fun isHealthy(): Boolean

    fun v(tag: String, message: String)
    fun d(tag: String, message: String)
    fun i(tag: String, message: String)
    fun w(tag: String, message: String)
    fun e(tag: String, message: String)
    fun e(tag: String, message: String, throwable: Throwable)

    fun fatal(tag: String, message: String, throwable: Throwable?): Boolean   // 写入 + 自动 flush
    fun flushBlocking(timeoutMillis: Long): Boolean

    fun droppedRecordCount(): Long
    fun stats(): LogKitStats
    fun purge(): Int
    fun export(destination: File): Boolean   // 打 zip;~5MB IO,勿在主线程调用
}

class LogReader(privateKey: PrivateKey) {
    fun read(directory: File): LogArchive   // 只读、不抛、按 seq 排序;见"在 App 内读取归档"
}
```

语义契约(这段文字本身就是 API 的一部分):

- `install()` 已安装过返回 `false`,否则 `true`。**永不抛异常。**
- `install()` **可以在 `Application.attachBaseContext`(`onPreDiSetup`)阶段调用**——
  那时 `applicationContext` 还是 `null`(ContextImpl 走 `LoadedApk.getApplication()`,
  它由 `makeApplicationInner` 在 `attach()` 返回之后才赋值),所以实现会回落到传入的
  `context` 本身。**早期安装是正确的用法**,崩溃现场要能落盘,就必须早于
  `CrashRecorder.install()`。
- `install()` 之前调用任何 `v/d/i/w/e` 都是静默 no-op——不崩溃、不分配。
- `flushBlocking(t)` 返回 `true` 当且仅当调用之前被接受的每一条记录都已经落盘并 `fsync`。超时或 SDK 处于降级状态返回 `false`。`install()` 之前调用返回 `true`(空真)。与调用【同时】发生的 enqueue 可能被包含,也可能不被包含。
- `fatal()` = 以 ERROR 级别写入 + 自动 `flushBlocking`;返回 flush 的结果。
- **没有 `shutdown()`**:Android 进程里没有正确的关闭时机,而公开 API 只增不减,一个 `shutdown()` 的设计错误就是永久的。持久性靠 `flushBlocking`,不靠"关闭"。

配置(`LogKitConfig.Builder`):`minLevel`(默认 DEBUG)、`queueCapacity`(默认 4096)、`maxFileBytes`(默认 1MiB)、`totalBudgetBytes`(默认 5MiB)、`maxFileCount`(默认 24)、`mirrorToLogcat`(默认 false)、`maxMessageBytes`(默认 8192)、`frameLingerMillis`(默认 200)、`maxFrameBytes`(默认 32768)、`fatalFlushTimeoutMillis`(默认 500)、`setRecipientPublicKey(keyId, x509Der)`(覆盖内置公钥——**没有这个,没人能读自己 dev build 的日志**,私钥离线)、`putMetadata(key, value)`。

读侧只需要 `LogReader`,见下面"在 App 内读取归档"。

## 在 App 内读取归档(不需要 shell 出 `logkit-decrypt`)

`LogReader` 是 `logkit-decrypt` 命令行工具的 App 内对应物:两者编译**同一份** `io.sanato.logkit.format` 源码(`tools/logkit-decrypt` 用 `srcDir` 指过来),恢复规则和诊断字段完全一致。适合"查看日志"页面,或者把最后 N 条记录附进崩溃报告,而不用先导出、再让用户拿一台电脑去解密。

```kotlin
// 1. 私钥:PKCS#8。这里假设私钥只存在于 debug build(assets 或本地文件),绝不进发布包。
val pkcs8 = Base64.decode(pemBody, Base64.DEFAULT)   // PEM 去掉 BEGIN/END 头尾和换行
val privateKey = KeyFactory.getInstance("EC").generatePrivate(PKCS8EncodedKeySpec(pkcs8))

// 2. 读目录。LogKit 默认落在 filesDir/logkit。
val archive = LogReader(privateKey).read(File(context.filesDir, "logkit"))

archive.records.takeLast(500).forEach { record ->
    append("${record.level.name[0]} ${record.tag}/${record.threadName}: ${record.message}\n")
}

// 3. 诊断要一起展示,否则"什么都没读到"和"密钥不对"长得一模一样。
if (archive.keyMismatches > 0) showError("日志是用另一把密钥加密的,换正确私钥")
if (archive.authenticationFailures > 0) showWarning("${archive.authenticationFailures} 帧认证失败,已跳过")
if (archive.incompleteFinalFrameBytes > 0) showInfo("最后 ${archive.incompleteFinalFrameBytes} 字节是没写完的一帧(进程被杀),前面的记录完整")
if (archive.damagedTailBytes > 0) showWarning("${archive.damagedTailBytes} 字节落在最后一帧之后且不构成帧——这份日志可能被裁剪过")
if (archive.seqGaps.isNotEmpty()) showWarning("seq 有 ${archive.seqGaps.size} 处空洞,共缺 ${archive.missingRecordCount} 条(也可能是队列溢出丢弃)")
```

`incompleteFinalFrameBytes` 与 `damagedTailBytes` 是 `truncatedTailBytes` 拆出来的两个原因,**别把它们合回一个数**:前者是"进程被杀在写最后一帧的中途"(正常),后者是"最后一帧之后那段既不是帧、帧头 CRC 也不过"(写方一次 `write()` 出整帧,所以真正的半截帧必然以合法帧头开头——形状对不上就只能是被人裁掉/改写过)。

契约(这段同时是 `LogReader` 的 KDoc):

- **`read()` 对损坏/截断/外来/读不出的文件永不抛**——一切通过 `LogArchive` / `LogFileStatus` 报告。空目录、不存在的目录都返回 0 条记录,不失败。
- 记录按 **`seq` 跨文件排序**(`seq` 是唯一全序;`wallMillis` 仅供展示,可能倒挂)。
- 认证失败是**逐帧**的:坏一帧只丢那一帧,邻居照常返回;帧头 CRC 不过会向后重同步(`resyncs`)。
- 密钥不对是 `LogFileStatus.KEY_MISMATCH`(`archive.keyMismatches`),**绝不**返回一个"空归档"——那看起来像"什么都没记"。
- 一个文件的 `status` 不是 `OK` 时它的 `recordCount` 就是 0,但 `sizeBytes` 仍是磁盘上的真实字节数。
- **不做**轮转、删除、实时 tail:它读的是磁盘上已有的快照。写线程正在追加的那个文件可能报出一段 `incompleteFinalFrameBytes`,这是正常的,不是损坏。
- **`seq` 空洞是线索,不是结论。** `archive.seqGaps` 按 `processTag` 分组计算(`seq` 在每个进程里都从 0 重新开始,跨进程比较会到处报空洞)。一处空洞可能来自:帧被整块删掉(剩下的帧各自认证都过,格式内部察觉不到)、某帧认证失败被跳过(`authenticationFailures`)、队列溢出把记录丢在入队前(`LogKit.droppedRecordCount()` 是权威口径)、或者中间某个文件被淘汰/删除。所以宿主应该说"缺了 N 条,可能被裁剪也可能只是丢日志",不要说"日志被篡改"。
- **这两种尾部诊断都看不见"整个文件被删掉"。** 独立 `.logkit` 文件没有外部锚点(没有任何东西记录它"本该有多少条记录",也没有跨文件签名链),所以整份删除——尤其删的是最新的那个、或唯一那个——和"它从来没存在过"无法区分。能检测的是"存活文件**内部**被裁剪",以及两个都存活的文件之间留下的 `seq` 空洞。
- 逐文件分诊看 `archive.files`(`name`/`fileSeq`/`status`/`processTag`/`recordCount`/`sizeBytes`/`resyncs`/`authFailures`/`truncatedTailBytes`/`incompleteFinalFrameBytes`/`damagedTailBytes`),聚合值看 `archive` 的同名字段;`truncatedTailBytes` 保留为两者之和,只为兼容"只要一个总数"的调用方。


## 归档格式(normative——写方与 `logkit-decrypt` 共用同一份 `io.sanato.logkit.format` 源码)

大端字节序。加密方案:每文件随机 AES-256-GCM 内容密钥,用 ECIES(P-256 + HKDF-SHA256)包裹给内置(或配置覆盖)的收件方公钥;私钥离线,只有拿到私钥的人能解密。

**为什么是 ECIES 而不是 RSA-OAEP**:Android 的 JCE provider 历史上会无视请求的 OAEP **MGF1** 摘要而默认 SHA-1,桌面 JVM 用 SHA-256——设备上加密的日志在开发者机器上会**永久解不开,且几周后才发现**。ECIES 的曲线/KDF/AEAD 全部由本文件里的字节钉死,没有这个含糊参数面。代价是手写 HKDF(RFC 5869,`format/Hkdf.kt`,~50 行),用官方测试向量兜底。

**文件名**:`logkit-<fileSeq:%012d>-<createdAtMillis:%013d>-<processTag>.logkit`。`fileSeq` 零填充 12 位 ⇒ 字典序 == 创建序,读方不解析也能排序。

**文件头**(64 字节固定 + 变长尾,`headerLength` 对齐 16,明文——不含密钥,只含"用哪个密钥包裹了内容密钥",支持无私钥时也能看 `metadata` 分诊):

| Off | Len | 字段 |
|---|---|---|
| 0 | 4 | `magic` = `"LKF1"` |
| 4 | 1 | `formatVersion` = 1 |
| 5 | 1 | `kemId` = 1(ECIES-P256;2 预留给 RSA-OAEP,无需升版本即可回退) |
| 6 | 1 | `aeadId` = 1(AES-256-GCM,12B nonce,16B tag) |
| 7 | 1 | `compressionId` = 1(raw deflate) |
| 8 | 4 | `headerLength` —— 读方必须按此跳过,**不得**按结构体大小 |
| 12 | 4 | `keyId`(支持轮换) |
| 16 | 4 | `nonceSalt`(随机,帧 nonce 的高 4 字节) |
| 20 | 8 | `createdAtWallMillis`(仅供展示) |
| 28 | 8 | `createdAtElapsedNanos`(单调锚点) |
| 36 | 8 | `fileSeq` |
| 44 | 4 | `pid` |
| 48/50/52 | 2/2/2 | `processTagLen`/`wrappedKeyLen`(=125)/`metaLen` |
| 56 | 4 | `headerCrc32`(覆盖 `[0,56)∪[64,headerLength)`) |

`wrappedKey`(125B)= `ephPubPoint(65) ‖ kwNonce(12) ‖ wrappedContentKey‖tag(48)`。⚠️ `metadata` 是**明文**——绝不能塞用户 ID/邮箱之类的 PII。

**帧**(40B 头 + payload,重复至 EOF):`frameMagic="LKFR"(4) | frameFlags(1) | rsv(3) | frameIndex(8) | firstRecordSeq(8) | recordCount(4) | plaintextLen(4) | payloadLen(4) | headerCrc32(4)`。`nonce = nonceSalt(4) ‖ frameIndex(8)`;`aad = 帧头[0,36)`;`payload = AES-GCM(contentKey, nonce, aad).seal(deflate(records))`。

**记录**(帧明文内,长度前缀):`recordLen(4) | seq(8) | wallMillis(8) | elapsedNanos(8) | threadId(4) | level(1) | tagLen(1) | threadNameLen(2) | msgLen(4) | tag‖threadName‖message`。

### 五条不可动摇的格式不变量

1. **每帧独立 deflate + 独立 GCM。** 跨帧共用一个 deflate 流会让截尾摧毁文件其余部分——这是最容易被"优化"掉的一条。
2. **永不追加已有文件。** `install()`/滚动总是新建文件。追加需要从可能残缺的尾部恢复帧计数器,弄错就是同密钥 nonce 重用 = GCM 认证子密钥泄露,静默且灾难性。副产品:启动/滚动时无需读任何旧文件,损坏文件零成本。
3. **未经 CRC 校验的长度字段不可信。** `headerCrc32`/帧的 `headerCrc32` 先过,才敢用长度字段去 seek/分配。
4. **加密失败绝不退化为明文。** 失败即永久 `cryptoUnavailable`,丢弃记录,`isHealthy()=false`。
5. **`seq` 是唯一全序。** 时间戳仅供展示,可能与 `seq` 逆序(两次 `AtomicLong` 与时钟读取之间无锁);解密工具按 `seq` 排序并标出时间倒挂,不掩盖。

### 5MB 预算与淘汰

总预算 5MB,单文件 1MB 滚动。"最旧" = 最小 `fileSeq`,**绝不用 mtime**——用户改设备日期/NTP 校正/1s mtime 粒度/`adb pull` 重写 mtime 都会让 mtime 排序反转;`fileSeq` 是唯一稳定序。淘汰跳过当前打开的文件,并跳过每个 `processTag` 的最大 `fileSeq`(多进程宿主不能删别的进程正在写的最新文件)。

### 导出

`export()` 打 zip(不是拼接——拼接需要再一层长度前缀容器和第二个恢复扫描器,纯属新增 bug 面),含 `manifest.txt`。⚠️ **导出的 zip 不计入 5MB 预算**,峰值约 2× 预算(~10MB)。

## 密钥流程

本仓库为了让 fork 出去的人第一次跑 debug build 就能读自己的日志,**刻意签入了一份 THROWAWAY 测试密钥对**(`logkit/android/keys/debug-private-key.pem` + 内置公钥)。**任何真正要发布的 App 必须换掉它**——见 `logkit/android/keys/README.md` 和 `TEMPLATE.md` 的 fork checklist。

### 生成 / 轮换步骤(AI 可以直接照抄执行,不依赖任何仓库外部脚本——`logkit-keygen.sh` 就在本仓库里)

下面每一步都是真实可执行的命令,把 `<占位符>` 换成具体值即可。

**1. 生成新密钥对**(脚本内置一道安全阀:`--out-dir` 落在仓库工作树里会直接拒绝执行):

```bash
./tools/logkit-keygen.sh --out-dir <仓库外的目录,例如 ~/.logkit-keys>
```

脚本会打印一段可以直接粘贴的 Kotlin 代码,形如:

```kotlin
val PUBLIC_KEY_SPKI_DER: ByteArray =
    byteArrayOf(
        48, 89, 48, 19, ...,
    )
```

以及一个 `keyId`(十六进制,仅供人工核对,代码里是从公钥字节自己算出来的,不需要手填)。

**2. 把打印出来的 `byteArrayOf(...)` 整段替换进 `BuiltInRecipientKey.kt` 的 `PUBLIC_KEY_SPKI_DER`**——公钥不是秘密,这一步的结果可以提交。

**3. 删除仓库自带的 THROWAWAY 测试密钥对**(继续留着等于给自己的新公钥配了一把模板作者手上也有的私钥):

```bash
rm -rf logkit/android/keys
```

**4. 验证新密钥真的能用**——装一个 debug build,走一遍 debug 抽屉的 LogKit 面板导出日志,用第 1 步生成的私钥离线解密确认能读出内容:

```bash
./gradlew :logkit-decrypt:installDist
tools/logkit-decrypt/build/install/logkit-decrypt/bin/logkit-decrypt \
  --private-key <第1步生成的.pem路径> --in <导出的.zip或解压后的目录> --verify-seq
```

退出码 0 才算真的换成功了;退出码 2(密钥不匹配)说明 `BuiltInRecipientKey.kt` 没换对,或者手上拿的是旧私钥。

**5. 私钥只此一份**,现在就备份到密码管理器,然后把生成时用的临时目录从磁盘上清掉。**绝不**提交进仓库、**绝不**进 CI 日志、**绝不**发到聊天工具——丢了 = 以后所有用这个公钥加密的日志永久不可读,没有恢复手段。

> **设计决定(不要重新提议):密钥生成脚本(`tools/logkit-keygen.sh`)留在本仓库里,不做成一个每次发布都要跑的 CI 步骤。** 密钥轮换是极低频、需要人工确认新私钥已安全备份的操作,自动化反而会制造"私钥被谁的自动化流程悄悄生成/覆盖了却没人保存"的风险。

## 经验教训 / 踩过的坑

这些是开发过程中真实踩过、已经修过的坑,记录下来避免以后(包括 AI)重新踩一遍或者"优化"回去:

- **HKDF 测试向量抄错一位数字,而且第一次跑测试直接报错暴露了。** 写 `HkdfTest` 时手抄 RFC 5869 Test Case 1 的期望 PRK 时漏抄了最后一个十六进制字符(63 个字符,应该是 64 个),测试用的 `hex()` 转换函数按 `length/2` 取整截断,结果是拿一个被截短一字节的错误期望值去比较,报了 `ArrayComparisonFailure`。**教训不是"这个具体向量要抄对"——教训是任何手抄的密码学测试向量都必须用独立工具(比如跑一遍 Python `hmac`/`hashlib`)重新算一遍再填进代码,不能只靠肉眼核对字符串。**
- **`seq` 唯一但入队顺序不一定和 `seq` 顺序一致——这是"打序号"和"入队"分成两个非原子步骤的必然结果,不是边缘情况。** 最初的 `LogKitCore.admit()` 实现是 `val assignedSeq = seq.getAndIncrement(); queue.offer(...)`。两个线程并发调用时,线程 A 拿到 `seq=5` 后被调度器切出去,线程 B 拿到 `seq=6` 并先完成了 `offer()`——写线程因此按 FIFO 顺序看到 `seq=6` 排在 `seq=5` 前面。`seq` 依然是唯一的(`AtomicLong.getAndIncrement()` 保证),但"并发下顺序一致"这个需求要的是**写入顺序也和 seq 顺序一致**,光有唯一性不够。这个 bug 被一个跑 20 轮、每轮 8 线程 ×200 条的 `TotalOrderingTest` 直接抓到(断言"回读严格递增",不断言具体交错顺序)。**修法是把"读队列大小做溢出判断 + 打序号 + 入队"三步合并进同一把锁(`admitLock`)**,代价是把原本无锁的 admission 路径变成有锁的,但临界区极短(一次自增 + 一次 `ArrayBlockingQueue.offer()`,没有 IO),和 `ArrayBlockingQueue` 内部本来就有的锁是同一量级。**这条经验的推广:任何"先分配一个全局递增的排序键、再把带这个键的数据放进一个共享结构"的模式,只要这两步不是同一个原子操作,就不能保证结构里的顺序和键的顺序一致——不要因为键本身唯一就假设顺序也对。**

## 已知限制 / 不要做的事

- **不要**在 `:logkit` 里装 `Thread.UncaughtExceptionHandler`、跑 ANR 看门狗、或注册 `ContentProvider`——它是管道不是探测器,见 `docs/adr/0010`。
- **不要**假设它会自动做同意门控——本期没有,`UserSettings.telemetryEnabled` 没接进来。
- **不要**往 `config.metadata` 里塞 PII——那个字段是明文,写文件头时不加密。
- **不要**在 `UpdateDownloadState.InProgress` 之类的高频进度回调里打日志——一个下载进度块记一条,几秒内就能 churn 掉整个 5MB 预算,把想留住的崩溃现场挤出去。
- **不要**指望 Robolectric 测试证明了设备侧的加密行为——它跑在桌面 JVM 的 JCE provider 上,不是 Android 的 `AndroidOpenSSL`/Conscrypt。`EnvelopeRoundTripTest` 只证明格式自洽;真正的设备兼容性靠每文件建档时的对称自检(`Envelope.selfProbeSymmetric`)在运行时兜底,以及一次性的真机 API 24 验证。
- **不要**认为沿用仓库自带的 debug 密钥对发布 App 是安全的——那等于把用户日志加密给了模板作者能解密的密钥。
- **不要**把 `admit()` 里"判断溢出 + 打 seq + 入队"这三步拆开成"看起来更高性能"的无锁版本——见上面"经验教训"里的顺序一致性 bug,这把锁是这个需求的正确性前提,不是可以事后优化掉的开销。
