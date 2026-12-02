# LogKitDecrypt — 离线解密 `.logkit` 归档的 CLI（product `logkit-decrypt`），**不是库**

> Android 对应：`tools/logkit-decrypt`｜依赖（机检）：`AppKitLogKit`（可执行 target 只给它这一条边）｜谁依赖它：**没有人**——任何库 target 依赖它都会被图脚本判为违规

它不属于任何一层：不是 Tier 0/1/2/3，是**运维工具**。三条规则在 `tools/check-module-graph.swift` 的 `executableTargets` 里机检：

1. 只能依赖 `AppKitLogKit`（外加 `CryptoKit` / `Foundation` 这类系统框架）；
2. **不需要测试 target**（它是靠"真的跑一遍"验证的，见"测试"）；
3. **任何库都不许依赖它**——否则一个支持工具会变成 SDK 的链接期依赖，装进每个宿主的二进制里。

接口与 Android 那张表**逐字对齐**，所以同一份支持 runbook 两个平台通用。⚠️ 实测有三处细微不一致，见"与 Android 的差异"。

## 它做什么 / 不做什么

**做**：

- 读**一个** `.logkit` 文件或**一个目录**（目录下所有 `.logkit`，按文件名排序）。
- 用 PKCS#8 PEM 私钥（或 64 位十六进制标量）解密，逐条记录输出：人类可读格式或 `--json`（每条一行）。
- 报告每个文件的自愈诊断（`resyncs` / `authFailed` / `truncatedTailBytes`）到 stderr。
- `--verify-seq`：断言 `seq` 严格递增且无重复；有空洞只 WARN。
- `--strict`：文件头本身不可用也算失败（默认是跳过该文件继续）。
- 退出码把"密钥不对"、"格式版本不支持"、"seq 不单调"分成不同的值，便于脚本分支。

**不做**：

- 不解密**多媒体/其它格式**：只认 `LKF1`。
- 不修复、不改写归档（它是只读的；`--out` 只影响输出文件）。
- 不联网、不上传、不查 keyID 目录——私钥必须由人提供。
- 不生成密钥对（那是 `tools/logkit-keygen.swift`）。
- 不提供 `--private-key-inline`：私钥不该进 shell history（**刻意不提供**，不是漏了）。
- 不做 `--watch` / 流式跟随。

## 公开 API 速查

这个 target 没有 Swift API（可执行文件）。它的"公开面"就是命令行：

| 参数 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `--private-key <path>` | PKCS#8 PEM 文件，或**64 个十六进制字符**的文件 | 无（必需，或用环境变量） | 不接内联私钥 |
| `LOGKIT_PRIVATE_KEY_FILE` | 环境变量 | — | `--private-key` 缺省时的来源 |
| `--in <path>` | 一个 `.logkit` 文件，或一个目录 | 无（必需） | 目录只收 `*.logkit`，按文件名升序处理 |
| `--out <path>` \| `-` | 输出文件 / 标准输出 | `-`（stdout） | 文件已存在会被**覆盖** |
| `--json` | 开关 | 关 | 每条一行 JSON |
| `--verify-seq` | 开关 | 关 | 断言 seq 严格递增无重复；空洞 WARN |
| `--strict` | 开关 | 关 | 文件头不可用 → 计入失败（退出码 3） |
| `-h` / `--help` | — | — | 打印 usage 到 stdout，退出码 `0` |

**退出码**（与 Android 同一张表）：

| 码 | 含义 | 典型 stderr |
|---|---|---|
| `0` | 正常 | （`--verify-seq` 时另有 `--verify-seq OK: N records, …`） |
| `1` | 用法错误：未知参数、缺 `--in`、找不到私钥、输入里没有 `.logkit` | `missing --private-key (or LOGKIT_PRIVATE_KEY_FILE)` / `no .logkit files found at <path>` |
| `2` | 密钥不匹配（`keyID` 与文件头不符） | `key mismatch (wrong --private-key) for: a.logkit` |
| `3` | 格式版本不支持，或 `--strict` 下文件头不可用 | `unsupported formatVersion for: …` / `unusable header (strict mode) for: …` |
| `4` | `--verify-seq` 断言失败（重复或乱序） | `--verify-seq FAILED: duplicate=true orderedBySeq=true` |

**输出格式**：

人类可读（stdout）：

```
<UTC ISO8601 到毫秒>Z  <V|D|I|W|E>  seq=<n> <tag>/<threadName>: <message>
```

`--json`（stdout，每条一行，`sourceFile` 是文件名）：

