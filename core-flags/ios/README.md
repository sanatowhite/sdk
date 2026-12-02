# AppKitFlags — 功能开关 / 远程配置：`Flag<T>` + 四层优先级 + 单飞刷新

> Android 对应：`:core-flags`｜依赖（机检）：`AppKitCommon`（为了 `AppResult`）｜谁依赖它：宿主组合根（包里目前没有消费者；`AppKitFiles` **不是**它的依赖，见不变量 2）

## 它做什么 / 不做什么

做五件事：

1. `FlagValue` —— 层里存的原始值，只有 `.bool` / `.int` / `.string` 三种。
2. `Flag<T>` + 四个工厂 `boolFlag` / `intFlag` / `stringFlag` / `enumFlag` —— 宿主**声明成属性**的开关定义（id、默认值、说明、类型化解码器）。**没有注册表**。
3. `FlagSource` / `FlagCache` —— 两个宿主要实现的协议：远端那一半（`fetch()`）与持久化那一半（`read()`/`write()`）。模块自己不碰网络、不碰磁盘。
4. `Flags` —— 解析器：`value(_:)` 按 **localOverride（仅 debug）> remote > cache > default** 取值；`observe()` 吐整张有效表；`refresh()` / `refreshIfStale()` 拉远端并落缓存；`setLocalOverride`/`clear*` 是 debug 覆盖层。
5. `InMemoryFlagCache` —— 空壳缓存，让 `Flags(source: mySource)` 这么一句就能构造。

**不做**：

