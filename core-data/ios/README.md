# AppKitData — 用户设置的持久化：一个 JSON blob + `UserDefaults`

> Android 对应：`:core-data`｜依赖（机检）：`AppKitCommon`（为了 `AppResult`）｜谁依赖它：`FeatureSettings`（读设置、改主题/开关）、宿主组合根

## 它做什么 / 不做什么

做三件事：

1. `UserSettings` —— 6 个字段的值类型（主题模式、动态取色、通知、遥测、同意书版本、What's New 已读版本）。
2. `UserSettingsRepository` —— 契约：同步读 `current`、`observe()` 流、6 个 `setXxx`、快照导出/导入。
3. `UserDefaultsUserSettingsRepository` —— 唯一实现：**整个 `UserSettings` 编码成一个 JSON blob 存到一个 key 下**，内存里再加一份缓存与观察者表。

**不做**：

- **不发网络请求**（那是 `AppKitNet`），**不认识 UI**（不 import SwiftUI）。
- **不做语言/地区设置。** 与应用内语言切换有关的东西归系统（Android 侧同样的排除理由：`AppCompatDelegate` 自己管持久化，存两份就有两个真源）。
- **不做数据库/Room/SQLite 的等价物**，不存设置以外的数据（缓存、草稿、待办都不归它）。
- **不提供 testFixtures 的 `FakeUserSettingsRepository` 等价物。** 测试用 `UserDefaults(suiteName:)` 隔离即可。
- **不保证 `telemetryEnabled` 真的关掉采集。** 它只是一个被持久化的布尔值；把 `Telemetry` 换成 `NoOpTelemetry.shared` 是宿主的决定（Android 侧 README 也明说这是个"死开关"，两侧一致）。
- **不迁移旧格式。** 没有版本号、没有 key 级迁移——加字段靠 `Codable` 的默认值（见不变量 1 与 9）。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `ThemeMode` | `enum ThemeMode: String, CaseIterable, Sendable, Codable { case system, light, dark }` | 主题 | `rawValue` 就是持久化的字符串 |
| `UserSettings` | `struct`：`themeMode`/`dynamicColorEnabled`/`notificationsEnabled`/`telemetryEnabled`/`consentVersion`/`lastSeenWhatsNewVersionCode` | 设置快照 | `Equatable`、`Sendable`、`Codable`；全部 `var` |
| `UserSettings.init` | `init(themeMode: .system, dynamicColorEnabled: true, notificationsEnabled: true, telemetryEnabled: true, consentVersion: 0, lastSeenWhatsNewVersionCode: 0)` | 构造/局部覆盖 | 默认值就是 `.defaults` |
| `UserSettings.defaults` | `static let defaults: UserSettings` | 空设置 | 首次安装 / 存储损坏时的回退值 |
| `UserSettingsRepository` | `protocol: AnyObject` | 契约 | 6 个 setter 都是 `@discardableResult … async -> AppResult<Void>` |
| `.current` | `var current: UserSettings { get }` | **同步**读当前值 | 可以（也应该）在 SwiftUI `body` 里直接读 |
| `.observe` | `func observe() -> AsyncStream<UserSettings>` | 订阅变化 | **先吐当前值**，再吐每次变化 |
| `.setThemeMode` | `func setThemeMode(_ mode: ThemeMode) async -> AppResult<Void>` | 改主题 | 内存先变、再落盘 |
| `.setDynamicColorEnabled` | `func setDynamicColorEnabled(_ enabled: Bool) async -> AppResult<Void>` | 动态取色开关 | 同上 |
| `.setNotificationsEnabled` | `func setNotificationsEnabled(_ enabled: Bool) async -> AppResult<Void>` | 通知开关 | 同上 |
| `.setTelemetryEnabled` | `func setTelemetryEnabled(_ enabled: Bool) async -> AppResult<Void>` | 遥测开关 | 同上；只是存值，不关采集 |
| `.setConsentVersion` | `func setConsentVersion(_ version: Int) async -> AppResult<Void>` | 同意书版本 | 同上 |
| `.setLastSeenWhatsNewVersionCode` | `func setLastSeenWhatsNewVersionCode(_ versionCode: Int) async -> AppResult<Void>` | What's New 已读 | 同上；新装也应写入 0，避免首启就弹新功能页 |
| `.exportSnapshot` | `func exportSnapshot() -> AppResult<Data>` | JSON 快照（备份用） | 唯一**可能**失败的调用（编码失败 → `UserSettingsError(.corruptStore)`） |
| `.importSnapshot` | `@discardableResult func importSnapshot(_ data: Data) async -> AppResult<UserSettings>` | 应用快照 | 解码失败 → `.unsupportedSnapshot`，且**不改动**现有值 |
| `UserSettingsError` | `struct`：`kind: Kind`（`.corruptStore` / `.unsupportedSnapshot`）、`underlying: (any Error)?` | 设置域错误 | `LocalizedError`，`errorDescription` 是英文 |
| `UserDefaultsUserSettingsRepository.init` | `init(defaults: UserDefaults = .standard, storageKey: String = "io.sanato.appkit.data.user-settings")` | 生产实现 | 测试必须传自己的 `UserDefaults(suiteName:)`，否则污染真实存储 |

