# AppKitIntegrity — 运行时完整性自检：自己的签名还是我签的那个吗、这台设备被动过吗

> Android 对应：`:integritykit`｜依赖（机检）：**无**（零内部依赖）｜谁依赖它：包内无（只有宿主组合根 `import`）

## 定位：这是"提高成本 + 提供信号"，不是安全边界

先把话说死，因为这段话决定了下面每一条设计取舍：

- **它不是安全防线。** iOS 上所有越狱检测都是启发式的：Dopamine / palera1n 这类越狱配一个绕过 tweak 就能让本模块的每一个探针返回"干净"。签名校验也只能看到**当前二进制**这一层——改过的二进制当然会报告它自己没被改过。Apple 自己的加固（AMFI、entitlement 校验、App Attest）是另一层，而且只有服务器一起参与才成立。
- **默认策略是上报，不是阻止。** 本模块**没有**"检测到就退出 / 清数据 / 锁死功能"的默认行为，也不提供这种开关。回什么、报给谁、要不要降级某个功能，是宿主的决定（`IntegrityReport.isCompromised` 只是一个已经很窄的判断）。
- **每个判断都能返回"未知"。** 读不到的签名是 `.unknown`，不是 `.match`；越狱判据没命中是 `.none`，不是"这台设备干净"。"没有坏消息"和"好消息"在本模块里是两件不同的事。
- **iOS 有一个 Android 没有的现实约束：App Store 分发会重签。** 所以签名比对的主模式是**团队标识 + bundle id + `application-identifier` 前缀**，而不是证书 DER 摘要（详见"与 Android 的差异"第 1 条）。证书模式只对企业/内部分发成立。

## 它做什么 / 不做什么

做：

1. 一次调用跑完全部探针：`Integrity.check(_:prober:)` 返回一个 `IntegrityReport`——签名状态、`isDebuggable`、越狱置信度、逐条证据。**不抛、不阻塞、不弹任何东西。**
2. 签名比对有两种现实模式：`.teamIdentifier`（App Store，唯一可用的模式）与 `.certificateDigests`（企业/内部分发）。两种都**必须**带期望 bundle id。
3. 越狱证据：9 个探针 / 9 个 root id，分 `suspicious` / `strong` 两级；报告里还会出现 2 个 `signature_*` id。所有 id 与 Android `:integritykit` 同一套命名（snake_case、按类别粗粒度、闭集）。
4. 系统接缝 `IntegrityProbing`：文件存在性、目录可写性、URL scheme、已加载的 Mach-O 镜像、`fork()`、`isDebuggable`、`signingFacts()`。判定逻辑（事实 → 信号 → 置信度）是**纯函数**，在 macOS 上可全量测试。

不做 / 做不到：

