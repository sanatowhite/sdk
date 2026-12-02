# :logkit — 给 AI 会话的模块说明

本文件与 `CLAUDE.md` 内容完全相同，改名时请两处同步（仓库规则：OpenCode 只自动读 `AGENTS.md`，
Claude Code 只读 `CLAUDE.md`）。

## 这个模块是什么

加密、压缩、滚动、顺序保证的日志**管道**。它不做检测：crash / ANR / jank 的发现是
`:core-telemetry` 的事，它通过 `DiagnosticLogSink` 把结果写进 `:logkit`（ADR 0010）。
混淆这两层是这一带最常见的错。

## 五条铁律（改了会打回）

1. **零内部模块依赖**。`verifyModuleGraph` 把它映射到 `emptySet()`。
2. **零三方依赖**：只有 JDK + `android.*`。`javax.crypto`、`java.security`、`java.util.zip`、
   `android.util.Log` 就是全部。HKDF 是手写的，正是因为这条。
3. **不应用任何 convention plugin**（连 `sanato.api.check` 也不）。`apiDump`/`apiCheck` 是
   在 `build.gradle.kts` 里手写的一份 javap 方案，刻意与 `:updatechecker` 重复而不共享。
4. **公开 API 只增不减**，由上面那份手写快照守。注意 **javap 看不见 Kotlin `internal`**：
   快照里会出现 `internal` 类型，`public → internal` 收窄则完全不可见。
5. **是管道不是检测器**：不装 `Thread.UncaughtExceptionHandler`、不做 ANR watchdog、不注册
   `ContentProvider`、不读 `UserSettings`。

## 改完之后必须跑

```bash
./gradlew :logkit:test :logkit:apiCheck :logkit-decrypt:test
```

最后一条是**加密端在这里、解密工具在那里**的往返一致性，也是唯一能抓到磁盘格式漂移的测试。
动过 `format/` 下任何文件都必须跑它。

## 几个容易踩的事实

- **`seq` 是每进程计数器**（`AtomicLong(0)` 起）。跨 launch 的多个归档会重复，所以
  跨文件断言 seq 严格递增必然误报；格式保证的**全序只在每文件内**。`LogArchive.seqGaps`
  因此按 `processTag` 分组计算。
- **没有外部锚点**：独立密文文件被整份删除是无法检测的（尤其"最新那个"或"唯一那个"）。
  能检测的只有"存活文件内部被裁剪"（`damagedTailBytes` / `incompleteFinalFrameBytes`）
  和"两个存活文件之间的 seq 空洞"。别把这一点说成"能发现日志被删"。
- **尾部两种原因要分开报**：写方把 `header ‖ payload` 一次 `write()`，所以"写了一半的帧"
  必然以合法帧头开头；帧头 CRC 不过且 resync 失败的那段是**可能被裁剪**，其余是**被杀**。
- **文件头只有无密钥 CRC32**，帧 AAD 不覆盖 header。这是已知缺口（改它要动磁盘格式 + 两端
  fixture），别在不更新 `ios/Tests/Fixtures/` 双向固件的情况下单边改。
- **`LogReader` 只读盘上已有归档**：不做滚动、不做删除、不做 live tail。要实时看日志是宿主的事。
- 收件方密钥：`BuiltInRecipientKey.kt` 是模板的 THROWAWAY 公钥，配对私钥
  `keys/debug-private-key.pem` 就在隔壁且**签入了 git**。fork 必须跑 `scripts/logkit-keygen.sh`，
  发版路径由 `:app:verifyRecipientKeyRotation` 强制（见根 `AGENTS.md`）。

## 测试

纯 JVM 测试（无 Robolectric），`src/test` 里用真实 `LogWriter` + `RealCrypto` 往返，
不做加密 mock —— 加密相关的"测试通过但实现错"代价太高。
