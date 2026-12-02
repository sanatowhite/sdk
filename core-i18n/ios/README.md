# AppKitI18n — 应用内语言切换：`LanguageTag` + 解析链 + RTL + 确定性格式化

> Android 对应：`:core-i18n`｜依赖（机检）：`AppKitCommon`（为了 `AppResult`）｜谁依赖它：宿主组合根（包里目前没有消费者）

## 它做什么 / 不做什么

做五件事，全在**纯逻辑层**（无 SwiftUI、无 UIKit、无存储、无 vendor SDK）：

1. `LanguageTag` —— BCP-47 标签的解析 + 归一化。`zh-hans-cn` / `ZH-Hans-CN` 是同一个值，`zh_CN` 与 `en--US` 是非法值。
2. `LanguageResolver` —— "用户想要什么 × 这个 build 有哪几种" → `ResolvedLanguage(tag, source)`，外加 `fallbackChain` 的可诊断视图。纯函数，无状态。
3. `RightToLeft` —— 方向判定（显式脚本优先，否则看一张闭合的语言表）。
4. `LocaleFormatter` + `DatePattern` —— 数字/百分比/日期渲染。**不读 `Locale.current` / `Calendar.current`**；时区是唯一一个合法来自设备的值，而且只经由 `formatDate` 的 `timeZone:` 参数（默认 `TimeZone.current`）进来，传了就完全确定。
5. `LanguagePreference` —— 门面：`currentValue`（同步）+ `current`（`AsyncStream`，首条立刻）+ `load()` + `setOverride()`。持久化（`LanguageStore`）和"真正生效"（`LanguageApplier`）都由宿主注入。

**不做**：