- **不做 A/B 分桶、实验分组、命中规则引擎、用户定向。** 那是 vendor（Firebase Remote Config / 自家后端）的职责；这一层只回答"这个 id 现在是什么值"。
- **不引入任何 vendor SDK。** `FlagSource` 是协议，Firebase 适配器写在宿主组合根（见"最小用法"）。理由与 `AppKitUpdateChecker` 只有一个 `ConfigFetcher` 协议相同：一个依赖会把 SDK 推给每个消费方，包括用自家后端的那一半。
- **不依赖 `AppKitFiles` / `UserDefaults` / Keychain。** 缓存实现由宿主传入（见不变量 2）。
- **不做"全局可变注册表"。** 见不变量 1。
- **不读系统时钟以外的全局状态**：时钟是注入的 `now`（epoch 毫秒）。
- **不把"陷阱"当失败处理。** `FlagSource.fetch()` 没有 `throws`；宿主实现里若真的 `fatalError`/强解包崩了，那就是进程崩溃，本模块不负责也不测试（见"测试"的覆盖缺口）。
- **release 构建里没有 debug 覆盖层的绑定。** 见不变量 7。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `FlagValue` | `enum FlagValue: Equatable, Hashable, Sendable { case bool(Bool); case int(Int); case string(String) }` | 层里的原始值 | 只有三种 case；枚举走 `.string`；`.double`/`.json` 不许加 |
| `FlagValue.typeName` | `var typeName: String` | 诊断用（`"Bool"`/`"Int"`/`"String"`） | 不参与取值 |
| `Flag<T>` | `struct`：`id`/`defaultValue`/`description`（`let`）+ 内部 `decode` | 开关声明 | **`init` 是 `internal`**：只能用工厂构造，保证解码器与 `T` 匹配 |
| `boolFlag` | `func boolFlag(_ id: String, defaultValue: Bool = false, description: String) -> Flag<Bool>` | 布尔开关 | 层里是 `.int`/`.string` = 类型错配，**不强制转换** |
| `intFlag` | `func intFlag(_ id: String, defaultValue: Int = 0, description: String) -> Flag<Int>` | 整数开关 | 没有 `.double` |
| `stringFlag` | `func stringFlag(_ id: String, defaultValue: String = "", description: String) -> Flag<String>` | 字符串开关 | 空串是值，不是"缺省" |
| `enumFlag` | `func enumFlag<E: RawRepresentable>(_ id: String, defaultValue: E, description: String) -> Flag<E> where E.RawValue == String` | 枚举开关 | 未知 rawValue → **默认值**（不抛、不崩、不再往下找） |
| `FlagSource` | `protocol FlagSource: Sendable { func fetch() async -> AppResult<[String: FlagValue]> }` | 远端那一半 | 永不 `throw`；错误实例原样放进 `.failure`；单 flag 类型不匹配**不是** `fetch` 的错误 |
| `FlagCache` | `protocol FlagCache: Sendable { func read() async -> [String: FlagValue]; func write(_ values: [String: FlagValue]) async }` | 持久化那一半 | `read` 不许返回半张表；`write` 一次收到整张表（原子写） |
| `InMemoryFlagCache` | `init(_ values: [String: FlagValue] = [:])`、`var snapshot: [String: FlagValue]` | 空壳缓存 | 跨启动什么都不记得 |
| `Flags` | `final class Flags: @unchecked Sendable` | 解析器 | 一个进程一个，组合根建一次往下传 |
| `Flags.init` | `init(source: FlagSource? = nil, cache: FlagCache = InMemoryFlagCache(), config: FlagsConfig = FlagsConfig(), now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) })` | 构造 | `source == nil` = 永不拉远端（合法配置）；`init` **是同步的**，缓存由 `loadCache()` / `refresh()` 读 |
| `.config` | `let config: FlagsConfig` | 只读策略快照 | 中途不可变 |
| `.value(_:)` | `func value<T>(_ flag: Flag<T>) -> T` | 取值 | **同步、永不失败**；错配的层被跳过并记诊断 |
| `.observe()` | `func observe() -> AsyncStream<[String: FlagValue]>` | 订阅有效表 | **第一条立刻是当前表**；刷新失败不发；覆盖层变化会发 |
| `.loadCache()` | `@discardableResult func loadCache() async -> [String: FlagValue]` | 把宿主缓存读进 `cache` 层 | 永不失败（读不到 = 空表） |
| `.refresh()` | `func refresh() async -> AppResult<RefreshOutcome>` | 拉远端 + 落缓存 | **失败不动任何层**；并发**单飞**；无 source 时 `.success(updated: false)` |
| `.refreshIfStale()` | `func refreshIfStale() async -> AppResult<RefreshOutcome>` | 带节流的刷新 | 窗口内 `.success(updated: false)`；**时钟回拨仍刷新** |
| `.setLocalOverride` | `@discardableResult func setLocalOverride(id: String, value: FlagValue) -> AppResult<Void>` | 写 debug 覆盖 | 未启用 → `.failure(FlagsError(.overridesDisabled))` 且**什么都不改** |
| `.clearLocalOverride` | `@discardableResult func clearLocalOverride(id: String) -> AppResult<Void>` | 清一个覆盖 | 同上；清不存在的 id 也返回 `.success` |
| `.clearAllLocalOverrides` | `@discardableResult func clearAllLocalOverrides() -> AppResult<Void>` | 清全部覆盖 | 同上 |
| `.describeOverrides()` | `func describeOverrides() -> [String: FlagValue]` | debug 屏渲染"哪些被覆盖了" | 不门控（空表无害） |
| `.recordedDiagnostics()` | `func recordedDiagnostics() -> [FlagDiagnostic]` | 记录下来的"这层的值这个 build 用不了" | 按 `(id, origin, received, reason)` 去重，上限 64 条 |
| `Layer` | `enum Layer: Equatable, Sendable { case remote, cache, defaults }` | 快照来源 | **只有三态**；刷新不可能返回 `.localOverride` |
| `RefreshOutcome` | `struct { updated: Bool; layer: Layer; fetchedAtMillis: Int64 }` | 刷新结果 | `updated` = **有效表**变了；`fetchedAtMillis == 0` 表示本进程从未成功拉过 |
| `FlagsConfig` | `struct { var debugOverridesEnabled: Bool = false; var minimumRefreshIntervalMillis: Int64 = 0 }` | 策略 | `0` = 不节流（只约束 `refreshIfStale`） |
| `FlagOrigin` | `enum FlagOrigin: Equatable, Hashable, Sendable { case localOverride, remote, cache }` | 诊断里的来源 | 比 `Layer` 多一个 `.localOverride` |
| `FlagDiagnostic` | `struct { flagID; origin; expected; received; reason }`，`reason: .wrongType / .unmatchedValue` | 错配记录 | 只是诊断，永不影响控制流之外的东西 |
| `FlagsError` | `struct { kind: Kind(.overridesDisabled); flagID: String? }` | 本模块唯一的失败 | `LocalizedError`，文案英文 |