```json
{"seq":0,"wallMillis":1700000000001,"elapsedNanos":1000,"threadId":1,"level":1,"tag":"golden","threadName":"main","message":"hello from LKF1","sourceFile":"android-written-lkf1.logkit"}
```

`level` 在 JSON 里是**数字** `0..4`（verbose/debug/info/warning/error），与 Android 一致；人类可读格式里是字母。

## 不变量（改代码前必读）

1. **私钥只从文件读，永不接受内联字符串。** 一条 `--private-key-inline` 会把私钥写进 shell history、CI 日志和进程列表。**不要**"为了方便"加回来。
2. **`seq` 是唯一的全序，输出永远按 `seq` 排序，绝不按时间戳。** 多线程写入时时间戳会乱序（同一个毫秒里两个线程），按时间排会把日志读成错的时间线。Android 工具、两侧的格式文档、这里的 `sourced.sort { $0.record.seq < $1.record.seq }` 是同一条规则。
3. **`--verify-seq` 是全序断言，跨文件也一样。** 汇总所有文件的 `seq` 再判断，**不是**每个文件各判一次。所以：**两个独立归档（各自从 0 开始）一起喂进来，会报 `duplicate=true` 并退出 4——这是正确行为**，不是 bug。想逐个归档校验就一次传一个文件。
4. **空洞（gap）只 WARN，不算失败。** 队列满了会丢**最旧**的记录并在归档里留一条合成 WARN，所以 `seq` 出现空洞是合法状态。把 gap 升级成失败会让正常归档被判成损坏。
5. **重复或乱序 → 退出码 4，且 `--verify-seq OK` 那行不会打印。** 失败时不刷 OK，避免脚本误判。
6. **`keyID` 不匹配是"密钥不对"（2），不是"文件坏了"。** 两者要分开：支持工程师拿到 2 就知道"要换私钥"，拿到 3 才知道"这个文件是更新版本的工具写的"。
7. **格式版本不支持是 3，且不做部分解析。** 不认识的 `formatVersion` 直接判失败——用旧工具硬解新格式，得到的是乱码堆。
8. **`--strict` 只影响"文件头不可用"这一类错误。** 默认（非 strict）会打一行 `<file>: skipped (<error>)` 到 stderr 并继续处理其它文件；strict 下变成退出码 3。**`--strict` 不改单帧认证失败的行为**（那种情况只丢一帧、继续读，由扫描器自己报告 `authFailed=n`）。
9. **PEM 解析是手写的 RFC 5958 走查器，不是通用 ASN.1。** `CryptoKit` 没有 PEM 导入，为了一个按钮引一整个 ASN.1 库不值得。它只接受 `PrivateKeyInfo ::= SEQUENCE { version, AlgorithmIdentifier, OCTET STRING(ECPrivateKey) }` 且标量必须正好 32 字节——其它一律抛用法错误。**不要**把它改成"尽力而为"的解析器：接受一个结构不对的密钥只会在解密阶段变成更难查的失败。
10. **归档里的 `metadata` / `processTag` / `fileSeq` 不参与输出行的排序或过滤。** 工具只按 `seq`；把它们塞进判断会让两个平台的输出不可比。
11. **这个 target 不许有测试 target，也不许被任何库依赖。** 前者是因为"可执行工具的正确性靠真的跑"（图脚本会拒绝给它建 `…Tests` 的期待）；后者见开头三条规则。

## 最小用法（可直接复制）

**A. 唯一"开箱可跑"的例子**——用仓库里那份一次性 golden 私钥解两份 golden 归档：

```bash
cd ios
swift run logkit-decrypt \
  --private-key logkit/fixtures/golden-p256-private-key.pem \
  --in logkit/fixtures/android-written-lkf1.logkit \
  --verify-seq
```

期望输出（stdout 三行，stderr 一行）：

```
2023-11-14T22:13:20.001Z  D  seq=0 golden/main: hello from LKF1
2023-11-14T22:13:20.002Z  W  seq=1 checkout/worker-1: unicode ✓ 中文 émoji 🚀
2023-11-14T22:13:20.003Z  E  seq=2 /: 
--verify-seq OK: 3 records, seq strictly ordered, no duplicates
```

退出码 `0`。同一份私钥对 `logkit/fixtures/ios-written-lkf1.logkit`（iOS 自己写的）同样成立——那两份 fixture 是"两个平台互相能读"的机器证明，见 `../../fixtures/README.md`。

**B. 真的解用户日志**——先有一对自己生成的收件方密钥：