## 不变量（改代码前必读）

1. **存储形状是"一个 key 一个 JSON blob"，不是"一字段一个 key"。** 三个理由都写在类型的 doc comment 里：加字段只需给 `Codable` 一个默认值（不需要迁移代码）；"一次读完所有设置"是屏幕唯一需要的东西，一次读取就够；不可能出现"写了一半"的状态。改成每字段一个 key，等于以后每加一个字段都要写迁移 + 允许部分写入。
2. **写内存先于写盘。** `mutate` 的顺序是：锁内改 `cached` → 锁内 `yield` 给观察者 → 解锁 → `persist`。所以 `current` 在 `await` 返回前就已经是新值。反过来（先写盘再改内存）会让 `body` 在写盘期间读到旧值，出现"点了开关但没动"的一帧。
3. **`observe()` 必须先把当前值吐出来。** 实现里在 `AsyncStream` 的构造闭包里同步 `yield(cached)`。违反的后果：首帧订阅者拿不到值，界面闪一下空态——这是这个仓库反复强调的"首帧不许闪"的一类问题。
4. **写盘的失败是静默的，`setXxx` 永远返回 `.success(())`。** `persist` 里是 `guard let data = try? encoder.encode(settings) else { return }`，`UserDefaults.set` 本身也没有返回值。⚠️ 这意味着**"写成功"只代表内存变更成功**；`AppResult<Void>` 的失败分支目前没有可达路径。要确认真的落盘，只能读回来（新建一个实例读 `current`，`UserDefaultsUserSettingsRepositoryTests.testWriteIsReadBackFromASecondInstance` 就是这么做的）。
5. **存储损坏一律回退 `.defaults`，不抛、不崩。** `init` 用 `Self.decode`（`try?`）读现有 blob，失败就是 `nil` → `.defaults`。损坏的 blob 不会被删也不会被改写，直到下一次写操作覆盖它。
6. **`ThemeMode` 加 case 会让旧 blob 整体失效。** 因为枚举是按 `rawValue` 解码的，遇到未知字符串 `JSONDecoder` 会抛 → 整个 blob 解码失败 → **所有设置回落到默认值**（不是只丢这一个字段）。加 case 是安全的（旧数据里没有它），**删/改 case 名**才是破坏性的；如果要改，必须先写迁移。
7. **`importSnapshot` 失败时不得改动任何现有值。** 顺序是先解码、成功才 `apply`。违反的后果：导入一个别的 app 的快照会把用户设置清空。
8. **`yield` 在锁内、`await` 在锁外。** `mutate`/`apply` 都是同步函数，锁内只做"改缓存 + yield"，`persist` 放在解锁之后。任何把 `await` 放进 `NSLock` 保护区的改动都是死锁（编译器在 Swift 6 模式下也会拦）。
9. **`lastSeenWhatsNewVersionCode` 的默认值是 `0`，且新装也要写。** 语义是"已见过的最高版本号"，不是"有没有见过"。如果新装留空/不写，首启就会立刻弹一次 What's New。
10. **`current` 是同步属性，不能改成 `async`。** 契约里明确写了"可在 SwiftUI `body` 首帧直接读"；改成 `async` 会让每个页面都要先 `await` 才能渲染，且彻底失去 `body` 里的可用性。

## 最小用法（可直接复制）

```swift
import AppKitData

// ① 组合根建一次（这里显式写出默认参数，方便测试替换）
let settings: any UserSettingsRepository = UserDefaultsUserSettingsRepository()

// ② 首帧同步读：不要在 `body` 里等流的第一帧
let initial = settings.current
print(initial.themeMode, initial.telemetryEnabled)

// ③ 订阅：先收到当前值，然后每次变化一条
let subscription = Task {
    for await value in settings.observe() {
        print("theme=\(value.themeMode.rawValue) consent=\(value.consentVersion)")
    }
}

// ④ 写一个字段：内存立刻生效，然后落盘
let write = await settings.setThemeMode(.dark)
if case let .failure(error) = write {
    print("write failed (currently unreachable): \(error)")
}
precondition(settings.current.themeMode == .dark)

// ⑤ 快照：备份/恢复用，跨设备搬设置
if let snapshot = settings.exportSnapshot().value {
    _ = await settings.importSnapshot(snapshot)
}

subscription.cancel()
```

测试里隔离存储（不要碰 `UserDefaults.standard`）：

```swift
let suiteName = "appkit-data-tests-\(UUID().uuidString)"
let defaults = UserDefaults(suiteName: suiteName)!
let repository = UserDefaultsUserSettingsRepository(defaults: defaults, storageKey: "settings")
await repository.setThemeMode(.dark)
let nextLaunch = UserDefaultsUserSettingsRepository(defaults: defaults, storageKey: "settings")
precondition(nextLaunch.current.themeMode == .dark)   // proves it reached disk, not just memory
defaults.removePersistentDomain(forName: suiteName)
```