- **不重启 UI、不重新加载 bundle、不碰视图树。** "让改动生效"是 `LanguageApplier` 和宿主的责任；这一层只保证"解析结果正确、被持久化、被广播"。
- **不依赖任何存储模块**（`AppKitFiles` / `UserDefaults` / Keychain）。读一个语言设置不该拖进文件仓库的根目录、密钥策略和迁移——见不变量 9。`DefaultsLanguageApplier` 会写 `UserDefaults`，但那是**应用层**（`applier:`) 的实现，不是本模块的存储依赖。
- **没有复数规则引擎、没有 CLDR 数据、没有字符串目录。** 复数/词条是本地化的内容问题，属于宿主或平台的字符串目录。
- **不读全局状态**：`systemPreferences` 是注入的闭包（默认 `Locale.preferredLanguages`），时钟/时区不隐式读取（日期格式化默认 UTC，见不变量 6）。
- **不按 Unicode 属性猜方向**（`Bidi_Class` 之类）。闭合集合 + 显式脚本，见不变量 8。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `LanguageTag` | `struct`：`raw` / `language` / `script?` / `region?` | 归一化后的标签 | `init?(raw:)` 解析失败返回 `nil`，**从不修补**；`raw == rawValue == description` |
| `LanguageTag.init(raw:)` | `init?(raw: String)` | 解析 | 去首尾空白；只认 `-` 分隔；每个子标签 1…8 位 ASCII 字母数字；整条 ≤ 35 字符；语言 2…8 个字母；脚本 4 字母；地区 2 字母或 3 数字；变体/扩展接收但**丢弃**；第二个脚本或第二个地区 → `nil` |
| `.matches(_:)` | `func matches(_ other: LanguageTag) -> Bool` | 兼容判定 | 语言必须相等；脚本/地区**双方都有**时才比较。因此 `pt` ↔ `pt-BR` 互相匹配，`zh-Hans-CN` 不匹配 `zh-Hant-TW` |
| `.isExactly(_:)` | `func isExactly(_ other: LanguageTag) -> Bool` | 归一化后的严格相等 | 就是 `raw == raw`，写成方法是为了不在调用点手写比较 |
| `ResolvedLanguage` | `struct { tag: LanguageTag; source: Source }` + `var locale: Locale` | 解析结果 | `locale` 永远由 `tag.raw` 构造，**不是** `Locale.current` |
| `ResolvedLanguage.Source` | `enum { userOverride, systemExact, systemDegraded, appDefault }` | 为什么是这个答案 | **只有四个 case**：用户覆盖永远不降级，所以不存在 `userOverrideDegraded` |
| `LanguageResolver` | `struct`，`init(supported: [String], defaultTag: String)` | 纯解析 | `supported` 归一化 + 去重（保留宿主顺序）；`rejectedSupported` 记录解析失败的条目 |
| `.supported` / `.defaultTag` / `.rejectedSupported` | `[LanguageTag]` / `LanguageTag` / `[String]` | 构造后的实际值 | `defaultTag` 不在 `supported` 里 → **钳到 `supported.first`**（不崩） |
| `.supports(_:)` | `func supports(_ tag: LanguageTag) -> Bool` | 是否**精确**支持 | 用户覆盖的校验口径就是它；降级不算支持 |
| `.resolve(systemPreferences:override:)` | `-> ResolvedLanguage` | 解析 | 覆盖（精确）> 系统列表首个可答项（精确或降级）> 默认值。**永不返回不支持的 tag** |
| `.fallbackChain(systemPreferences:override:)` | `-> [String]` | 依次尝试过的候选 | 归一化、去重、丢弃非法条目；最后一个元素恒为 `defaultTag`，因此永不为空 |
| `RightToLeft.isRightToLeft(_:)` | `static func isRightToLeft(_ tag: LanguageTag) -> Bool` | 方向 | 显式脚本优先（双向都优先）；否则看闭合语言表。地区无关 |
| `DatePattern` | `enum { shortDate, longDate, shortDateTime, timeOnly }` | 允许的四种日期渲染 | 枚举而非格式串：宿主无法注入 `YYYY`/`yyyy` 事故 |
| `LocaleFormatter.formatDecimal(_:tag:)` | `(Decimal, LanguageTag) -> String` | 十进制 | 精确到 20 位小数（ICU 默认 3 位会静默四舍五入） |
| `LocaleFormatter.formatPercent(_:tag:)` | `(Double, LanguageTag) -> String` | 百分比 | 入参是**分数**：`0.25` → `25%` |
| `LocaleFormatter.formatDate(epochMillis:tag:pattern:timeZone:)` | `(Int64, LanguageTag, DatePattern, TimeZone = .current) -> String` | 日期 | Gregorian 固定日历；时区**默认 `TimeZone.current`**（面向用户的日期就是用户时区），要比较/落盘就显式传 |
| `LocaleFormatter.dateFormatPattern(_:tag:)` | `(DatePattern, LanguageTag) -> String` | 解析出的 ICU 模式 | 供测试/诊断断言：永不含未转义的 `Y` |
| `LocaleFormatter.utc` | `static let utc: TimeZone` | 需要可复现输出时的显式时区 | 测试/快照/文件名/日志键都传它；**不是**默认值 |
| `LanguageStore` | `protocol`：`readOverride() async -> String?` / `writeOverride(_:) async` | 持久化（宿主实现） | `nil` = 跟随系统；读失败读作 `nil`（安全方向）；无 `Result` |
| `InMemoryLanguageStore` | `init(_ stored: String? = nil)` + `snapshot` | 测试/预览用 | 跨启动什么都不记得 |
| `NoLanguageStore` | `struct` | 默认实现 | 什么都不存 |
| `LanguageApplier` | `protocol`：`apply(_ tag: String?) async -> AppResult<Void>` | 让改动生效（宿主实现） | 进程**没有**切到该语言时必须 `.failure` |
| `NoOpLanguageApplier` | `struct` | 默认实现 | 成功且什么都不做——宿主自己用 `.environment(\.locale,)` 重渲染时正确 |
| `DefaultsLanguageApplier` | `init(defaults: UserDefaults = .standard, key: String = "AppleLanguages")` | 内置的 iOS 机制 | 写 `[tag]`（`nil` 删除 key），然后**如实**返回 `.failure(.relaunchRequired)` |
| `I18nError` | `struct { kind: Kind; input: String? }`，`Kind { invalidLanguageTag, unsupportedLanguage, relaunchRequired }` | 本模块唯一失败类型 | `LocalizedError`，文案英文；`relaunchRequired` 是"要重启"，不是运维错误 |
| `LanguagePreference` | `final class`，`init(supported:defaultTag:store:applier:systemPreferences:)` | 有状态门面 | 组合根建一次往下传；`init` 同步，先按"无覆盖"解析 |
| `.resolver` | `let resolver: LanguageResolver` | 纯逻辑入口 | 宿主想问假设性问题时不必构造第二个门面 |
| `.currentValue` | `var currentValue: ResolvedLanguage` | 同步读 | 任意线程任意位置，永不失败；可以在 `body` 里读 |
| `.current` | `var current: AsyncStream<ResolvedLanguage>` | 订阅 | **首条同步 yield**；之后只在 `(tag, source)` 真的变化时发 |
| `.load()` | `@discardableResult func load() async -> ResolvedLanguage` | 读存储再解析 | 永不失败；启动时调（deferred 组） |
| `.setOverride(_:)` | `func setOverride(_ tag: String?) async -> AppResult<Void>` | 设置/清空 | 校验 → 持久化 → 应用 → 发布；`nil` = 跟随系统；应用失败**不回滚** |