- **不阻止、不退出、不清数据。** 见上。
- **不校验内容完整**（不比对可执行段哈希、不验 receipt、不做 App Attest）。那是另一类工作，且必须服务端参与。
- **不提供 installer identity。** `installerPackageName` 恒 `nil`——iOS 没有 `PackageManager` 那一层（见差异表第 3 条）。
- **不保证"读不到"= 安全。** 沙箱、`LSApplicationQueriesSchemes`、ad-hoc 签名都会让探针静默返回"没有"，本模块只如实上报它看到的东西。
- **不做后台周期性检测。** 没有定时器、没有 `NotificationCenter` 钩子；什么时候跑是宿主的决定。
- **不缓存结果。** 缓存一份签名状态就等于给自己留一条过期数据。
- **没有 `probe_incomplete` 这个 id**（Android 有）。Android 能区分"读不到"和"没有"（`/proc` 读失败会抛），iOS 的沙箱把两者都变成 `false`；在 iOS 上照抄会变成"每台设备永远 suspicious"。这条差异写在"与 Android 的差异"表里。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `SignatureState` | `enum`：`.match` / `.mismatch(actual:expected:)` / `.unknown(reason:)` | 签名比对结论 | **`.unknown` 不是通过**；`mismatch` 的 `actual`/`expected` 是"失败的那一个方面"的取值集合 |
| `SigningExpectation` | `struct`：`bundleIdentifier` + `Requirement` | 期望的签名身份 | bundle id 在两种模式下都**必填**（防同 team 的另一个 app） |
| `SigningExpectation.Requirement` | `.teamIdentifier(String)` / `.certificateDigests(Set<String>)` | 两种现实模式 | 摘要大小写/冒号在构造时归一化 |
| `SigningExpectation.teamIdentifier(_:bundleIdentifier:)` | 便捷构造 | App Store 用这个 | — |
| `SigningExpectation.certificateDigests(_:bundleIdentifier:)` | 便捷构造 | 企业/内部分发用这个 | — |
| `SigningExpectation.incompletenessReason` | `String?` | 期望本身是否可用 | 空的 bundle id / team / 摘要集合 → 非 nil；这是"忘了配"唯一的一处判定 |
| `SigningFacts` | `struct`：`bundleIdentifier` / `teamIdentifier` / `certificateDigests` / `applicationIdentifier` | 从系统读到的身份 | 每个字段都可为 nil / 空 |
| `SigningFacts.normalizeDigest(_:)` | `String -> String` | 摘要归一化 | 小写、去冒号、去空白 |
| `SignatureVerifier.verify(_:against:)` | `(SigningFacts?, SigningExpectation) -> SignatureState` | 纯比对 | 不抛；读不到 → `.unknown` |
| `Integrity.check(_:prober:)` | `(SigningExpectation, IntegrityProbing) -> IntegrityReport` | 一次跑完 | 不抛；`prober` 默认 `SystemIntegrityProber()` |
| `IntegrityReport` | `struct`：`signature` / `isDebuggable` / `installerPackageName` / `rootConfidence` / `signals` | 结果 | `installerPackageName` 恒 nil |
| `IntegrityReport.isCompromised` | `Bool` | "值得当回事"的窄判断 | **只有** `.mismatch` 或 `rootConfidence == .strong` |
| `RootConfidence` | `enum String`：`none` / `suspicious` / `strong` | 越狱证据分级 | rawValue 是跨平台线格式 |
| `IntegritySignal` | `struct`：`id` / `detail` | 一条证据 | `id` 是闭集词汇表，**不许改名**；变量部分在 `detail` |
| `IntegritySignalID` | 11 个 `static let`（9 root + 2 signature） | id 常量表 | 与 Android 同名同义（见下表） |
| `IntegritySignalWeight` | `.suspicious` / `.strong` | 单条证据的权重 | 权重只写在 `JailbreakProbes` 里 |
| `JailbreakProbes.all` | `[Probe]` | **检测策略本体**（id + 证据 + 权重） | 加减/改判据只改这张表 |
| `JailbreakProbes.weight(of:)` | `String -> IntegritySignalWeight?` | 查权重 | 未知 id 返回 `nil` → **不计入**置信度（与 Android 同规则） |
| `JailbreakEvaluator.signals(for:)` | `IntegrityObservation -> [IntegritySignal]` | 事实 → 证据（纯） | 每个探针最多一条；按表序输出 |
| `JailbreakEvaluator.confidence(for:)` | `[IntegritySignal] -> RootConfidence` | 证据 → 分级（纯） | 一条 strong 就够；词汇表外的 id 不计 |
| `IntegrityObservation` | `struct`（事实快照） | 纯逻辑的输入 | 与系统读数的唯一边界 |
| `IntegrityObservation.collect(using:)` | `(some IntegrityProbing) -> IntegrityObservation` | 唯一"问系统"的地方 | 按 `JailbreakProbes.all` 循环，新增探针不用改它 |
| `IntegrityProbing` | `protocol ... : Sendable`，7 个同步方法 | 系统接缝 | 全部返回 `Bool` / `?`，**不许抛、不许挂** |
| `SystemIntegrityProber` | `struct`，`init()` | 生产实现 | 无状态，可全局一份；**测试里不要用**（见"常见坑"） |

## 信号词汇表（id / 权重 / 为什么是这个权重）