`internal`（不是 API，但改实现会碰到）：`FlagDecoding<T>`（三态解码结果）、`Flag.typeName`、`Flag.decode`。

## 不变量（改代码前必读）

1. **开关是宿主声明的值，不是注册表里的一行。** 没有 `Flags.register(_:)`，`Flags` 只按 id 查字符串表。违反的后果：开关的生命周期变成进程生命周期，"后台已经删掉的 flag 还解析出旧值"就是注册表给的；而且 `Flags` 会被迫持有 `Flag<T>` 的异构集合（Swift 里要么装箱要么泛型擦除，两种都让 `value(_:)` 变慢）。
2. **`AppKitFlags` 不许依赖 `AppKitFiles`（或任何存储模块）。** 缓存是宿主传进来的 `FlagCache`。违反的后果：`check-module-graph.swift` 立刻红（`illegal edge`）；更实质的后果是想用开关的宿主被迫连带引入文件存储的配置面（Root 目录、`KeyPolicy`、迁移），而这两件事没有任何关系。两个 Tier-1 模块只通过协议认识，才各自可单独拿走。
3. **优先级是 `localOverride(仅 debug) > remote > cache > default`，并且是"逐 flag"判定。** 一层只在它有这个 id 的条目时才参与；某层没这个 id 就跳到下一层。违反的后果：整表覆盖（"远端表是唯一的真源"）会把只在缓存里有的开关一起打回默认值——那正是"发一次版本才发现线上开关全灭"的事故形态。
4. **类型不对必须掉到下一层并记诊断，绝不强制转换、绝不崩、绝不抛。** `"true"` 不是 `true`，`1` 不是 `true`。违反的后果：后端把一个布尔开关发成字符串（或反过来）时，要么整个 app 崩在 `value(_:)`（这颗子弹会打在所有读开关的地方），要么静默把 `"false"` 当成 `true`（`"false".isEmpty == false`）——后者比崩溃更难查。诊断是唯一的可观测出口，别删 `recordedDiagnostics()`。
5. **枚举的未知 rawValue 停在默认值，不再往下找。** 与第 4 条刻意不对称：id 是被回答了的，只是这个 build 不认识这个 case（老版本 app / 回滚的 release 都会发生），此时"与当前 app 版本相符"的答案只能是默认值，而不是另一份缓存里的旧值。违反的后果：服务器灰度一个新枚举值，装了老版本的设备会把开关解析成缓存里那份更老的值，行为取决于上次启动的时间，无法复现。
6. **刷新失败绝不清空任何一层。** 网络错误、500、取消，一律 `.failure` 原样返回，remote/cache 保持原样，`observe()` 沉默。违反的后果：一次抖动就把所有开关打回默认值——相当于"网络一差，功能全关"，而且不会有任何报错提示。
7. **`debugOverridesEnabled == false` 时三个 `…LocalOverride` 方法返回 `.failure` 且什么都不改。** 这是**第二把锁**：第一把是 release 构建里根本没有 debug 屏的代码（没有绑定，不是"传 false"）。违反的后果：一个 release 包里多出一个能被运行时打开的功能开关入口，等于线上 app 可以被任意改写行为。
8. **`refresh()` 必须并发单飞。** 重入的调用共享同一个 in-flight `Task`，不是各自 fetch 一遍。违反的后果：两次 fetch 交错写缓存，`cache.write` 先后顺序不定，而 `cached`（内存视图）与磁盘会分叉到下一次重启——症状是"同一台设备，重启前后开关值不同"。
9. **`cached` / `remote` / `overrides` 三张表一起改，`observe()` 只发整张有效表。** 违反的后果：订阅者拿到半新半旧的表，渲染出自相矛盾的界面（开关 A 已经开了，它依赖的开关 B 还是旧值）。
10. **`refreshIfStale()` 遇到"时钟回拨"必须刷新。** 判据是 `delta >= 0 && delta < window`，`delta < 0` 当成过期。违反的后果：设备时钟被改到过去（或 NTP 校正回拨）后，`now - fetchedAt` 长时间为负数，`< window` 恒真 → 在追上真实时间之前**再也不刷新**，可能是几分钟，也可能是几天。
11. **`value(_:)` 与 `observe()` 是同步的，不许改成 `async`。** 它们要在 SwiftUI `body`、值类型的 `init`、`static let` 里用。违反的后果：每个读开关的地方都要先进 `Task`，首帧读到的是默认值，界面闪一下；这也是这个模块用 `final class + NSLock` 而不是 `actor` 的全部理由（见类型注释）。
12. **锁内不许 `await`。** `NSLock` 的加解锁只出现在同步作用域（源码里的 `lock.locked { }`、测试里的同款 helper）。违反的后果：死锁；而且 `NSLock.lock()` 在 async 上下文里已被标 `NS_SWIFT_UNAVAILABLE_FROM_ASYNC`（Swift 6 是编译错误，现在只是警告）。
13. **`fetchedAtMillis == 0` 表示"从未成功拉过"，用 `Int64?` 表示，不用 `> 0` 当哨兵。** 违反的后果：注入时钟返回 0（测试和某些宿主）时，`layer` 会谎报 `.cache`/`.defaults`、`refreshIfStale` 会以为没拉过——本次实现就给这条绊过一次。
14. **缓存协议不带时间戳。** `FlagCache` 只有 `read()`/`write()`，所以"缓存比窗口新"这件事**只能**用本进程内的成功拉取时间判断：冷启动后第一次 `refreshIfStale()` 一定真的去拉。这是刻意的（加时间戳就得规定时区/单位/来源，跨平台立刻分叉）；需要跨启动节流的宿主把自己的时间戳存进缓存 blob，并自己决定要不要调 `refreshIfStale()`。
15. **`Flag` 的 `init` 保持 `internal`。** 工厂是唯一的构造入口。违反的后果：宿主可以写出 `Flag<Bool>(decode: 字符串解码器)` 这种自相矛盾的开关，类型系统不再守着第 4 条。