## 不变量（改代码前必读）

1. **归一化只有一处：`LanguageTag.init?(raw:)`。** 别的地方一律比较 `LanguageTag`，不比字符串。
   违反的后果：`sr-latn-rs` 与 `sr-Latn-RS` 变成两个语言，支持列表查不到、设置页高亮不上，而这类 bug 只在"某个配置文件大小写不同"的机器上出现。
2. **解析不修补。** `zh_CN`、`en--US`、`en-US-GB` 返回 `nil`，不会被"顺手"修成合法值。
   违反的后果：`zh_CN` 在两个平台上分别解析成 `zh` 和 `zh-CN`，同一份配置在两端的语言不再一致；而 `en--US` 这种拼接 bug 会被掩盖成一个看似正常的语言。
3. **用户覆盖永不降级；降级只发生在系统偏好那一趟。** `supported = ["en", "pt-BR"]` 时 `setOverride("pt")` **失败**（`.unsupportedLanguage`），系统列表继续决定，`Source` 里没有也不该有 `userOverrideDegraded`。
   违反的后果：用户点了"葡萄牙语"，App 悄悄给了"巴西葡萄牙语"——假装兑现了一个从未被提供的选项；用户下次看到高亮在 `pt-BR` 上，会以为选错了。设置页本来只列出 `supported`，所以这条只在调用方自己编造标签时触发。
4. **系统偏好列表是顺序，不是集合；先命中先赢。** `["pt", "en"]`（`pt-BR` + `en` 都支持）→ `pt-BR`，不是 `en`，哪怕 `en` 是精确匹配。
   违反的后果：用户系统语言列表第一位是葡萄牙语、第二位英语，App 却总用英语——看起来像"语言设置没生效"，实际是"我们挑了他没排第一的那个"。
5. **`resolve` 永不返回不支持的 tag。** 三条出口都落在 `supported` 里；`defaultTag` 不合法/不支持时钳到 `supported.first`（不抛、不崩）。`supported` 为空是唯一会 trap 的编程错误。
   违反的后果：UI 用一个没有字符串的 locale 渲染，屏幕上出现 key 名或 fallback 语言混杂；这类事故不会崩溃，只会"看起来是坏的"。
6. **格式化是"入参 + 一个显式时区"的纯函数：显式 `Locale(identifier:)` + Gregorian 固定日历，时区只从 `timeZone:` 参数来。** 该参数**默认 `TimeZone.current`** —— 面向用户的日期本来就是用户时钟上的日期；凡是要**比较或落盘**的输出（测试、快照、文件名、日志键）就必须显式传 `timeZone:`（通常是 `LocaleFormatter.utc`）。除这个参数以外，本模块不读任何进程状态（`Locale.current` / `Calendar.current` 一律不读）。
   违反的后果（两个方向都要命）：读 `Locale.current`/`Calendar.current` → 泰国佛历用户看到的年份是 2569，同一份日志在两个用户那里对不上；而把默认时区写死成 UTC → 在 UTC+9 渲染 23:30 的记录会显示**前一天**，少了半天的历史看起来像丢数据。
7. **`DatePattern` 是枚举；`Y`（周年）在代码里被强制改写成 `y`（日历年）。**
   违反的后果：`YYYY-MM-dd` 会把 2028-01-01 渲染成"2027-12-31"所在的那一周年份——元旦前后入库的记录全部落在错误的年份，且只在 12 月底/1 月初复现。