## 常见坑 / 不要做

- **不要改成"一字段一个 key"。** 见不变量 1：那是给以后每一次加字段都预约一次迁移。
- **不要假设 `observe()` 只吐变化。** 第一条永远是当前值；把第一条当成"用户刚改了什么"会导致"启动时误触发一次保存/上报"。
- **不要绕过 repository 直接读写同一个 `UserDefaults` key。** 两份真源：`current` 的缓存与磁盘会分叉，而且要重启才看得出不一致。
- **不要指望 `setXxx` 的 `.failure`。** 目前没有可达路径（不变量 4）。需要"真的落盘了吗"就在测试里新建实例读回来。
- **不要把语言/地区/时区塞进 `UserSettings`。** 它们由系统与 `Locale` 管；存一份副本就会出现"app 内语言和系统语言不一致"这一类问题（Android 侧同一条限制）。
- **不要忘记给新装的 `lastSeenWhatsNewVersionCode` 写值。** 见不变量 9。
- **不要在测试里用 `UserDefaults.standard`。** 会让 `swift test` 在开发者机器上留下真实偏好，且用例之间互相污染——`UserDefaultsUserSettingsRepositoryTests` 每个用例都建独立 suite 并在 `tearDown` 删掉。
- **不要给 `UserSettings` 加非 `Codable` 的字段**（`Date`、`URL` 可以，但 `any Error`、闭包、`Color` 不行）——整个 blob 的编解码是这一个类型的事。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'UserDefaultsUserSettingsRepositoryTests'"   # 6 个：默认值、跨实例读回、观察者先当前后变化、快照往返、拒绝垃圾快照、损坏 blob 回退
```

成功判据：XCTest 输出 `Executed N tests, with 0 failures`。

- 测试文件：`core-data/ios/Tests/AppKitDataTests/UserSettingsRepositoryTests.swift`（只有一个 suite，6 个用例）。
- **没测到的**（改这些地方要自己补）：
  - `persist` 的失败路径与 `UserSettingsError.corruptStore`：没有任何可达路径（不变量 4），所以 `corruptStore` 这个 case 实际只能从 `exportSnapshot()` 的 `JSONEncoder` 失败里出现，而那个类型几乎不会编码失败。
  - 并发写入（多个任务同时 `setXxx`）——实现有锁，但没有并发用例。
  - `observe()` 的多订阅者、`onTermination` 清理。
  - `storageKey` 的自定义与"换 key 后旧数据不迁移"的行为。
  - `ThemeMode` 未知 rawValue 导致整个 blob 失效（不变量 6）——**这条目前没有测试守着**。

## 与 Android 的差异

1. **DataStore Preferences → `UserDefaults` + 单个 JSON blob。** Android 每个字段一个 preference key，所以 `:core-data` 里有一层"字符串 → 枚举"的解析（损坏时静默回退）；iOS 用 `Codable` 一次解整个结构，加字段是"给默认值"。副作用：iOS 侧删/改 `ThemeMode` 的 case 名会让**所有**设置回退，Android 侧只回退那一个字段。
2. **`Flow<UserSettings>` → `AsyncStream`，属性 → 方法。** Android 是 `val settings: Flow<UserSettings>`；Swift 是 `func observe() -> AsyncStream<UserSettings>`。两种形态并存的理由也照抄：屏幕要读流，开关要写单字段，写不该穿流走一圈。
3. **多一个 `lastSeenWhatsNewVersionCode` 字段。** Android `:core-data` 的 README 列的是 5 个字段（`themeMode`/`dynamicColorEnabled`/`notificationsEnabled`/`telemetryEnabled`/`consentVersion`），iOS 多这一个——它服务 `FeatureSettings` 的 What's New 行。⚠️ 因此 `UserSettings` 自己的 doc comment 里"Mirrors Android `:core-data`'s `UserSettings` field for field"这句话不准确（见汇报）。
4. **`dynamicColorEnabled` 保留但语义弱。** Material You 在 iOS 上不存在，这个字段只是"跟随系统 tint"的开关，留着是为了两个平台的设置页不无故分叉（代码注释写明了这是刻意保留）。
5. **没有 testFixtures 的 `FakeUserSettingsRepository`。** Android 的 `:core-data` 是唯一真的发布 `-test-fixtures.aar` 的模块；iOS 没有 testFixtures 机制，测试直接用 `UserDefaults(suiteName:)` —— 这也顺带覆盖了"真的写进 UserDefaults 了吗"这件事。
6. **没有 `Context.userSettingsDataStore` 那类的进程单例。** iOS 的实现是一个普通对象，宿主在组合根只建一次并往下传（`Examples/Composition/Composition.swift` 的 `settings`）。
