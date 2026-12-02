# :core-files

## 这是什么 / 不是什么

宿主一直在手写的那个"本地文件仓库":一个目录 + 一串 key,key 里可以带 `/` 做嵌套,写入是原子的,
读取永远不会拿到写一半的内容。三层能力,按需要逐层用:

1. `FileStore` — `File` 级的 key→bytes 存储(read / write / exists / delete / list / move / purgeStaleTemporaries)。
2. `ObjectStore<T>` — 在 `FileStore` 上加版本信封 `{"v":N,"data":...}` 的类型化 JSON 存储。
3. `DirectoryMigrator` — 对同一个目录做一次性、可重试的迁移(按 `.version` 文件记录进度)。

**不是**:不做加密(`:logkit` 的职责)、不做内存缓存、不碰 `Context`(只接受 `File`)、不提供 Hilt 绑定
(直接 `new` 或用 `@Inject` 注进自己的仓库层)、不做数据库/查询(要按字段查就上 Room)。

## 一行接入

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-files:1.0.0")
}
```

传递依赖:`:core-common`(`AppResult` 出现在公开签名里)和 `kotlinx-serialization-json`(`ObjectStore` 的构造函数
签名里就是 `Json`/`KSerializer`,所以是 `api()` 而不是 `implementation()`,否则消费方编译不过)。

## AI 接入指南(可直接执行)

**要不要用这个模块**:需要"把一小块数据安静地存到本地、下次读回来"时用——设置快照、离线 JSON、缓存、
导入导出中间文件。要加密落盘、滚动日志用 `:logkit`;要 key-value 的用户设置且不关心原子性/目录布局,用 `:core-data`。

**接入步骤**:

1. 加坐标(见上)。不需要加任何 Hilt 插件。
2. 选一个**只有这个用途**的子目录当 root,不要在 `filesDir` 根上直接建 store——`list()` 会把 root 下所有普通文件
   当成对象(只排除临时文件和 `.version`):

   ```kotlin
   val store = FileStore(FileStoreConfig(rootDirectory = File(context.filesDir, "records")))
   ```

3. 纯字节场景直接用 `FileStore`;要类型化就套一层 `ObjectStore`:

   ```kotlin
   val objects = ObjectStore.create<List<String>>(store, schemaVersion = 1) // reified,不用手写 KSerializer
   // 或显式: ObjectStore(store, ListSerializer(String.serializer()), Json, schemaVersion = 1)
   ```

4. key 用你自己的命名空间前缀(`"settings/ui.json"`、`"cache/posts/42.json"`),不要用用户输入拼 key:
   合法性由 `KeyPolicy` 保证(`..`、绝对路径、`\`、控制字符、超长段、以临时后缀结尾一律拒绝),
   但"两个用户撞同一个 key"是调用方的事。
5. 启动时扫一次残留临时文件(进程被杀会留下):

   ```kotlin
   store.purgeStaleTemporaries()
   ```

6. 有 schema 变更时把版本号 +1,并给出 `migrate`;旧版本自动走迁移,更新版本抛 `NewerSchema` 而不是硬解:

   ```kotlin
   ObjectStore.create<List<String>>(store, schemaVersion = 2) { from, data ->
       if (from == 1) """["migrated"]""" else null
   }
   ```

7. 目录级迁移(重命名文件、拆分对象等)用 `DirectoryMigrator`,步骤**必须幂等**(见下):

   ```kotlin
   DirectoryMigrator(
       rootDirectory = root,
       steps = listOf(Migration(0, 1) { /* 幂等的一次性重排 */ }),
   ).run()
   ```

**验证**(成功标准都写在这里,不用猜):

```bash
./gradlew :core-files:testDebugUnitTest   # BUILD SUCCESSFUL 且 39 个测试全绿、0 skipped
./gradlew :core-files:apiCheck            # BUILD SUCCESSFUL;若报 "Public API ... changed",先看 diff 再决定
./gradlew :core-files:lintDebug           # 报告写 "No issues found."
./gradlew spotlessCheck                   # 整仓级任务(spotless 只 apply 在根工程),只看输出里有没有 core-files 条目
```

只想格式化本模块自己的某个文件、又不想动同一工作树里别人的未完成文件时,用 spotless 的 IDE hook
(它只处理你指定的那一个文件):

```bash
./gradlew spotlessApply -PspotlessIdeHook=$PWD/core-files/src/main/kotlin/io/sanato/appkit/core/files/FileStore.kt
```

仓库内改了这个模块的源码后,更新 API 黄金文件:

```bash
./gradlew :core-files:apiDump   # 只在你确认是"新增"而不是"修改/删除"公开 API 之后
git diff core-files/android/api/core-files.api
```

**不要做的事**(每一条都有人踩过或会踩):

- 不要用 `File(root, key).canonicalPath.startsWith(...)` 之类的"第二道校验"替代 `KeyPolicy`——唯一的门就是
  `KeyPolicy`,`FileStore` 内部每个入口都先过它。加第二道只会让两条规则漂移。
- 不要为了"更原子"改成先删目标再 rename:现在靠的是同目录 `rename(2)` 直接覆盖(`File.renameTo`),
  删了目标就有了"文件不存在"的窗口。见 `FileStore.write` 的注释。
- 不要用 `java.nio.file.Files`(含 `Files.move(ATOMIC_MOVE)`):模块 `minSdk = 24` 且刻意没开 desugaring,
  `java.nio.file` 是 API 26 才有的。
- 不要把 `fsyncOnWrite` 默认关掉:那是"断电后 rename 可见但内容不在"的经典数据丢失路径。
- 不要在 `DirectoryMigrator` 的步骤里假设"只跑一次":步骤失败后 `.version` 停在上一版,下次启动会**重跑**。
- 不要把 `:core-files` 依赖到 `:core-*` 之外的模块,也不要在这里加 Hilt(见根 `AGENTS.md` 的 Tier-1 规则)。

## 公开 API

- `FileStoreConfig(rootDirectory, temporarySuffix = ".tmp", fsyncOnWrite = true, maxObjectBytes = null)` —
  `data class`;`maxObjectBytes` 在写任何字节**之前**就校验。
- `FileStore(config, ioDispatcher = Dispatchers.IO)`:
  - `suspend write(key, bytes): AppResult<Unit>` — 写同目录临时文件 → 可选 `fsync` → `rename` 覆盖目标。
  - `suspend read(key): AppResult<ByteArray>` — 缺 key 是 `NotFound`。
  - `suspend exists(key): Boolean` — 非法 key 返回 `false`(没有失败通道)。
  - `suspend delete(key): AppResult<Unit>` — 幂等,缺 key 也算成功。
  - `suspend list(prefix = ""): AppResult<List<StoredObject>>` — 按 key 排序,排除临时文件和 `.version`。
  - `suspend move(from, to): AppResult<Unit>` — 单次 rename,会覆盖目标。
  - `suspend purgeStaleTemporaries(): AppResult<Int>` — 删除残留临时文件并返回个数。
- `StoredObject(key, sizeBytes, modifiedAtMillis)` — `list()` 的行。
- `KeyPolicy` — `invalidReason(key, temporarySuffix): String?` / `isValid(...)` + `MAX_SEGMENT_LENGTH`(255 字符)
  与 `MAX_SEGMENT_BYTES`(255 字节,文件系统真实上限,防止中文/emoji 长 key 撞 OS 错误)。
- `ObjectStore<T>(store, serializer, json = Json, schemaVersion = 1, migrate = null)` +
  `ObjectStore.create<T>(...)`(reified 便捷入口);`read`(缺 key 返回 `null`)/`write`/`delete`。
  `typealias ObjectMigration = (fromVersion: Int, data: String) -> String?`。
- `DirectoryMigrator(rootDirectory, steps, ioDispatcher = Dispatchers.IO)`:`suspend run(): AppResult<Int>`,
  返回最终版本号;常量 `DirectoryMigrator.VERSION_FILE_NAME = ".version"`。
- `Migration(fromVersion, toVersion, block: suspend () -> Unit)`。
- `FileStoreError`(sealed,继承 `Exception`,通过 `AppResult.Failure` 传出):`InvalidKey(key, reason)`、
  `NotFound(key)`、`TooLarge(key, limit, actual)`、`SchemaMismatch(found, expected)`、
  `MigrationFailed(step)`(`step` = 没到达的 `toVersion`)、`NewerSchema(found, supported)`、
  `Corrupt(key, cause)`(JSON 信封坏了/解不出来——重试无用,删掉重建才有用)、`Io(cause)`。

## 语义细节(评审时会被问到的几点)

- **原子写**:临时文件建在目标**同目录**(跨目录 rename 不是原子的),`fsync` 后再 `rename`;任何失败都删临时文件,
  目标保持旧值。父目录没有 `fsync`,所以"rename 本身是否已落盘"不保证——要绝对持久得自己再处理。
- **并发读**:读到的永远是完整旧值或完整新值;并发写同一 key 由随机临时文件名区分,最后一次 rename 胜出。
- **迁移**:磁盘版本 > 本 build 已知的最高版本 → `NewerSchema`,一个步骤都不跑(降级安装不能被旧 build 改写);
  失败步骤停在上一版,下次重试。
- **`ObjectStore.read` 的迁移只在内存里**:磁盘上的旧信封要等下一次 `write` 才升级。

## 已知限制 / 不要做的事

- `list()` 是字符串前缀匹配,不是路径段匹配:`list("a/b")` 也会匹配 `a/bc`。
- 空目录不清理:删对象不会顺手删掉变空的父目录。
- 同一个目录只该有一种 `FileStoreConfig`:如果宿主的 `temporarySuffix` 与 `DirectoryMigrator` 内部用的默认
  `.tmp` 不同,`purgeStaleTemporaries()` 看不到 migrator 留下的 `.version.tmp`,而 `list()` 会把它当成普通对象
  (它不以宿主自己的后缀结尾)。用一个目录就配一套后缀。