8. **方向由脚本决定，脚本缺失时才看语言；语言表是闭合的、有测试的。**
   违反的后果：`az-Arab`（阿塞拜疆语，阿拉伯字母）按语言判成 LTR，整屏不镜像；反过来 `fa-Latn` 被镜像成 RTL。用 Unicode 属性猜更糟：ICU 升级会悄悄改变行为，而没有测试会发现。
9. **持久化是宿主注入的协议，本模块不依赖任何存储模块。**
   违反的后果：`check-module-graph.swift` 立刻红；更实质的是"只想读一个语言设置"的宿主被迫接受整套文件存储配置（Root 目录、`KeyPolicy`、迁移），而这两件事毫无关系。
10. **`setOverride` 的顺序固定为：校验 → 持久化 → 应用 → 发布。被拒绝的调用什么都不改**（不写存储、不调 applier、不发事件、不动 `currentValue`）。
    违反的后果：先写后校验会让非法值留在磁盘上，下次启动解析不出来；先应用后持久化则可能在应用抛错时留下"这次生效了但下次不会"的状态。
11. **applier 失败**不回滚**已存储的偏好：存储是真相。**
    违反的后果：回滚会让"我们下次启动会怎么做"与"我们告诉用户他选了什么"分叉——用户重试还是失败，最后磁盘上什么都没有，下次启动语言自己变回去。`DefaultsLanguageApplier` 的 `.relaunchRequired` 是**正常路径**，不是异常，更不能被当成"没生效所以撤销"。
12. **`DefaultsLanguageApplier` 必须诚实：写了 `AppleLanguages`，但返回 `.failure(.relaunchRequired)`。**
    违反的后果：返回 `.success` 等于告诉调用方"App 现在是法语了"，而 UI 还是英语，调用方于是跳过"重启后生效"这句唯一正确的提示。
13. **`currentValue` 同步、`current` 首条同步 yield；之后只在 `(tag, source)` 变化时发。**
    违反的后果：改成 `actor` 后，每个读语言的地方都要进 `Task`，首帧渲染出错误语言再闪一下；而"每次 `setOverride` 都发"会让设置页每次点击都重渲染整棵树。
14. **锁内不 `await`；`NSLock` 只在同步作用域里加解。**
    违反的后果：死锁；且 `NSLock.lock()` 在 async 上下文里已标 `NS_SWIFT_UNAVAILABLE_FROM_ASYNC`（Swift 6 是编译错误，现在是警告）。
15. **`systemPreferences` 是注入的闭包，默认才读 `Locale.preferredLanguages`。**
    违反的后果：测试读真实 OS 的语言列表 → 在中文机器上绿、在英文 CI 上红，而且没人知道是哪条断言在赌环境。

## 最小用法（可直接复制）

组合根建一次（工程里通常放在 `Composition.swift`），所有需要语言的窗口共享这一个实例。