## 最小用法（可直接复制）

组合根建一次，往后所有读开关的地方共享这一个实例：

```swift
import AppKitCommon
import AppKitFlags

// ① 声明开关：值，不是注册表项。id 就是后端那边的 key，改 id = 丢值。
enum AppFlags {
    static let newOnboarding = boolFlag(
        "new_onboarding", defaultValue: false, description: "Use the new onboarding flow."
    )
    static let uploadRetries = intFlag(
        "upload_retries", defaultValue: 3, description: "Retry budget for uploads."
    )
    static let bannerText = stringFlag(
        "banner_text", defaultValue: "", description: "Home banner copy; empty hides it."
    )
    static let theme = enumFlag(
        "app_theme", defaultValue: Theme.system, description: "Forced colour scheme."
    )

    enum Theme: String { case system, light, dark }
}

// ② 远端：宿主实现（见下面的 Firebase 适配器），失败就是 .failure。
struct StubSource: FlagSource {
    let values: [String: FlagValue]
    func fetch() async -> AppResult<[String: FlagValue]> { .success(values) }
}

// ③ 组合根：建一次。
let flags = Flags(
    source: StubSource(values: [
        "new_onboarding": .bool(true),
        "app_theme": .string("dark"),
        "upload_retries": .string("three"), // 类型错了：会被诊断并掉到下一层
    ]),
    cache: InMemoryFlagCache(["upload_retries": .int(5)]),
    config: FlagsConfig(minimumRefreshIntervalMillis: 15 * 60 * 1000),
    now: { Int64(Date().timeIntervalSince1970 * 1000) }
)

// ④ 启动时（AppInitializers 的 deferred 组）：读缓存 + 带节流地拉一次。
await flags.loadCache()          // 缓存层立刻可见，不必等网络
_ = await flags.refreshIfStale() // 失败也安全：上一张表原样保留

// ⑤ 读：同步、永不失败、任意线程任意位置。
precondition(flags.value(AppFlags.newOnboarding) == true)
precondition(flags.value(AppFlags.uploadRetries) == 5) // 远端 "three" 用不了 → 缓存层
precondition(flags.value(AppFlags.theme) == .dark)

// ⑥ 订阅：第一条就是当前整张有效表，之后每次变化一条。
let subscription = Task {
    for await snapshot in flags.observe() {
        print("flags now: \(snapshot.count) entries")
    }
}

// ⑦ debug 屏（只有 debug 构建里才存在）：把错配和自己设的覆盖列出来。
print(flags.recordedDiagnostics())   // 一条：upload_retries / .remote / 期望 Int 收到 "three"
print(flags.describeOverrides())     // [:] —— 覆盖层默认关闭

subscription.cancel()
```

