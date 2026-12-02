# AppKitFiles — 键值文件仓库：原子写、键策略、版本化 JSON、目录迁移

> Android 对应：`:core-files`｜依赖（机检）：`AppKitCommon`（Tier 1）｜谁依赖它：包内无——宿主在组合根 `FileStore(config:)` 一次，再把自己要用的一两个 `ObjectStore<T>` 传下去

## 它做什么 / 不做什么

宿主以前手写的那层"把东西存到 container 里"的代码，现在有四个部件：

| 部件 | 一句话 | 谁需要它 |
|---|---|---|
| `FileStore` | 目录 + 键 → 字节。写入原子、读取要么旧值要么新值、失败不动旧值 | 所有存字节的场景 |
| `KeyPolicy` | 纯函数：这个键能不能用。唯一的判定点 | 想在建键之前就自检的宿主；`FileStore` 内部也只用它 |
| `ObjectStore<T>` | 在 `FileStore` 上加 `{"v":N,"data":…}` 信封，带版本检查与迁移钩子 | 存 Codable 结构体的场景 |
| `DirectoryMigrator` | 用根目录下的 `.version` 文件把整个目录按序迁移 | 目录布局/文件格式发生过变化的宿主 |

**不做**：

- **不加密**。那是 `AppKitLogKit` 的事（它有 keypair 和 AEAD）。这里的对象就是明文——要保密请自己先加密再 `write`。
- **不缓存**。没有内存里的 LRU、没有 `observed` 字典。每次 `read` 都读盘；需要缓存是宿主的事。
- **不做多进程/多实例协调**。两个 `FileStore` 指同一目录不会互相上锁（`rename` 保证单次写不会写坏，但"谁赢"就是最后那个 `rename`）。主 app 与 extension 共享目录时请自己约定分工。
- **不 import UIKit/SwiftUI**，没有 UI、没有通知、没有后台任务。
- **不提供观察流**（没有 `AsyncStream`、没有 `observe`）。要刷新 UI 就是重新 `list()`。
- **不做目录项 `fsync`**：`fsyncOnWrite` 只同步文件本身（见"已知缺口"）。
- **不清理空目录**：`delete`/`move` 之后父目录会留空壳。空目录不是对象（`list` 不报），所以只是磁盘上的噪声。

## 公开 API 速查

### 配置与错误

| 类型 | 签名 | 关键约束 |
|---|---|---|
| `FileStoreConfig` | `struct`：`rootDirectory: URL`、`temporarySuffix: String = ".tmp"`、`fsyncOnWrite: Bool = true`、`maxObjectBytes: Int64? = nil`；`static let defaultTemporarySuffix` | 全 `let`：同一把键永远指同一个文件，配置不可变；空 `temporarySuffix` 回落到 `.tmp`（否则**每个**对象都像临时文件） |
| `FileStoreError` | `enum`：`invalidKey(key:reason:)`、`notFound(key:)`、`tooLarge(key:limit:actual:)`、`schemaMismatch(found:expected:)`、`migrationFailed(step:underlying:)`、`newerSchema(found:supported:)`、`io(underlying:)` | **不是 `Equatable`**（`io`/`migrationFailed` 带 underlying error）——断言用 `case` 匹配，别用 `==` |
| `StoredObject` | `struct`：`key: String`、`sizeBytes: Int64`、`modifiedAtMillis: Int64` | `Hashable`；`list()` 的一行 |

### FileStore