```swift
import AppKitCommon
import AppKitI18n
import SwiftUI

/// ① 这个 build 真正随包发布的语言，最想用的排前面。
enum AppLanguages {
    static let supported = ["en", "pt-BR", "zh-Hans"]
    static let defaultTag = "en"
}

/// ② 持久化：一行 UserDefaults 就够（也可以换成一键的 `AppKitFiles` `ObjectStore`）。
final class DefaultsLanguageStore: LanguageStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "app_language_override"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func readOverride() async -> String? { defaults.string(forKey: key) }

    func writeOverride(_ tag: String?) async {
        if let tag {
            defaults.set(tag, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}

// ③ 组合根：建一次。
let languagePreference = LanguagePreference(
    supported: AppLanguages.supported,
    defaultTag: AppLanguages.defaultTag,
    store: DefaultsLanguageStore(),
    // 两条都要：下一个 launch 用 AppleLanguages，这一次 launch 用 SwiftUI 环境（见 ④）。
    applier: DefaultsLanguageApplier()
)

// ④ 启动时（deferred 组）：把存储里的选择读回来。读不到就是"跟随系统"，不会失败。
await languagePreference.load()

// ⑤ 根视图：把解析出的 locale 塞进环境。用户切语言后 .task 里重新 setOverride 会触发重渲染。
struct AppRoot: View {
    @State private var locale = Locale(identifier: AppLanguages.defaultTag)

    var body: some View {
        ContentView()
            .environment(\.locale, locale)
            .task {
                for await resolved in languagePreference.current {
                    locale = resolved.locale          // 这一次 launch 立即生效
                }
            }
    }
}

// ⑥ 设置页的动作：切换 / 回到跟随系统。
func chooseLanguage(_ raw: String?) async -> String? {
    switch await languagePreference.setOverride(raw) {
    case .success:
        return nil                                  // 已经生效（NoOpLanguageApplier，或宿主自己重渲染）
    case let .failure(error):
        guard let error = error as? I18nError else { return "Unexpected failure" }
        switch error.kind {
        case .relaunchRequired:
            return "Restart the app to finish switching."   // 保存了，但这次 launch 不会变
        case .unsupportedLanguage, .invalidLanguageTag:
            return error.localizedDescription               // 什么都没改
        }
    }
}

// ⑦ 格式化与方向：永远传 tag，不传 nil，也不读 Locale.current。
let stamp: Int64 = 1_772_703_000_000              // 2026-03-05T09:30:00Z
let de = LanguageTag(raw: "de-DE")!
precondition(LocaleFormatter.formatDecimal(1000.5, tag: de) == "1.000,5")
precondition(LocaleFormatter.formatPercent(0.25, tag: de).hasSuffix("%"))
// 面向用户：不传时区 = 用户自己的时区。
let forDisplay = LocaleFormatter.formatDate(epochMillis: stamp, tag: de, pattern: .shortDate)
// 要断言/要落盘：显式传时区，输出才与设备无关。
precondition(
    LocaleFormatter.formatDate(
        epochMillis: stamp, tag: de, pattern: .shortDate, timeZone: LocaleFormatter.utc
    ) == "5.3.2026"
)
precondition(!forDisplay.isEmpty)
precondition(RightToLeft.isRightToLeft(LanguageTag(raw: "ar-EG")!))
```

只想要"跟随系统 + 正确渲染"、不想切语言时，整个模块可以只用到一个类型：

```swift
import AppKitI18n

let resolver = LanguageResolver(supported: ["en", "pt-BR"], defaultTag: "en")
let resolved = resolver.resolve(systemPreferences: ["pt", "en"], override: nil)
precondition(resolved.tag.raw == "pt-BR")              // "pt"（没写地区）→ 降级到 "pt-BR"
precondition(resolved.source == .systemDegraded)       // 值得在诊断里看一眼：通常是内容缺口
let plan = resolver.fallbackChain(systemPreferences: ["pt", "en"], override: nil)
precondition(plan == ["pt", "en"])                     // 实际尝试顺序（去重后，末尾是默认值）

// 注意 "pt-PT" 不会降级到 "pt-BR"：双方都写了地区且不同，就是不同语言变体 → 落到 "en"。
precondition(
    resolver.resolve(systemPreferences: ["pt-PT", "en"], override: nil).tag.raw == "en"
)
```

### 只想切换"下一次启动"的语言

保留 `DefaultsLanguageApplier`，不要用 `.environment(\.locale,)` 重渲染，把 `.relaunchRequired`
翻译成"重启后生效"的文案即可。这条路线上 `LanguagePreference.current` 依然会发出新值——它描述的是
**存储的偏好变了**，不是"UI 已经换了"（见不变量 11/13）。

## 常见坑 / 不要做