| id | 权重 | 触发条件 | 理由（干净设备能不能出现） |
|---|---|---|---|
| `jailbreak_path` | suspicious | Cydia/Sileo 目录、`/private/var/lib/apt`、`/var/jb`（rootless）、`/usr/sbin/sshd`、`/bin/bash`、`MobileSubstrate.dylib` 任一存在 | 越狱过又恢复了的手机会留下这类残留；且沙箱下大概率**看不到**，所以它是假阴性机器，只有命中时才有信息量 |
| `frida_path` | suspicious | `/usr/sbin/frida-server` 存在 | 与 Android 同名：Frida 装在盘上 ≠ 注入进本进程（后者才是 `maps_frida`） |
| `jailbreak_url_scheme` | suspicious | `cydia` / `sileo` / `zbra` / `filza` / `activator` 任一可打开 | iOS 独有探针；`canOpenURL` 只在宿主列了 `LSApplicationQueriesSchemes` 时才回答，不列就恒阴性 |
| `system_writable` | strong | `/` 或 `/private/etc` 可写 | 沙箱不允许。能写就说明规则已经被改过 |
| `maps_frida` | strong | `_dyld` 镜像里出现 `frida`（大小写不敏感） | 只有注入才会出现在**本进程**的镜像表里 |
| `maps_substrate` | strong | 同上，`substrate` | Cydia Substrate 注入 |
| `maps_substitute` | strong | 同上，`substitute` | Substitute（`libsubstitute`）注入 |
| `maps_ellekit` | strong | 同上，`ellekit` | rootless 时代的 Substrate 替代品（Dopamine / palera1n） |
| `fork_succeeded` | strong | `fork()` 报成功 | 沙箱本应 `EPERM`；只在真机试（模拟器/macOS 上恒 `false`，否则每台干净机器都是 strong） |
| `signature_mismatch` | （不计入 root） | 身份可读且与期望不符 | 由 `Integrity` 产出；它是"确定的事实"，但不属于"设备越狱"这个判断 |
| `signature_unknown` | （不计入 root） | 身份读不到 | 让它出现在 `signals` 里，否则"我们读不到"在上报里完全不可见 |

一条 `strong` 就足以把 `rootConfidence` 抬到 `strong`；`suspicious` 再多也只是 `suspicious`。

## 不变量（改代码前必读 · 违反会怎样）

1. **`.unknown` 永远不会变成 `.match`。** 读不到签名、读不到 team、期望没配全、证书集合为空——四条路径全部返回 `.unknown`。
   **违反会怎样**：所有 ad-hoc / 模拟器 / 企业未配证书的构建都"等于"通过，这个模块就只剩一条假的绿灯。变异测试（把不可读的 team 改回 `.match`）会让 `testUnreadableTeamIdentifierIsUnknownNotMatch` 立刻变红。

2. **期望的 bundle id 在两种模式下都是必填的。**
   **违反会怎样**：只比 team 时，同 team 的另一个 app（哪怕是别人拿你的 entitlement 拼的壳）也是 `.match`——这正好是"签名替换"这类攻击的形状。

3. **`incompletenessReason` 是"期望是否可用"的唯一判定点。** `SignatureVerifier` 不再自己写第二份规则（不各自判 `isEmpty`）。
   **违反会怎样**：两处规则一分叉就会出现"构造出 `.unknown`、比对却按空 team 走下去"的组合，任何测试都抓不住（`AppKitPermissionKit` 的缺失默认值就是这条坑的原始案例）。变异测试（让 `incompletenessReason` 恒 nil）会让 5 个用例变红。

4. **两种签名模式的顺序固定：bundle id → team → 证书。一次只报一个失败的方面。**
   **违反会怎样**：把三个值域混进同一个 `Set` 会让 detail 行变成一堆无法阅读的字符串；而不判 bundle id 则是第 2 条。

5. **`application-identifier` 存在时，它的前缀必须等于期望 team。**
   这条是 App Store 场景的"双证"：签名可能被重签，但 entitlement 前缀仍应指向同一个 team，两边不一致就说明二进制被改写而不是被重建。
   **违反会怎样**：留下一个能够绕过 team 比对的缺口，而且不会表现在任何一处日志里。变异测试（跳过这条交叉校验）会让 `testApplicationIdentifierPrefixDisagreementIsAMismatch` 变红。

6. **口径固定：`suspicious` = 干净设备也可能出现的证据；`strong` = 未改动的沙箱不可能产生的证据。**
   **违反会怎样**：把"磁盘上有个 Cydia 目录"升成 strong，会让每个"越狱过又恢复了"的用户被判成篡改；反过来把注入镜像降成 suspicious，就是让最强的一条证据不参与决策。变异测试（把 `fork` 降级）会让 2 个用例变红。