| 方法 | 签名 | 关键约束 |
|---|---|---|
| `init` | `init(config: FileStoreConfig)`；便捷 `init(rootDirectory: URL)`（iOS 独有糖） | 只尽力建根目录，失败留给第一次真正用到它的调用报 `.io` |
| `write` | `(_ bytes: Data, forKey key: String) async -> AppResult<Void>` | 同目录 temp → 可选 `fsync` → `rename(2)`；`maxObjectBytes` 在写任何字节**之前**检查 |
| `read` | `(key: String) async -> AppResult<Data>` | 缺失/是目录 → `.notFound`；非法键 → `.invalidKey` |
| `exists` | `(key: String) async -> Bool` | 非法键/目录/临时文件都是 `false`（没有值得报告的第四种状态） |
| `delete` | `(key: String) async -> AppResult<Void>` | **幂等**：缺失 = 成功；键若只是**目录**（别的对象住在它下面）则什么都不删、返回成功 |
| `list` | `(prefix: String = "") async -> AppResult<[StoredObject]>` | 跳过 temp 与根 `.version`，按 `key` 升序；`prefix` 是**字符串前缀**（`"a"` 也匹配 `"ab"`） |
| `move` | `(from: String, to: String) async -> AppResult<Void>` | 同一个 `rename`：覆盖目标、源缺失 → `.notFound` |
| `purgeStaleTemporaries` | `() async -> AppResult<Int>` | 删掉根下所有 temp 后缀文件，返回个数；**只在没有在飞写入时调** |

`internal`（改实现会碰到，不是 API）：`fileURL(forKey:)`（唯一校验点）、`temporaryURL(for:)`、`atomicWrite(_:to:)`（`DirectoryMigrator` 写 `.version` 也走它）、`FileStore.versionFileName`。

### KeyPolicy

| 成员 | 签名 | 关键约束 |
|---|---|---|
| `rejectionReason` | `(for key: String, temporarySuffix: String = ".tmp") -> String?` | `nil` = 合法。`reason` 只给人/日志看，分支请用 `FileStoreError.invalidKey` 这个 case |
| `isValid` | `(_ key: String, temporarySuffix: String = ".tmp") -> Bool` | 同上 |
| `maximumSegmentBytes` | `static let = 255` | 按 **UTF-8 字节**，不是字符（见不变量 5） |