- **不要在 `LanguagePreference` 里读 `Locale.preferredLanguages`。** 那是 `systemPreferences` 默认参数的活；读死在里面，测试就只能赌机器语言（不变量 15）。
- **不要把 `setOverride` 的失败当成"什么都没发生"就丢掉。** `.relaunchRequired` 是正常路径，必须转成 UI 提示；只有 `.unsupportedLanguage` / `.invalidLanguageTag` 才是"没改"。
- **不要在 applier 失败时把存储改回去。** 见不变量 11。
- **不要给 `DefaultsLanguageApplier` 加"写完之后读回来验证"的逻辑然后返回 `.success`。** 读到的是磁盘上的值，不是这个进程正在用的语言——那正是它要说清楚的事。
- **不要给 `DatePattern` 加一个带格式串的 case**（`case custom(String)`）。加回来就等于把 `YYYY`/`yyyy` 的事故重新交给宿主，而这个枚举存在的唯一理由就是挡住它。
- **不要改成 `Calendar.current` / `Locale.current`。** 见不变量 6：泰国佛历用户的"2026"会变成"2569"，这种 bug 在开发机上永远复现不了。
- **不要把默认时区改回 UTC。** 那是"看起来更确定"的陷阱：UTC+9 的用户看到 23:30 的记录变成前一天。默认是用户时区；要确定性的调用点自己传 `timeZone:`（这条和 Android 侧 `DateFormat` 用 JVM 默认时区是同一个选择）。
- **不要在测试里省略 `timeZone:` 再去断言精确字符串。** 那种断言只在跑测试的那台机器的时区上成立，换台 CI 就红；`snapshotOutputs()` 里显式传 zone 就是为了让"环境改不动输出"这句话真的成立。
- **不要用 `setLocalizedDateFormatFromTemplate` 的返回值直接喂 `dateFormat` 而不检查 `Y`。** ICU 现在不会产出 `Y`，但那是 CLDR 数据的性质，不是契约；`replacingWeekYearUnits` 是那条把"通常"变成"一定"的锁。
- **不要在 `RightToLeft` 里查 Unicode 属性表。** 见不变量 8；要加语言/脚本就加进闭合集合并补一条测试。
- **不要把 `LanguageTag.matches` 用在用户覆盖上。** 覆盖走 `isExactly`（不变量 3）。
- **不要在 `LanguagePreference` 里 `import SwiftUI` / `UIKit`。** 它是纯 Foundation 层；`.environment(\.locale,)` 是宿主的活（文档里的 ⑤ 属于宿主示例）。
- **不要让 `load()` 变懒。** 它同步地给出"系统答案"（一个合法的、可能过时的读法），不调 `load()` 就等于忽略用户在设置页选过的语言。
- **不要把 `rejectedSupported` 丢掉。** 它是"我们发布了 6 种语言但我们只认得 5 种"的唯一信号；宿主测试里断言它为空，等于给自己加了一道 CI。

## 测试

```bash
cd ios
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer   # 没有 Xcode 的 XCTest 就跑不起来

# 全量跑，然后按 suite 名 grep —— 这台工具链上 `swift test --filter <类名>` 匹配不到任何用例，
# 会安静地跑 0 个用例（`Executed 0 tests`）并以 0 退出，别被它骗了。
swift test 2>&1 | grep -E "AppKitI18nTests\." | grep -E "' passed |' failed "
```

成功判据：输出里 `Test Suite 'AppKitI18nTests.xctest' passed`，且 69 条用例全部 `passed`；`swift tools/check-module-graph.swift` 退出码 0。

七个文件，69 条用例，每条都守一条不变量：