```bash
cd ios
swift tools/logkit-keygen.swift --out-dir ~/.logkit-keys
# 输出里有 keyID / publicKeyBase64，以及 0600 的私钥：
#   ~/.logkit-keys/logkit-recipient-private.pem
# 把打印的两行常量填进 Sources/AppKitLogKit/LogKitConfig.swift → BuiltInRecipientKey，
# 然后重新构建宿主应用（否则归档还是用模板公钥加密的，这把私钥解不开）。
```

之后：

```bash
swift run logkit-decrypt --private-key ~/.logkit-keys/logkit-recipient-private.pem \
  --in ~/Downloads/user-logs --verify-seq
swift run logkit-decrypt --private-key ~/.logkit-keys/logkit-recipient-private.pem \
  --in ~/Downloads/user-logs/logkit-000000000003-...-MyApp.logkit --json > records.jsonl
LOGKIT_PRIVATE_KEY_FILE=~/.logkit-keys/logkit-recipient-private.pem \
  swift run logkit-decrypt --in ~/Downloads/user-logs --out /tmp/decoded.txt
```

**C. 想验证退出码确实分得开**（拿 fixture 就能跑，不需要真日志）：

```bash
cd ios
K=logkit/fixtures/golden-p256-private-key.pem
printf 'deadbeef%.0s' {1..8} > /tmp/wrong.hex

swift run logkit-decrypt --private-key /tmp/wrong.hex --in logkit/fixtures/android-written-lkf1.logkit; echo "→ $?"  # 2
swift run logkit-decrypt --private-key $K --in /tmp/nope.logkit;                                echo "→ $?"  # 1
swift run logkit-decrypt --private-key $K --in logkit/fixtures --verify-seq;                      echo "→ $?"  # 4（两份归档各自从 0 开始）
swift run logkit-decrypt -h >/dev/null;                                                         echo "→ $?"  # 0
```

成功的判据就一句话：**stdout 是记录、stderr 是诊断，退出码告诉你"能不能信这次的输出"**。退出码非 0 时 stdout 仍然是完整可用的记录（工具不会因为退出码而丢弃已解出的内容）。

## 常见坑 / 不要做

- **把整个 `~/Downloads` 扔进去**（Android 和 iOS 的两个归档同时在里头）会得到 `--verify-seq FAILED: duplicate=true` 和退出码 4。这是**正确**行为：两个独立归档的 `seq` 都从 0 开始，`seq` 只在**同一个归档生态**里是全序。要逐档校验就一次传一个文件，或者先按 `fileSeq` 分组。
- **`keyID` 是归档的属性，不是私钥的属性。** 同一个 App 换过收件方公钥之后，**旧归档只能用旧私钥解**。两份私钥都得留着（`logkit-keygen.swift` 的提示也这么说）。
- **模板默认的 `BuiltInRecipientKey` 在 iOS 侧没有配对的私钥可用。** 它是模板公钥，私钥从未入库（生成后丢弃）。所以一份**未改密钥**的 iOS build 写出来的归档，仓库里没有任何私钥能解——这跟 Android 不一样（Android 把 throwaway 私钥签进了 `logkit/android/keys/debug-private-key.pem`，那份**不能**解 iOS 模板归档，实测 keyID 是 `2783815290` vs `3176004453`）。要在 iOS 上调试自己的日志，**必须先跑 `logkit-keygen.swift` 并换掉内置公钥**。
- **别在 UI 线程/主线程上跑它。** 它一次把所有文件的记录读进内存再排序输出；一个几万条记录的归档会占几十 MB。它是 CLI，不是后台任务。
- **别指望它做"部分恢复"以外的修复。** 单帧坏了就丢那一帧并报 `authFailed=1`；文件头坏了整份文件不可用（`--strict` 下变成失败）。没有"猜 header"的模式，也不该有。
- **`--out` 会覆盖已有文件。** 别写 `--out ~/important.txt`。
- **`--json` 里 `level` 是数字**（`0..4`），不是字符串。后端入库时按 `INT` 建列，不要按 `VARCHAR`。
- **别用时间戳排序。** 见不变量 2。想按时间看就按 `wallMillis` 过滤，别重排。
- **它是 `swift run logkit-decrypt`，不是 `swift run LogKitDecrypt`。** product 名是 kebab-case（`logkit-decrypt`），target 名是 `LogKitDecrypt`——`swift run` 认 product。
- **在 macOS 上跑不需要 Xcode 的 XCTest**（它没有测试），但 `swift build` 会连带构建整个包里被依赖的部分；只想快就跑 `swift build --product logkit-decrypt`。

## 测试

**它没有 XCTest target，这是设计而不是遗漏**（图脚本明确不为可执行 target 要求测试，见 `check-module-graph.swift` 的 `executableTargets`）。它靠三种"真的跑"验证：