拒绝：空、`.`/`..` 段、首尾 `/`、`//`、任何 `\`、NUL、ASCII 控制字符（含 `\n`/`\t`/`\u{7F}`）、某段超过 255 字节、以临时后缀结尾、等于根级 `.version`。放行：`/` 作为嵌套分隔符、任意其他 Unicode（中日韩、emoji）。

### ObjectStore

| 成员 | 签名 | 关键约束 |
|---|---|---|
| `init` | `(store: FileStore, encoder: JSONEncoder = .init(), decoder: JSONDecoder = .init(), schemaVersion: Int, migrate: ((Int, Data) -> Data?)? = nil)` | `Value: Codable`；`struct`，无自有状态 |
| `write` | `(_ value: Value, forKey key: String) async -> AppResult<Void>` | 写 `{"v":schemaVersion,"data":…}`，落盘走 `FileStore.write`（因此同样原子） |
| `read` | `(key: String) async -> AppResult<Value>` | 见不变量 11–13；**不写盘** |
| `delete` | `(key: String) async -> AppResult<Void>` | 直接转给 `FileStore` |

`migrate` 的第二个参数是**payload 的 JSON 字节**（不是信封）；返回新 payload 的 JSON 字节，或 `nil` 表示"我迁不了"。

### DirectoryMigrator

| 成员 | 签名 | 关键约束 |
|---|---|---|
| `Migration` | `struct`：`fromVersion: Int`、`toVersion: Int`、`block: (FileStore) async throws -> Void` | **必须幂等**（见不变量 14） |
| `init` | `(store: FileStore, steps: [Migration])` | 步骤顺序无关，`run()` 自己排序 |
| `currentVersion` | `() async -> AppResult<Int>` | 无 `.version` → `0`；内容不是非负整数 → `.io` |
| `run` | `() async -> AppResult<Int>` | 返回跑完后的版本；`fromVersion >= diskVersion` 的步骤按升序执行，每步成功后立刻写 `.version` |

## 不变量（改代码前必读）

1. **写 = 同目录 temp → 可选 `fsync` → `rename(2)`，绝不写回目标文件本身。** 违反的后果：读者能看到半截内容（`testConcurrentReadsNeverObserveAPartialWrite` 用 2–3 MB 的轮询抓这个），崩溃会留下一个被截断的对象，而"失败保留旧值"直接不成立（`testRewriteReplacesTheFileInsteadOfWritingIntoIt` 用"写之前打开的 handle 在写之后仍读到旧字节"证明这一点）。
2. **temp 必须在目标的同一目录。** 违反的后果：跨卷时 `rename` 退化成 copy+delete，第 1 条的全部保证当场消失，且没有任何报错（`testTemporaryFileLivesNextToItsDestination` 守着结构前提）。
3. **任何失败都不得改动旧值、不得留 temp。** 违反的后果：一次 EACCES/ENOSPC 之后宿主的"上一次成功的数据"没了，而 `.tmp` 残留还会被下一次 `purgeStaleTemporaries` 当成垃圾清掉——用户看到的是数据凭空消失（`testFailedWriteKeepsThePreviousValueAndLeavesNoTempFile`，用只读目录造真实的 `EACCES`）。
4. **`KeyPolicy` 是唯一判定点，`FileStore` 的每个入口都过 `fileURL(forKey:)`。** 违反的后果：漏掉一个入口（比如新加的方法自己拼路径）= 路径穿越，`"../escape.txt"` 写到根目录外面去（`testTraversalKeysAreRejectedAndCreateNothingOutsideTheRoot` 断言根目录外侧的沙箱前后完全一致）。
5. **段长度按 UTF-8 字节算（255）。** 违反的后果：按字符算会放过 86 个汉字（258 字节）这种键，它在 APFS 上根本建不出来，于是"合法键"和"可写文件名"分家，报出来的是三层以下的 `ENAMETOOLONG` 而不是 `.invalidKey`（`testRejectsSegmentsOverTheFilesystemLimit`、`testOverlongKeyIsRejectedByPolicyNotByTheFilesystem`）。
6. **临时后缀与根级 `.version` 是保留名。** 违反的后果：以 `.tmp` 结尾的键会在 `list` 里被当成临时文件隐藏、并被 `purgeStaleTemporaries` 删掉；键 `.version` 会覆盖迁移标记，下次启动要么跳步要么把数据迁坏。
7. **`maxObjectBytes` 在写任何字节之前检查。** 违反的后果：超大对象先落一个 temp，再报错，磁盘上留下必须靠 purge 收拾的垃圾；更糟的是它在崩溃窗口里会被当成"可续传的写"（`testOversizedObjectIsRejectedBeforeAnythingIsWritten` 断言根目录**空**）。
8. **`list` 只报对象**：跳过 temp 后缀文件与根级 `.version`，按 `key` 升序、`sizeBytes` 来自 `fileSize`。违反的后果：宿主按列表做"备份/导出/统计"时会混进半截写入与迁移标记（`testListFiltersPrefixesSortsAndSkipsTemporariesAndMarker`）。
9. **`delete` 幂等、只删对象、`read` 缺失 = `.notFound`。** 违反的后果：`delete` 在第二次调用时报错会让"清理"变成不可重试的操作；而让 `delete` 递归删掉"键恰好是个目录"底下的整棵子树，等于一个键名打错就抹掉一批无关对象（`read`/`exists` 对同一个键说的是"没有对象"，两者必须一致）。把 `notFound` 混成 `.io` 则会让宿主无法区分"没存过"和"盘坏了"（`testDeleteIsIdempotentAndReadOfMissingKeyIsNotFound`、`testDeleteOfADirectoryKeyIsANoOpThatKeepsTheSubtree`）。
10. **`purgeStaleTemporaries` 只能在没有在飞写入时调用。** 违反的后果：它删的是"后缀匹配的所有文件"，包括别的线程正在写的那个 temp——那次写会以 `.io` 失败（不会写出坏对象，所以是"丢一次写"而不是"数据损坏"）。SDK 自己从不调它。
11. **版本跟着 payload 走；比 `schemaVersion` 新的 payload 直接 `.newerSchema`，绝不解码。** 违反的后果：把新版本数据解码成当前 `Codable` 会丢掉它不认识的字段，宿主下次 `write` 就永久抹掉了它们——这是**静默**的，只有拒绝才不是（`testNewerPayloadIsRefusedAndMigrationIsNotAttempted` 还断言迁移钩子根本没被调用）。
12. **`read` 永不写盘**：迁移只在内存里发生，落盘要等宿主自己 `write`。违反的后果：一次"只是看一眼"的读取就永久改写了用户的旧数据，回退到上一个 build 后旧版本再也读不懂它（`testMigrationHookUpgradesOlderPayloads` 断言读完之后磁盘上仍是 `"v":1`）。
13. **损坏 payload = `.io(underlying: DecodingError)`，不崩、不静默 default。** 违反的后果：静默解码成默认值等于"用户数据消失且没人报错"；崩溃则等于"一个坏文件把 app 拖死在启动路径上"（`testCorruptPayloadSurfacesATypedFailure` 覆盖非 JSON、缺 `v`、payload 形状不符，并断言缺失键仍然是 `.notFound`）。
14. **`.version` 只前进；每个步骤成功后立刻写；步骤必须幂等。** 违反的后果：先把整批步骤跑完再写标记，中途被杀就重跑已完成的步骤（对非幂等步骤 = 数据被应用两次）；标记不前进则每次启动都重跑全部步骤（`testFreshDirectoryRunsEveryStepInAscendingOrder`、`testThrowingStepKeepsTheMarkerAndIsRetriedOnTheNextRun`、`testSecondRunExecutesNothing`）。
15. **标记比最高已知步骤还新 → `.newerSchema`，一步都不跑。** 违反的后果：新版本 build 迁过的目录被旧 build 用旧步骤"迁回去"，是最难恢复的一类数据损坏（`testDirectoryFromANewerBuildIsRefused`）。
16. **坏 `.version` 是"损坏"，不是 0。** 违反的后果：把它当归零会在一个语义未知的目录上重跑全部步骤（`testCorruptMarkerIsReportedInsteadOfTreatedAsZero`）。
17. **`FileStore` 是 `final class` + 不可变 `config`，不是 `actor`。** 理由：它没有可变的进程内状态，原子性由 `rename` 提供；改成 actor 只会给互不相关的键之间加一把全局锁（一个 40 MB 的写会顶住别人 200 字节的写），而同一个键的两个并发写依然只是"后 `rename` 者赢"。若真需要串行化，那是宿主的队列，不是这个类型。

## 最小用法（可直接复制）

```swift
import AppKitFiles
import Foundation