- `core-i18n/ios/Tests/AppKitI18nTests/LanguageTagTests.swift`（14 条）：解析矩阵（`en`/`en-US`/`zh-Hans-CN`/`es-419`）、大小写归一（`SR-latn-rs` → `sr-Latn-RS`）、去首尾空白、变体/扩展/私用区被丢弃、拒绝空串与全空白、拒绝空子标签（`en--US`）、拒绝超长（35 字节边界两侧都测）、拒绝下划线与非 ASCII、拒绝纯数字与含数字语言、拒绝第二个脚本/地区、`description`/`rawValue` 等于归一化标签、`matches` 的放宽规则、双方都有脚本/地区时必须相等、跨语言永不匹配。
- `core-i18n/ios/Tests/AppKitI18nTests/LanguageResolverTests.swift`（13 条）：覆盖赢过系统列表；**覆盖永不降级**（`pt` 对 `["en","pt-BR"]` 回落到系统）；`supports` 就是精确成员判定；不支持的覆盖回落到系统；畸形覆盖回落到系统；首个可答系统偏好赢过更靠后更精确的；`systemExact` 与 `systemDegraded` 的区分；全不匹配 → `appDefault`（含空列表与全空白）；**"结果永不被支持"的矩阵**（12 组系统列表 × 7 个覆盖）；不支持的 `defaultTag` 被钳到 `supported.first`；合法的 `defaultTag` 被保留并归一化；`supported` 里的非法条目进 `rejectedSupported` 而不致命；双方都有地区时地区必须相等。
- `core-i18n/ios/Tests/AppKitI18nTests/LanguageFallbackChainTests.swift`（5 条）：顺序就是尝试顺序（覆盖 → 系统 → 默认）；丢弃非法条目并去重；末尾恒为默认值且列表永不为空；每个元素都是合法且已归一化的标签；链上的位置与 `resolve` 停下那一步一致。
- `core-i18n/ios/Tests/AppKitI18nTests/RightToLeftTests.swift`（6 条）：RTL 语言表；LTR 语言表；**显式脚本双向优先**（`az-Arab`/`en-Arab` 是 RTL，`az-Latn`/`ar-Latn`/`fa-Latn` 不是）；地区无关；默认脚本非 RTL 的语言（`az`/`ku`/`pa`）不是 RTL；`iw`/`ji` 这类旧代码仍是 RTL。
- `core-i18n/ios/Tests/AppKitI18nTests/LocaleFormatterTests.swift`（13 条）：小数点与分组随 tag 变；不按 3 位截断小数；百分比入参是分数且拉定语区符号位置（`25%` vs `25\u{00A0}%`）；`ar-EG` 用阿拉伯数字与 `٪`；日期字段顺序随语区；`timeOnly` 不含日期；**解析出的模式永不含 `Y` 且日期模式必含 `y`**；**2028-01-01 渲染成 2028 而不是周年 2027**（先断言该时刻确实属于 ISO 2027 周，否则 fixture 无效）；**时区决定一个瞬间属于哪一天**（注入 `+09:00` 与 `Asia/Tokyo`：23:30Z 在 UTC 是 12/31、在东京是 1/1）；**默认时区就是用户时区**（断言等于 `TimeZone.current`，UTC 进程上 skip）；格式化不读进程 locale（用非环境 tag 证明）；**显式时区下，默认时区/C locale 被改成敌对值后输出不变**；**`Locale.current`/`Calendar.current` 被改成泰国/佛历后输出不变**（改不动时 skip，见覆盖缺口）。
- `core-i18n/ios/Tests/AppKitI18nTests/LanguagePreferenceTests.swift`（12 条）：`current` 首条立刻到；不支持的覆盖 → 失败且存储/applier/事件/`currentValue` 全不动；畸形覆盖 → `.invalidLanguageTag` 且什么都不改；支持的覆盖 → 持久化 + 应用 + 广播；**覆盖不被加宽到地区变体**（`pt` 被拒，支持 `pt` 后同一调用成功）；覆盖以归一化形式持久化；未发布地区被拒；`setOverride(nil)` 回到系统且存储确实写入 `nil`；**applier 失败不回滚**（存储仍是新值、`currentValue` 仍是新语言）；重复同样的覆盖不重复广播；`load()` 采纳存储值并广播；空存储 = 跟随系统。
- `core-i18n/ios/Tests/AppKitI18nTests/DefaultsLanguageApplierTests.swift`（6 条）：key 就是文档里的 `AppleLanguages`；写入单元素数组并返回 `.relaunchRequired`；写入前归一化；`nil` 删除 key；非法标签不写入并返回 `.invalidLanguageTag`；门面 + 真实 applier 的端到端（存储有值、`currentValue` 更新、调用方被告知要重启）。