7. **一条证据 id 对应一个类别，不是一条路径。** `jailbreak_path` 覆盖 7 条路径但只产出一条信号，`detail` 说清是哪条（表序第一个命中的）。
   **违反会怎样**：一台装了三样东西的设备上报三行同 id 的信号，dashboard 基数被无意义地放大；而且"设备有越狱痕迹"这件事本身已经说完了。变异测试（改成每路径一条）会让 2 个用例变红。

8. **词汇表外的 id 不计入置信度。**
   **违反会怎样**：未来版本新增一个 id 时，旧版本会把它当可疑证据（或更糟，当强证据），等于让一条没人 review 过的字符串篡改结论。变异测试（未知 id 升成 suspicious）会让 `testAnIdOutsideTheVocabularyContributesNothing` 变红。

9. **`signals` 里有两个家族：`signature_*` 在前（确定的事实），root 证据随后（表序）。`rootConfidence` 只由 root 那一半推出。**
   **违反会怎样**：把签名问题算进"设备越狱"，两个数字同时失真——宿主拿 rootConfidence 做灰度或客服判断时会得出错误结论。变异测试（mismatch 不产出信号）会让 3 个用例变红。

10. **`isCompromised` 只认 `.mismatch` 与 `strong`，不认 `.unknown`。**
    **违反会怎样**：所有模拟器 / ad-hoc 构建都会被报成"被篡改"，于是宿主学会忽略这个字段，真正的 mismatch 也一起被忽略。变异测试（把 `.unknown` 也算篡改）会让 2 个用例变红。

11. **`isDebuggable` 只是提示，不参与 `isCompromised`。** debug 构建不是篡改。
    **违反会怎样**：每个开发者的本地构建都是"被入侵"。

12. **`SystemIntegrityProber` 是唯一碰系统的类型，且它只能依赖 Security / CryptoKit / MachO / UIKit。**
    **违反会怎样**：`_dyld` / 签名解析一旦漏进 `JailbreakEvaluator`，整个包在 macOS 宿主上就编不过，`swift test` 全红，"决策表可离线测"这条路当场断掉。

13. **`fork()` 只在真机上试，模拟器/macOS 上恒 `false`。**
    **违反会怎样**：macOS 与模拟器上 `fork()` 本来就成功，探针会把每台干净机器判成 `strong`。

14. **请求系统事实的探针必须能在主线程之外安全调用；`canOpenURL` 不是。**
    `SystemIntegrityProber.canOpen` 在非主线程直接返回 `false`（诚实回答"我没法问"），不排队、不阻塞、不 `DispatchQueue.main.sync`（那会死锁）。
    **违反会怎样**：从启动期的后台任务里跑自检 → 数据竞争 + 随机 false positive。

## 最小用法（可直接复制）

```swift
import AppKitIntegrity

// ① 期望值：App Store 分发用 team，企业/内部分发才用证书摘要。
//    bundle id 两边都必填 —— 它防的是"同 team 的另一个 app"。
let expectation: SigningExpectation = .teamIdentifier(
    "ABCDE12345",                       // 开发者账号的 Team ID
    bundleIdentifier: "com.example.app" // 必须与 CFBundleIdentifier 一致
)

// ② 跑一次。同步、不抛、不弹框；可以放在启动、回前台、或某个敏感操作之前。
let report = Integrity.check(expectation)

// ③ 先看签名（这是唯一"能证明"的那一维），再看越狱证据（这是分级的）。
switch report.signature {
case .match:
    break
case let .mismatch(actual, expected):
    // 身份被改过：这是可以作为事故处理的情况，把 actual/expected 一起上报。
    print("signature mismatch actual=\(actual) expected=\(expected)")
case let .unknown(reason):
    // 读不到 ≠ 通过。模拟器、ad-hoc 构建、宿主进程都会走到这里。
    // 别把它当失败，也别把它当成功——原样上报，别做安全决定。
    print("signature unknown: \(reason)")
}

if report.rootConfidence == .strong {
    // 强证据：进程内被注入、系统目录可写、或者沙箱允许 fork。
    // 那就不是"这台设备可能越狱"，而是"这个进程已经不干净了"。
    print("strong jailbreak evidence: \(report.signals.map(\.id))")
}

if report.isCompromised {
    // 宿主自己的策略：降级、要求重新登录、只上报、或什么都不做。本模块不替你决定。
    telemetry.event("integrity_compromised", [
        "signature": "\(report.signature)",
        "root": report.rootConfidence.rawValue,
        "signals": report.signals.map(\.id).joined(separator: ","),
    ])
}
```