失败的刷新必须**原样保留**上一张表——这是这个模块存在的理由，写测试时用它做断言：

```swift
import AppKitCommon
import AppKitFlags
import Foundation

struct FailingSource: FlagSource {
    func fetch() async -> AppResult<[String: FlagValue]> {
        .failure(URLError(.notConnectedToInternet))
    }
}

let banner = stringFlag("banner_text", defaultValue: "", description: "Home banner copy.")
let flags = Flags(
    source: FailingSource(),
    cache: InMemoryFlagCache(["banner_text": .string("hello")])
)
await flags.loadCache()
let outcome = await flags.refresh()
precondition(outcome.error != nil)             // 失败如实返回，不吞不换
precondition(flags.value(banner) == "hello")   // 上一张表原样保留，没有被打回默认值
```

（真实的用例比较的是 `observe()` 吐出的**整张表**前后相等，只断言一个 flag 会漏掉"别的 flag 被清空"这一类回归——`FlagsRefreshTests.testFailedRefreshKeepsPreviousMap` 就是这么写的。）

### 宿主适配器（写在宿主的组合根，不在本模块里）

**Firebase Remote Config** —— 只写协议适配器，**不加依赖**。注意 Remote Config 的 `boolValue`/`intValue` 会静默强制转换（垃圾字符串 → `false`/`0`），那会让本模块的类型错配诊断永远不触发，所以适配器自己按"这个 key 是什么类型"显式转换：

```swift
// 宿主 target（不是 SDK）里，唯一允许 import Firebase 的地方。
import AppKitCommon
import AppKitFlags
import FirebaseRemoteConfig

final class FirebaseFlagSource: FlagSource, @unchecked Sendable {
    /// 每个 id 的线上类型；不在这张表里的 key 一律按字符串发。
    enum Kind { case bool, int, string }

    private let remoteConfig: RemoteConfig
    private let kinds: [String: Kind]

    init(remoteConfig: RemoteConfig, kinds: [String: Kind]) {
        self.remoteConfig = remoteConfig
        self.kinds = kinds
    }

    func fetch() async -> AppResult<[String: FlagValue]> {
        do {
            try await remoteConfig.fetchAndActivate()
        } catch {
            return .failure(error)   // 上一张表由 Flags 保住，这里不要自己做兜底
        }
        var values: [String: FlagValue] = [:]
        for (id, kind) in kinds {
            let raw = remoteConfig.configValue(forKey: id).stringValue ?? ""
            switch kind {
            case .bool:   if let b = Bool(raw) { values[id] = .bool(b) }      // "yes"/"1" 不猜
            case .int:    if let i = Int(raw) { values[id] = .int(i) }
            case .string: values[id] = .string(raw)
            }
        }
        return .success(values)
    }
}
```

**`AppKitFiles` 的 `ObjectStore`** —— 缓存那一半，同样住在宿主的组合根。`FlagCache` 是 `Sendable`，而 `ObjectStore` 里存着闭包与 `JSONEncoder`，编译器看不进去，所以适配器自己标 `@unchecked Sendable`：它没有任何可变状态，原子性由 `FileStore` 的 `rename(2)` 提供。