- **没测到的**（改这些地方要自己补）：
  - **`replacingWeekYearUnits` 本身**：现在所有 OS 的 ICU 都把 `yMd`/`yMMMMd`/`yMdjm`/`jm` 解析成 `y`，从 CLDR 数据触发不出 `Y`，所以这条重写没有测试能钉住它。被钉住的是**结果**（`dateFormatPattern` 永不含 `Y`；2028-01-01 渲染成 2028）。谁要改这个函数，得先人为把 skeleton 改成 `YMMd` 跑一遍（见不变量 7）。
  - **`supported` 为空时 `preconditionFailure`**：XCTest 里没法断言 trap（会杀掉整个测试进程）。它是一行显式的编程错误检查，评审时看这一段就够了。
  - **`Locale.current` / `Calendar.current` 的改动是否真的生效**：那是平台行为，不是本模块的行为。那条测试在平台不刷新进程 locale 时 `XCTSkipUnless`；`testOutputIgnoresTheAmbientTimeZoneAndCLocale` 永远不 skip，并断言"环境确实动了"（新建的 `Calendar` 读到新时区），所以格式化器的独立性始终有人守着。
  - **"格式化不读进程 locale"的绝对形式**：敌对环境测试比较的是改动前后的两次快照（且显式传 `timeZone: LocaleFormatter.utc`），一个**始终**读错 locale 的实现会前后一致地错、从而过关。真正钉住它的是 `testFormattingDoesNotFallBackToTheProcessLocale`（用非环境 tag 断言精确输出）——加新格式化函数时，记得两边都补。
  - **默认时区在 UTC 进程里无法区分**：`testDefaultTimeZoneIsTheUsersZone` 断言"默认 == `TimeZone.current`"，在进程时区正好是 UTC 的机器上它与 `LocaleFormatter.utc` 无法区分，因此该机器上 skip。决定"哪一天"的是 `testTheTimeZoneDecidesWhichDayAnInstantBelongsTo`，它注入 `+09:00` 与 `Asia/Tokyo`，任何机器上都成立。
  - **真实 SwiftUI 重渲染**（`.environment(\.locale,)`）：`swift test` 跑在 macOS 上，没有 UI，也能不碰 `@State` 宏。
  - **宿主自己的 `LanguageStore` / `LanguageApplier` 实现**（UserDefaults 适配器、`AppKitFiles` `ObjectStore` 适配器、重启型 applier）：它们属于宿主，文档里的片段在 CI 里不参与编译。
  - **`UserDefaults` 真正跨启动的行为**（`AppleLanguages` 只在下一次启动被读取）：需要真机/模拟器重启进程才能验。

## 与 Android 的差异

**没有差异。** 类型名（`LanguageTag` / `ResolvedLanguage` / `LanguageResolver` / `RightToLeft` / `LocaleFormatter` / `DatePattern` / `LanguageStore` / `LanguageApplier` / `LanguagePreference` / `I18nError`）、`Source` 的四个 case、解析规则与大小写规范化、`matches` 的放宽规则、覆盖**永不**降级而系统列表才降级、系统列表按顺序先命中先赢、`defaultTag` 钳到 `supported.first`、空 `supported` 是编程错误、`setOverride` 的四步顺序、applier 失败不回滚、`rejectedSupported`、`fallbackChain` 的形状，全部逐项对齐；`formatDate` 的时区默认值两侧也都是**系统时区**。

机制层面的必然差异（不是语义差异，列出来是因为它们决定了实现长什么样）：

| # | Android（`:core-i18n`） | iOS（`AppKitI18n`） | 为什么 |
|---|---|---|---|
| 1 | 存储/applier 方法可以同步 | 同一对方法 `async` | 真实实现会落盘；Swift 里没有"保证不阻塞调用线程"的同步写法（和 `AppKitFlags` 的 `FlagCache` 同一个理由） |
| 2 | "让改动生效"通常是 `attachBaseContext` + `AppCompatDelegate.setApplicationLocales`，可以**当场**生效 | `DefaultsLanguageApplier` 写 `AppleLanguages`，**下一次 launch** 才生效，因此必须返回 `.relaunchRequired` | iOS 在进程启动时解析 bundle 语言；把"已保存"包装成"已生效"就是撒谎。要当场生效的宿主用 `.environment(\.locale,)` 自己重渲染 |
| 3 | 格式化走 `NumberFormat`/`DateFormat`（JVM/ICU），时区默认 JVM 默认时区 | 走 `NumberFormatter`/`DateFormatter`（Foundation/ICU），`formatDate` 默认 `TimeZone.current` | 同一套 CLDR 数据，不同 API；`DatePattern` 在两侧都解析成同一组 CLDR skeleton，所以"字段顺序随语区"的行为一致；**时区默认值两侧一致（系统时区，已对齐）** —— 要可复现输出的调用点两侧都要自己传 |

改任何一侧的名字或语义，先改另一边的同一个名字，再回来更新这张表和 `docs/ios-index.md` 的索引。