想只测决策逻辑（完全不碰系统，测试里就该这么写）：

```swift
struct SilentProber: IntegrityProbing {
    func fileExists(_ path: String) -> Bool { false }
    func canWrite(toPath path: String) -> Bool { false }
    func canOpen(urlScheme scheme: String) -> Bool { false }
    func loadedImagePaths() -> [String] { [] }
    func forkSucceeds() -> Bool { false }
    func isDebuggable() -> Bool { false }
    func signingFacts() -> SigningFacts? {
        SigningFacts(bundleIdentifier: "com.example.app", teamIdentifier: "ABCDE12345")
    }
}

precondition(Integrity.check(expectation, prober: SilentProber()).signature == .match)
```

## 常见坑 / 不要做

- **不要用证书摘要做 App Store 构建的期望值。** 商店会重签，用户设备上一定是 Apple 的证书——每一台都 `.mismatch`。企业/MDM 分发才用 `.certificateDigests`。
- **不要因为 `.unknown` 就"重试到 match"。** 重试不会让 ad-hoc 构建长出团队标识；只会把一次性问题变成一个循环。
- **不要把 `rootConfidence == .none` 读成"设备干净"。** 它只说明"我看到的这些都没命中"，而沙箱让本模块看不到大部分东西。
- **不要给越狱检测加"检测到就退出/清库"的默认行为。** 误报的代价是删掉用户真实数据；这种决定只能由宿主基于自己的业务风险做，而且要有上报兜底。
- **不要指望 `canOpenURL` 给出阴性结论。** 不在 `LSApplicationQueriesSchemes` 里的 scheme 恒返回 `false`——这是设计好的隐私限制。要它工作就得在 `Info.plist` 里列出来（最多 50 个，且会泄露你的检测意图）。
- **不要在测试里用 `SystemIntegrityProber` 断言"干净"。** 在 macOS 宿主上 `/bin/bash` 真实存在（`jailbreak_path` 会命中），在 CI 容器里 `/usr/sbin/sshd` 也可能存在——那不是 bug，是探针表在非 iOS 环境下的正常表现。测试只用 `FakeIntegrityProber`。**demo 行同理**：模拟器上的 app 看到的是宿主 macOS 的文件系统，所以那一行会稳定报 `root=suspicious` + 1 条 `jailbreak_path`（来自 `/bin/bash`）；这也是"模拟器不能证明越狱判据"的具体样子。
- **不要在后台线程调 `Integrity.check` 然后指望 scheme 探针有结果。** 它返回 `false`（见不变量 14）。要么在主线程跑，要么接受 scheme 那一档没有信号。
- **不要改名 `IntegritySignalID` 里已经发布的字符串。** 它是跟 Android 共享的线格式；改一次就等于让两侧 dashboard 各数一半。
- **不要用 `SecTaskCopyValueForEntitlement` / `SecCodeCopySelf` 读 iOS 的签名。** 两者都是 **macOS-only**（2026-12 实测：iOS 目标里 `cannot find type 'SecCode' in scope`、`cannot find 'SecTaskCreateFromSelf' in scope`）。iOS 侧的接缝是 Mach-O：模拟器构建有 `__TEXT,__entitlements` 段，真机/商店构建要解析 `LC_CODE_SIGNATURE` 里的 `CSSLOT_ENTITLEMENTS` blob（`SystemIntegrityProber` 里那两条路径）。
- **不要为了让 demo 的签名行变成 `.match` 而去手工 `codesign --entitlements` 那个模拟器 `.app`。** 2026-12 实测：对手工拼出来的模拟器 `.app` 重新签名并加**任何** entitlement（哪怕只有 `get-task-allow`）都会让 `simctl launch` 失败（`FBSOpenApplicationServiceErrorDomain` / "No such process"），而同一个包不重新签名就能正常启动。Xcode 自己的模拟器签名**已经**把 app 的 entitlements 写进二进制里的 `__TEXT,__entitlements` 段（真实 team id + `application-identifier` 都在里面，尽管 `codesign -d --entitlements` 显示为空——签名本身是 ad-hoc，没有 entitlements blob），所以什么都不用加：demo 行在配了开发者账号的机器上本来就能读到真 team 并报 `.match`。