```swift
import AppKitCommon
import AppKitFiles
import AppKitFlags

/// 磁盘形状：一份可读的 DTO。**不要**让 `FlagValue` 的 Swift 声明直接变成 wire format。
private struct CachedFlags: Codable {
    enum Entry: Codable { case bool(Bool); case int(Int); case string(String) }
    var values: [String: Entry]
}

final class FileFlagCache: FlagCache, @unchecked Sendable {
    private let store: ObjectStore<CachedFlags>
    private let key: String

    init(fileStore: FileStore, key: String = "flags/snapshot") {
        self.store = ObjectStore<CachedFlags>(store: fileStore, schemaVersion: 1)
        self.key = key
    }

    func read() async -> [String: FlagValue] {
        guard case let .success(cached) = await store.read(key: key) else { return [:] }
        return cached.values.mapValues { entry in
            switch entry {
            case let .bool(value): return .bool(value)
            case let .int(value): return .int(value)
            case let .string(value): return .string(value)
            }
        }
    }

    func write(_ values: [String: FlagValue]) async {
        let cached = CachedFlags(values: values.mapValues { value in
            switch value {
            case let .bool(value): return .bool(value)
            case let .int(value): return .int(value)
            case let .string(value): return .string(value)
            }
        })
        _ = await store.write(cached, forKey: key)   // 一次写整张表，原子
    }
}
```

## 常见坑 / 不要做

- **不要给 `Flags` 加 `register(_:)` / 全局单例注册表。** 见不变量 1。开关是一行声明，不是一次运行时注册。
- **不要在 `value(_:)` 里 `fatalError` / 强解包 / 抛错。** 它是鸭子类型最热的调用点（`body` 里每帧都可能跑）。见不变量 4。
- **不要把错配的值"顺手转换一下"。** `.string("false")` 当布尔用会得到 `true`（非空字符串），`.int(1)` 当布尔用会得到 `true`，`.string("1")` 当整数用……每一种都制造一个只在灰度环境出现、本地无法复现的 bug。
- **不要删 `recordedDiagnostics()` 或把去重去掉。** 它是"后端发错值"唯一的可观测出口；不去重的话，一个 `body` 每秒能塞进上千条（上限 64 也只是兜底）。
- **不要把 `Layer` 加一个 `.localOverride` case。** `RefreshOutcome` 永远不可能返回它；需要"这一层的值来自哪"就用 `FlagOrigin`（诊断用）。两个枚举分开正是为了让刷新结果的取值空间是诚实的。
- **不要在 release 构建里用 `debugOverridesEnabled: true` 兜住一个 debug 屏。** 第一把锁是"debug 屏的代码不存在"，`FlagsConfig` 只是第二把。见不变量 7。
- **不要在 `FlagCache` 实现里先清空再写。** `write(_:)` 收到的是整张表；"先 `remove` 再逐条写"会制造一个可被读到的半张表，正好是 `read()` 承诺不返回的东西。`FileFlagCache` 那种一次 `ObjectStore.write` 才是对的形状。
- **不要指望 `refreshIfStale()` 跨启动节流。** 协议里没有时间戳，冷启动第一次一定真的拉。见不变量 14。
- **不要把 `now` 换成内部 `Date()`。** 时钟是唯一能让节流/回拨可测的缝（测试原则里写死了这条）。
- **不要在 `Flag` 上 conform `CustomStringConvertible`。** 它有个叫 `description` 的存储属性（开关的人类可读说明，与 Android 同名），conform 之后字符串插值会打印这句说明而不是 id。
- **不要在 `AppKitFlags` 里 import `SwiftUI`。** 它现在是纯 Foundation 值类型包，`AppKitDownloadKit` 之类的非 UI 消费者靠这点保持轻。
- **不要让 `Flag.id` 跟着文案变。** id 是后端的 key，也是缓存、覆盖层、诊断三处的键；改它 = 三个层同时失联，只剩默认值。

## 测试

```bash
cd ios
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer   # 没有 Xcode 的 XCTest 就跑不起来

# 全量跑，然后按 suite 名 grep —— 这台工具链上 `swift test --filter <类名>` 匹配不到类名，
# 会安静地跑 0 个用例（`Executed 0 tests`），别被它骗了。
swift test 2>&1 | grep -E "Test Case '-\[AppKitFlags|AppKitFlagsTests.xctest'"
```

成功判据：输出里 `Test Suite 'AppKitFlagsTests.xctest' passed`，且 33 条用例全部 `passed`；`swift tools/check-module-graph.swift` 退出码 0（输出含 `✓ module graph OK`）。

四个文件，33 条用例，每条都对应一条不变量：