struct Note: Codable, Equatable {
    var title: String
    var body: String
}

func demo(containerDirectory: URL) async {
    // ① 一个目录就是一座仓库。fsync 默认开；maxObjectBytes 在写之前就拦住超大对象。
    let store = FileStore(
        config: FileStoreConfig(
            rootDirectory: containerDirectory.appendingPathComponent("files", isDirectory: true),
            maxObjectBytes: 8 * 1024 * 1024
        )
    )

    // ② 字节：原子写、键策略、前缀列举
    switch await store.write(Data("raw".utf8), forKey: "exports/raw.bin") {
    case .success:
        break
    case let .failure(error):
        print("write failed: \(error.localizedDescription)")   // 旧值仍在，没有半截文件
        return
    }
    if case let .success(objects) = await store.list(prefix: "exports/") {
        print(objects.map { "\($0.key) (\($0.sizeBytes) bytes)" })
    }
    // 启动时收拾崩溃留下的半截写入（此时确保没有任何写在飞）
    _ = await store.purgeStaleTemporaries()

    // ③ Codable：信封带版本，读旧写新，新版本数据直接拒
    let notes = ObjectStore<Note>(store: store, schemaVersion: 2) { version, payload in
        // v1 的 payload 是 {"name": ...}，迁到 v2 的 {"title": ...}
        guard version == 1,
              let old = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let name = old["name"] as? String
        else { return nil }
        return try? JSONSerialization.data(withJSONObject: ["title": name, "body": ""])
    }
    _ = await notes.write(Note(title: "Recap", body: "all good"), forKey: "notes/recap.json")
    if case let .success(note) = await notes.read(key: "notes/recap.json") {
        print(note.title)
    }

    // ④ 目录迁移：步骤必须幂等，标记只前进
    let migrator = DirectoryMigrator(
        store: store,
        steps: [
            Migration(fromVersion: 1, toVersion: 2) { store in
                _ = await store.move(from: "notes/recap.json", to: "notes/2026/recap.json")
            },
        ]
    )
    if case let .success(version) = await migrator.run() {
        print("directory at version \(version)")
    }
}
```

## 常见坑 / 不要做

- **不要用 `FileManager.replaceItemAt` 换掉 `rename(2)`。** 它要求目标已存在（新键第一次写就失败），而且会建一个可恢复的备份副本——崩在中间时对象旁边会多出一个点文件，那个点文件不是 temp（后缀不匹配），`purgeStaleTemporaries` 也收拾不掉。
- **不要"顺手"把 temp 放到 `FileManager.temporaryDirectory`。** temp 与目标跨卷时 `rename` 退化成 copy+delete，不变量 1、3 一起失效，而且**不会报错**。
- **不要相信"反正 `list` 会过滤"就把键校验放到 `list` 里。** 校验必须在**写路径**上，`list` 只是过滤器。
- **不要在 `read` 里顺手回写迁移结果。** 见不变量 12：那会让只读操作变成不可回退的升级。
- **不要把 `.version` 当成一个普通对象写。** 它是迁移状态，不是数据；`KeyPolicy` 因此在根级保留了它。
- **不要给 `DirectoryMigrator` 写非幂等步骤**（"给每个文件加一行"、"把 A 改名成 B 且 B 存在就报错"）。它会在"上次崩在中间"和"目录比该步骤老"两种情况下对同一批数据再跑一次。
- **不要在 `purgeStaleTemporaries` 里加"只删 N 秒之前的"逻辑**来表达并发安全。它解决不了问题（长写入 > N 秒照样被删），还会让"清理完是干净的"变成不可断言的。正确做法是调用时机。
- **不要在这里加加密/压缩。** 加密是 `AppKitLogKit` 的职责（它有 keypair、AEAD、格式对齐要求），压缩会让 `.tmp` 与目标的大小关系不再可预测。要加密就先加密再 `write`。
- **不要把 `FileStoreError` 改成 `Equatable`。** 两个带 underlying error 的 `.io` 会被判成相等，于是"断言失败原因是哪个错误"的测试永远通过（与 `AppResult.==` 同一个坑）。
- **不要断言 `modifiedAtMillis` 的具体数值。** 文件系统时间戳精度不同（APFS 是纳秒，但 `Data.write` 与 `rename` 之后你看到的是 mtime），测试里只断言 `> 0`。
- **注意 `list(prefix:)` 是字符串前缀**，不是路径前缀：`prefix: "a"` 会连 `"ab/…"` 一起返回。要子树就传 `"a/"`。

### 已知缺口（写在这里，别以为是实现）

- ⚠️ **没有目录项 `fsync`。** `fsyncOnWrite` 只同步文件内容；`rename` 之后没有对父目录 `fsync`，所以断电可能丢掉"重命名"这一步（结果是旧值还在，而不是新值——安全侧失败，但不是"写完就一定在"）。要更强就在 `atomicWrite` 末尾加一次 `open(dir, O_RDONLY)` + `fsync`。
- ⚠️ **没有并发写入的协调**（不变量 17 是设计取舍，不是遗漏）。
- ⚠️ **`move` 不清理空的父目录**，也不跨卷（`rename` 失败即 `.io`）。
- ⚠️ **`MMap`/大文件优化**：`read` 一次性把整个对象读进内存；超过几百 MB 的对象请用 `AppKitDownloadKit` 那种流式接口，不要用这里。

## 测试

```bash
cd ios
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test 2>&1 | grep -E "Test Suite 'AppKitFilesTests"            # 只看本模块
swift test   # 全量跑，按 suite 名 grep "Test Suite 'FileStoreTests'"  —— --filter 在本机工具链上匹配不到任何用例
```

成功判据：`Test Suite 'AppKitFilesTests.xctest' passed`，且 `Executed 42 tests, with 0 failures`。

测试文件与职责（`core-files/ios/Tests/AppKitFilesTests/`）：

| 文件 | 用例数 | 守着什么 |
|---|---|---|
| `KeyPolicyTests` | 6 | 拒绝清单（穿越/控制字符/超长段/临时后缀/保留名）、放行清单（嵌套、CJK、emoji）、按字节而非字符计数、后缀跟随配置 |
| `FileStoreTests` | 18 | 往返与覆盖、原子性（handle 视角 + 并发轮询视角 + temp 同目录）、失败保留旧值且不留 temp、`maxObjectBytes` 先于 IO、`delete` 幂等且不删子树、`read` 缺失、路径穿越"根外什么都没建"、`list` 过滤/排序/排除、`move`、`purge`、Unicode 往返、超长键 = `.invalidKey` |
| `ObjectStoreTests` | 8 | 信封形状、缺钩子的旧版本 = `schemaMismatch`、钩子被调用且收到 payload（不是信封）、钩子拒绝、新版本 = `newerSchema` 且钩子不跑、损坏 payload 的三种形态、注入 encoder/decoder |
| `DirectoryMigratorTests` | 10 | 空目录 = 0、升序全跑、二次运行零执行、部分迁移只跑剩余、抛错停在标记处且下次重试、更高版本拒绝、坏标记不当 0、空步骤表、标记原子写、标记不进 `list` |

**没测到的**（改这些地方要自己补）：

- 真实崩溃（`kill -9` 在 `rename` 前后）的持久性——只测了"崩溃留下的 temp 会被 purge"，没测断电语义。
- `fsyncOnWrite: true` 这条分支（测试统一用 `false` 提速）：`synchronize()` 抛错时的清理路径没人走过。
- `move` 跨卷（`rename` 返回 `EXDEV`）的 `.io` 路径。
- 两个 `FileStore` 实例并发写同一键（"后 rename 者赢"只有推理，没有用例）。
- `ObjectStore` 的 `migrate` 返回**非法 JSON** 的情形（会落到 `.io(DecodingError)`，没有专门用例）。

## 与 Android 的差异

这个模块是刻意 1:1 的，公开面几乎逐项对应（`FileStore`↔`FileStore`、`KeyPolicy`、`ObjectStore`、`DirectoryMigrator`、七个错误 case）。剩下的差异都不是能力差异，而是语言/平台形态：

| # | 差异 | 原因 |
|---|---|---|
| 1 | `FileStore` 是 `final class`（不可变 `config`），方法是 `async`；Android 侧是同名类 + `suspend` 函数，派发到 IO dispatcher | Swift 没有 dispatcher 注入这件事；iOS 侧用不可变状态换"任意线程安全"（不变量 17） |
| 2 | 便捷构造 `FileStore(rootDirectory:)` 是 iOS 独有 | Swift 默认参数已经能省掉大部分噪声，但这是额外的一条便利入口；Android 若没有它，只是签名不同 |
| 3 | `migrationFailed(step:underlying:)` 多带 underlying error | Swift 的惯例是把原始错误保留下来；Android 若只带 step，宿主就丢了原因（**这项建议 Android 跟上**） |
| 4 | 损坏 payload / 编码失败统一落到 `.io(underlying:)`，没有独立的第 8 个 case | 公开错误表刻意固定为七项；代价是"JSON 坏了"与"盘坏了"都叫 `.io`（靠 `underlying is DecodingError` 区分）。**若 Android 加了独立 case，两边要一起改** |
| 5 | 段长度按 **UTF-8 字节**、根级 `.version` 保留名、"空 `temporarySuffix` 回落"三条是实现里写死的判定 | 前两条是 APFS 的事实（`ENAMETOOLONG` = 255 字节），Android 的 ext4 也是 255 字节，所以**两边应取同一口径**；如果 Android 目前按字符算，请以这里为准对齐 |
| 6 | 没有 Hilt provider | `:core-files` 在 Android 有 `core-files-hilt` 吗？iOS 侧不需要：组合根 `FileStore(config:)` 一次，往下传 |
| 7 | `.version` 内容 = 纯十进制、无换行；读取时容忍首尾空白 | 文件是人可能手改的文本；写入永远是最小形式，保证两端一致 |