## 测试

```bash
cd ios
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test 2>&1 | awk '/AppKitIntegrityTests.xctest/{f=1} f' | grep -E "Test Suite|Executed"
# ⚠️ 不要用 --filter：本机工具链上它匹配不到任何用例（"Executed 0 tests" 且退出 0）。
# ⚠️ 也不要只 grep "Executed N tests, with 0 failures"：其它 bundle 的行会混进来，必须先把输出
#    截到本 bundle（上面那条 awk），否则一个失败用例会被别的 bundle 的绿行盖住（这个坑真的踩过）。
```

成功判据：`AppKitIntegrityTests.xctest` 的 `Executed 64 tests, with 0 failures`。六个 suite：

| Suite | 数量 | 守着什么 |
|---|---|---|
| `SignatureVerifierTests` | 14 | team 模式匹配/不匹配、bundle id 不匹配即 mismatch、大小写归一、不可读 team → `.unknown`、`application-identifier` 前缀不一致 → mismatch、证书模式取交集、无证书 → `.unknown`、`nil` facts → `.unknown`、摘要归一化 |
| `SigningExpectationTests` | 9 | 空/纯空白 bundle id、空 team、空摘要集合都判"不完整"；不完整期望即使事实全对也是 `.unknown`；摘要构造期归一化 |
| `JailbreakEvaluatorTests` | 20 | 每个探针的判据与权重、粗粒度（多路径/多 scheme 仍只一条信号）、一条 strong 压过多条 suspicious、信号顺序=表序、无关镜像不误报、大小写不敏感、词汇表外 id 不计入、id 唯一/非空/与 `IntegritySignalID` 一一对应、`signature_*` 不是 root 信号、`RootConfidence` 线格式稳定 |
| `IntegrityObservationTests` | 3 | `collect` 真的问了表里每一个候选路径/可写目录/scheme、只记录阳性答案、表外路径不会进快照 |
| `IntegrityCheckTests` | 12 | 报告逐字段透传、`signature_*` 家族的出现时机（match 无、mismatch/unknown 有）、签名信号不动 `rootConfidence`、`isCompromised` 只在 mismatch/strong、debuggable 不算篡改、两家族顺序 |
| `SystemIntegrityProberTests` | 6 | 真实系统上的近乎纯函数部分：未知 scheme 恒 false、非真机 `fork` 恒 false、存在/不存在路径、可写性探针要求目录存在、`_dyld` 列表非空且含测试 bundle、签名读数不崩 |

**这些测试是被证明过的，不是被相信的。** 每条规则都做了"改坏 → 变红 → 还原"：

| 变异 | 变红的用例 |
|---|---|
| 不可读的 team 当成 `.match` | `testUnreadableTeamIdentifierIsUnknownNotMatch` |
| 跳过 `application-identifier` 前缀交叉校验 | `testApplicationIdentifierPrefixDisagreementIsAMismatch` |
| `incompletenessReason` 恒 nil | 5 个（空 bundle id / 空白 bundle id / 空 team / 空摘要 / 不完整期望仍要 `.unknown`） |
| `fork` 的权重从 strong 降成 suspicious | `testSuccessfulForkIsStrong`、`testStrongEvidenceCompromises` |
| `confidence` 永不升级到 strong | 7 个（四个 strong 判据 + 一条压多条 + 报告透传 + isCompromised） |
| `isCompromised` 把 `.unknown` 也算篡改 | `testUnknownSignatureAloneDoesNotCompromise`、`testAnIncompleteExpectationIsUnknownAndNotCompromised` |
| `mismatch` 不再产出 `signature_mismatch` 信号 | `testAMismatchEmitsTheSignatureMismatchSignal`、`testAPartiallyTamperedDeviceStillReportsBothHalves` |
| 词汇表外的 id 升成 `suspicious` | `testAnIdOutsideTheVocabularyContributesNothing` |
| 信号按路径而非按类别产出 | `testSeveralJailbreakPathsStillProduceOneSignal`、`testOneStrongIndicatorOutranksManySuspiciousOnes` |