| 验证方式 | 怎么做 | 期望 |
|---|---|---|
| 双平台互通 | 用 fixture 私钥解 `logkit/fixtures/android-written-lkf1.logkit` 与 `ios-written-lkf1.logkit` | 两份都解出 3 条、字段逐字对（`GoldenVectors` 定义） |
| 退出码 | 见"最小用法 C" | 2 / 1 / 4 / 0 各自对上 |
| 私钥两种表示 | PEM 与 `golden-p256-scalar.hex` 各跑一次 | 输出完全相同、退出码 0 |

跑完 `../../fixtures/README.md` 那套（golden 重生成）之后，**必须**再用这个 CLI 解一遍 iOS 写出来的那份——它是"Swift writer 的输出仍能被独立解码器读"的最后一道人肉检查。

**覆盖空白**（这些都是"没有测试守、只能靠人"的地方）：

- PEM 走查器的错误分支（截断的 DER、错误的 tag、长度字段 >4 字节、标量不是 32 字节）完全没有自动化测试。
- hex 解析的错误分支（63 个字符、含非十六进制字符）没有测试。
- `--strict` 的两种行为（默认 skip 打一行 / strict 退出 3）没有 fixture 覆盖（需要一份头部损坏的归档）。
- `--out` 写文件、`LOGKIT_PRIVATE_KEY_FILE` 环境变量、`-h` 退出码都只由人跑过。

## 与 Android 的差异

**逐字对齐的部分**：参数名与语义、退出码表、`--verify-seq` 的三种结论（OK / WARN gap / FAILED）、`--strict` 的含义、JSON 字段名与 `level` 的类型（数字）、`seq` 全序排序、诊断行的格式（`resyncs=… authFailed=… truncatedTailBytes=…`）。

**实测存在差异的部分**（都不影响"读出来的记录"，但输出/退出码不是字节级一致）：

| 差异 | Android `tools/logkit-decrypt` | iOS `logkit-decrypt` | 影响 |
|---|---|---|---|
| `-h` / `--help` | 解析器不认，落到 `unknown argument` → **退出 1** + usage | 打印 usage 到 stdout → **退出 0** | runbook 里写 `-h` 的脚本在两个平台行为不同 |
| 人类可读时间戳 | `DateTimeFormatter.ISO_INSTANT`：整秒时刻**省略**小数（`…T00:00:01Z`） | 永远 3 位毫秒（`…T00:00:01.000Z`） | 同一归档两份输出 diff 会因整秒记录而不同；人读无影响 |
| JSON 字符串转义 | 只转义 `\\`、`"`、`\n` | 额外转义 `\r` 与 `\t` | 含制表符/回车的 `message`：Android 输出是非法 JSON 字符，iOS 是对的。下游解析器按 iOS 的更宽容 |
| 私钥格式 | 只吃 PKCS#8 PEM（`PemKeyLoader`） | PEM **或** 64 位 hex 标量 | iOS 多一种输入 |
| 非 strict 下的头部不可用 | 静默跳过该文件 | 额外打一行 `<file>: skipped (<error>)` 到 stderr | iOS 更吵（但退出码相同，仍是 0） |

> ⚠️ 上面五条都是"实测发现、未修"，因为对齐任何一条都要同时动两侧工具与 `docs/ios-architecture.md` 的说法。在本文件里标记，等有人真的要字节级对齐时一起处理。

其它结构性差异：

| 方面 | Android | iOS |
|---|---|---|
| 形态 | `tools/logkit-decrypt`（独立 Gradle 模块，`main()`） | `Sources/LogKitDecrypt/main.swift`，SPM **executableTarget** + product `logkit-decrypt` |
| 依赖 | `:logkit` 的 `format` 包（`LogFileDecoder` 是**独立实现**，故意不复用 writer） | `AppKitLogKit` 的 `LogArchiveReader.scan(url:privateKey:)`（writer 之外的**全字段读取面**，为工具新增的 additive API） |
| 加密库 | JCA / BouncyCastle 风格 | `CryptoKit` + 手写 RFC 5958 DER 走查器（`CryptoKit` 没有 PEM 导入） |
| 模板私钥 | throwaway 私钥签进仓库，debug build 的日志可直接解 | 私钥**不入库**，必须先 `logkit-keygen.swift` 换成自己的公钥才有私钥可解 |
| 图约束 | `verifyModuleGraph` 允许工具依赖 `:logkit` 的 format | `executableTargets` 表 + "任何库不许依赖它"的机检 |