- `core-flags/ios/Tests/AppKitFlagsTests/FlagPrecedenceTests.swift`（7 条）：缓存 > 默认、远端 > 缓存、默认是地板、覆盖 > 远端、覆盖只影响那一个 id、未启用时三个方法都 `.failure` 且什么都没存、被拒绝的调用不发事件。
- `core-flags/ios/Tests/AppKitFlagsTests/FlagDecodingTests.swift`（9 条）：错配掉到下一层 + 诊断字段；每层都错 → 默认值 + 两个来源各自一条诊断；诊断去重；覆盖层的错配也能诊断；枚举已知值；枚举未知值 → 默认（即使缓存里有合法值）；枚举收到错 case → 掉层不是 `unmatchedValue`；空缓存 + 无 source → 全部默认且 `refresh()` 是 `updated == false` 的空操作；空远端快照算 `.remote` 而不是"没拉到"。
- `core-flags/ios/Tests/AppKitFlagsTests/FlagsRefreshTests.swift`（11 条）：成功刷新写缓存并翻转有效表；相同快照 `updated == false`；**失败保留整张表**（比较的是 `observe()` 的整表，不是单个 flag）；首拉就失败 → `.failure` + 缓存层可用；窗口内节流 / 边界刷新；`refreshIfStale` 先读缓存；**时钟回拨仍刷新**；窗口 0 不节流；8 个并发刷新单飞成 1 次 fetch + 1 次整表写入；完成后再次刷新不会被吞；刷新期间并发读只会读到整张快照。
- `core-flags/ios/Tests/AppKitFlagsTests/FlagsObservationTests.swift`（6 条）：订阅立刻拿到当前表且不触发 fetch（带超时，卡住即失败）；冷启动拿到空表；刷新后发；覆盖设置/清空都发；失败刷新不发（用"随后的覆盖变化必须是拿到的第一条"间接断言）；取消的订阅者不影响别的订阅者。

- **没测到的**（改这些地方要自己补）：
  - **宿主的 `FlagSource` 真的 trap（`fatalError`、强解包崩）** —— 协议没有 `throws`，本模块也没有 `try/catch`，一次 trap 就是进程崩溃。这是本模块**刻意**的边界：它不为宿主的实现错误兜底，也不会把 trap 转成 `.failure`（那需要一个 `do/catch` 捕获不到的类型系统之外的机制）。要守住这条只能靠宿主自己的测试。
  - 真实的磁盘/网络实现（`FileFlagCache`、`FirebaseFlagSource`）——它们属于宿主，文档里的片段在 CI 里不参与编译。
  - `cache.write` 失败的分支：`FlagCache.write` 不返回结果，作者签名上就无法表达失败；真出问题只能靠 `read()` 回读发现。
  - 诊断上限（64 条）的滚动淘汰：只测了去重，没测越界裁剪。
  - `Flags` 与真实 SwiftUI 渲染的交互（`body` 里同步读）——`swift test` 跑在 macOS 上，没有 UI。

## 与 Android 的差异

| # | Android（`:core-flags`） | iOS（`AppKitFlags`） | 为什么 |
|---|---|---|---|
| 1 | `Flags` 是单例/注入的 class，方法同步 | 同样的 `final class`，`value(_:)` 同步 | 无差异；`Flags` **不是** `actor`，理由写在类型注释里（`value`/`observe` 必须同步） |
| 2 | 诊断里一个 `Layer` 枚举带 `LOCAL_OVERRIDE` | `Layer`（三态，供 `RefreshOutcome`）+ `FlagOrigin`（四态，供诊断）拆成两个 | 刷新永远不可能返回"值来自覆盖层"；把两种语义塞进一个枚举会让 `RefreshOutcome.layer` 的取值空间骗人 |
| 3 | `FlagCache.read()/write()` 同步 | 同一对方法，`async` | 磁盘 IO 在 Swift 里没有"保证不阻塞调用线程"的同步写法 |

除此之外**没有差异**：类型名（`FlagValue`/`Flag<T>`/`FlagSource`/`FlagCache`/`FlagsConfig`/`RefreshOutcome`）、工厂名（`boolFlag`/`intFlag`/`stringFlag`/`enumFlag`）、三个 `Layer` case、优先级顺序、三条 `…LocalOverride` 方法与它们的失败条件、`describeOverrides()` 的形状，全部逐项对齐。发现任何一边改了名字/语义，先改另一边的同一个名字，再回来更新这张表。