**覆盖缺口（不许用假测试填）**：

1. **真实签名读数没有自动化测试。** `SystemIntegrityProber.signingFacts()` 在 macOS 测试宿主上读到的是 xctest runner 自己的签名（可能无 team、无证书）；真实 team 的完整读数只在**装了开发者签名的 app**（模拟器 demo 或真机）里出现，而单元测试不能依赖跑测试的机器配了哪个账号。`SystemIntegrityProberTests` 只断言"不崩、有 facts 就一定有 bundle id"，完整性由 demo 行补。
2. **`canOpenURL` 的阳性分支没测过。** 需要一台真的注册了 `cydia://` 的越狱设备，或在宿主 `Info.plist` 里列 scheme 并装一个假 app。只测了阴性路径。
3. **`fork()` 的真机分支没跑过。** 真机未越狱应 `-1 EPERM`；越狱设备应返回成功并让子进程立刻 `_exit(0)`。macOS/模拟器上只能断言"恒 false"。
4. **`_dyld` 注入检测需要越狱设备 + Frida/Substrate 才能看到阳性。** 现在只验证了"正常镜像不误报"。
5. **`LC_CODE_SIGNATURE` 解析没有真实输入。** 模拟器构建走的是 `__TEXT,__entitlements` 那条路径（实测有 0x10c 字节的真实 entitlements），真机那条（SuperBlob → `CSSLOT_ENTITLEMENTS`）只有设备构建才有；现在的保护是"magic + 长度全对才用，否则返回空 → `.unknown`"，方向是安全的（不会变成 `.match`）。
6. **`embedded.mobileprovision` 解析没有真实输入。** 宿主机上只有那份 P-256 fixture 用的 PEM，没有签名过的 profile。因此 `.certificateDigests` 模式在真机/企业内部包上才有实测机会。

**demo 行的实测结果（2026-12，本机）**：`signature=match root=suspicious signals=1 identity=readable`。
- `identity=readable` 来自 Xcode 写进 `__TEXT,__entitlements` 的真实 team id（`87K75YWRC3`）与 `application-identifier`（`87K75YWRC3.demo.SanatoDemo`），所以那一行真的在跑**端到端**的 `.match`。
- 同一行还断言：错误的 bundle id 必须 `.mismatch`（证明比对用的是真实读数）、不完整期望必须 `.unknown`、`rootConfidence` 与纯函数重算一致、`installerPackageName` 恒 nil、`isCompromised` 只由 mismatch/strong 触发。
- `root=suspicious` + 1 条 `jailbreak_path` 是**预期噪声**：模拟器里的 app 看到宿主 macOS 的文件系统，`/bin/bash` 存在。换一台没配开发者账号的机器时，这一行会退化成 `identity=ad-hoc/unknown` + `signature=unknown`，断言同样成立（两种分支都在代码里）。

**模拟器/真机配方（覆盖缺口 1–5）**：

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
# 真机（有开发者账号时）：团队标识与证书都是真的，signingFacts() 第一次有全部字段
xcodebuild test -scheme "SanatoAppKit-Package" \
  -destination 'platform=iOS,name=<你的设备>' -derivedDataPath /tmp/iosbuild

# 模拟器（ad-hoc）：只验证"不崩 + .unknown + 越狱证据为 none"
xcrun simctl boot "iPhone 17"
```

越狱设备上的人工核对清单：装一个 Frida gadget → 期望 `rootConfidence == .strong` 且 `signals` 含 `maps_frida`；`/var/jb` 存在（rootless）→ 期望 `suspicious` + `jailbreak_path`；两者都在 → 仍是 `strong`（一条压多条）。

## 与 Android 的差异

| # | Android `:integritykit` | iOS `AppKitIntegrity` | 为什么必须不同 |
|---|---|---|---|
| 1 | 签名比对 = 比对**签名证书的 SHA-256**（APK 经分发仍保留证书） | 主模式是 **team id + bundle id + `application-identifier` 前缀**；证书摘要模式只对企业/内部分发成立 | **App Store 会用 Apple 的证书重签你的 app**。照抄证书比对 = 每一台 App Store 设备都 `.mismatch`。这是与 Android 语义差别最大的一条，API 用 `SigningExpectation.Requirement` 的两个 case 把这个现实直接表达出来，而不是假装两边等价 |
| 2 | 签名读数走 `PackageManager.getPackageInfo(..., GET_SIGNING_CERTIFICATES)` | 没有任何 API：iOS 上 `SecCode`/`SecTask` 都是 macOS-only，只能读**自己二进制里**的东西（`__TEXT,__entitlements` 段，或 `LC_CODE_SIGNATURE` 的 entitlements blob）；证书来自 `embedded.mobileprovision`（商店构建没有） | 平台能力差异；见"常见坑"那条实测报错 |
| 3 | `installerPackageName` 是真实值（`com.android.vending` / `adb` / 包管理器） | **恒 `nil`** | iOS 没有安装器身份这一层：App Store / TestFlight / 企业分发在运行期不可查（receipt 只指向商店，App Store 构建也不带 embedded profile）。字段保留是为了让移植 Android 代码的宿主编译通过并读到这条注释，而不是为了编一个值 |
| 4 | 越狱信号：`su_binary`/`su_executable`、`magisk_*`、`xposed_*`、`ro.debuggable`、`ro.secure`、`build_tags_test_keys`、`build_type_non_release`、`maps_*` | 换成 iOS 的对应物：`jailbreak_path`（Cydia/Sileo/apt/`/var/jb`/`sshd`/`bash`/MobileSubstrate）、`frida_path`、`jailbreak_url_scheme`、`system_writable`、`maps_frida`/`maps_substrate`/`maps_substitute`/`maps_ellekit`、`fork_succeeded` | 两个平台的越狱形态不同；**共享的 id 保持同名同义**（`frida_path`、`system_writable`、`maps_frida`、`signature_mismatch`、`signature_unknown`），平台独有的按同一命名规范新增 |
| 5 | `probe_incomplete`：读不到就是 `suspicious`（fail-closed） | **没有这个 id** | Android 的 `/proc`、`getprop` 能区分"读不到"和"没有"；iOS 的沙箱把两者都变 `false`，照抄会让每台设备永远 `suspicious`。签名那一半仍然 fail-closed（`.unknown`） |
| 6 | `canOpenURL` 等价物是 `PackageManager.queryIntentActivities`，可以自由探测 | `canOpenURL` 只对 `LSApplicationQueriesSchemes` 里列出的 scheme 生效，上限 50 条 | iOS 的隐私限制；结果是在 iOS 上更容易给"阴性"（假阴性，不是假阳性） |
| 7 | `su -c id`、`Runtime.exec` 在 Android 上本来就能用，一般不作为强证据 | **`fork()` 成功是 strong**：沙箱本应 `EPERM` | 沙箱语义不同；同时这是最容易在非真机环境误报的一条，所以只在 `#if os(iOS) && !simulator` 下运行 |
| 8 | 报告形状 `IntegrityReport(signature, isDebuggable, installerPackageName, rootConfidence, signals)` + `isCompromised`；`signals` = `signature_*` 家族 + root 家族，`rootConfidence` 只由 root 家族推出 | **完全同名同义**（Swift 习惯的形状：`enum` + `struct` + `static func`） | 这是两个平台唯一需要逐字对齐的部分：宿主可能把两侧的上报合到一张表里 |
| 9 | 越狱证据分级 `None/Suspicious/Strong` | `none/suspicious/strong`（rawValue 相同） | 同上 |
| 10 | 探针签名带 `Context`（要 `PackageManager`） | 无宿主对象，全部走 `IntegrityProbing` 协议 | iOS 侧不需要 context；注入协议让判定逻辑可离线测，Android 侧的 `SystemProber` 是同一思路 |

差异如何被收进文档：第 1 条在 `SigningExpectation` 的类型注释里（两种模式的取舍）、在 `SignatureVerifier` 的类型注释里（为什么不能照抄证书）、在本表第 1 行、以及 `docs/ios-usage.md` 第 12 节的接入片段里各写了一遍——因为这个坑的代价是"上线后每台设备都报警"或"整个检查静默失效"，只写一处一定会被漏读。
