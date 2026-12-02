# :core-i18n

## 这是什么 / 不是什么

应用内语言选择的**纯逻辑层**：BCP-47 tag 的解析与规范化、一次确定性的语言解析（用户覆盖 > 系统偏好 >
语言级降级 > app 默认）、RTL 判定、以及"永远按指定 locale 格式化"的数字/日期格式化。它回答的是
**"现在应该是哪个语言、为什么是它"**。

发布坐标 `com.github.sanatowhite.sdk:core-i18n:<version>`。唯一内部依赖是 `:core-common`
（`AppResult`），加上 `kotlinx-coroutines-core`（`StateFlow`）。

**不是**：

- **不认识 Activity、不认识 Compose、不带 AppCompat。** 把语言真正应用到平台（资源、布局、桌面图标
  文案）走 `LanguageApplier` 这一个接口，由宿主接线。本模块里没有任何 Activity 重启逻辑。
- **不带存储。** `LanguageStore` 由宿主注入（和 `:core-flags` 注入 `FlagCache` 是同一条理由），
  所以读一个语言设置不会把 `:core-files` / DataStore / 任何序列化格式拖进依赖图。
- **没有复数规则引擎、没有 CLDR 数据、没有字符串目录。** 复数、字符串选择属于宿主的 `resources`；
  本模块只管 tag 和格式化。
- **不做 A/B、不做远端下发语言。** 语言是本地设置。
- **不是全局单例。** `LanguagePreference` 是普通对象，谁构造谁持有；没有 `object` 可变状态。

## 一行接入

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-i18n:1.0.0")
}
```

## 最小可用接入（可直接照抄）

```kotlin
// 1. 声明这个 build 到底 ship 了哪些语言；顺序无关，第一个不是"优先级"，优先级在 resolve 里
val resolver = LanguageResolver(
    supported = listOf("zh-Hans-CN", "en", "pt-BR"),
    defaultTag = "zh-Hans-CN",   // 谁都不匹配时用它；写了个不支持的 tag 会退到 supported.first()
)

// 2. 三个可注入的面：存储、平台应用、系统偏好读取
val languagePreference = LanguagePreference(
    resolver = resolver,
    store = DataStoreLanguageStore(settings),            // 宿主实现，见下文
    applier = AppCompatLanguageApplier(),                // 宿主实现，见下文
    observeSystemPreferences = { LocaleList.getDefault().toLanguageTags().split(',') },
)

// 3. 冷启动读一次（就一次，本模块不自己起协程）
appScope.launch { languagePreference.load() }

// 4. 界面：当前语言 + 它从哪来
val current by languagePreference.current.collectAsState()
Text("${current.tag} (${current.source})")   // 例如 "pt-BR (UserOverride)"

// 5. 选择器：null = 跟随系统
scope.launch { languagePreference.setOverride("en") }
scope.launch { languagePreference.setOverride(null) }
```

`current` 在第一次 `load()` 之前的值是 `ResolvedLanguage(defaultTag, AppDefault)`——所以 UI 首帧就能
collect，不需要 loading 分支。

## 解析顺序（`LanguageResolver.resolve`）

| 顺序 | 尝试 | 命中时的 `source` |
|---|---|---|
| 1 | 用户的覆盖，且**精确**等于某个 supported tag | `UserOverride` |
| 2 | 系统偏好**按顺序**，第一个精确匹配 | `SystemExact` |
| 3 | 系统偏好**按顺序**，第一个语言+脚本兼容（地区无关） | `SystemDegraded` |
| 4 | `defaultTag` | `AppDefault` |

两条容易踩错的规则：

- **第 2 步跑完整个列表，第 3 步才开始。** 所以"系统偏好的第 2 项、逐字命中"胜过"系统偏好的第 1 项、
  只能近似匹配"。`[pt-PT, pt-BR]` + 只 ship `pt-BR` → `pt-BR / SystemExact`，不是 `SystemDegraded`。
- **覆盖不做降级。** 用户选了 `pt` 而本 build 只 ship `pt-BR` 时，`pt` 被当作"不支持"忽略，回落到系统，
  而不是悄悄改成 `pt-BR` 继续当作用户的选择。理由：上一版留下的过时覆盖会一直压住用户真实的系统设置，
  而且 `Source` 里没有一个值能诚实地描述"用户选的 pt 但生效的是 pt-BR"。

**不变量：任何路径返回的 tag 一定是 `supportedTags` 的成员**——包括构造时传了一个不支持的
`defaultTag`（会退到 `supported.first()`）、系统偏好里塞了垃圾字符串（跳过）、以及 `fallbackChain`
里那些非法项（丢掉）。

`fallbackChain(systemPreferences, override): List<String>` 就是上表 1→2→4 会依次尝试的 tag 清单
（规范化、去重、去掉非法项、以 `defaultTag` 结尾），给 debug 屏打印一行用的。降级步骤不会把
supported 里每个 tag 都列出来——那会把关键信息埋掉。

## 公开 API

- `LanguageTag` — `raw` / `language` / `script` / `region`；`parse(raw): AppResult<LanguageTag>`、
  `matches(other)`、`toString()`（规范形式）。相等按规范形式比，`pt-br == pt-BR`。
- `LanguageCandidate(systemPreferences, override = null)` — 解析输入（supported 在 resolver 上）。
- `LanguageResolver(supported, defaultTag)` — `resolve(...)` / `fallbackChain(...)` / `isSupported(tag)` /
  `supportedTags` / `defaultTag`。
- `ResolvedLanguage(tag, source)` + `ResolvedLanguage.Source { UserOverride, SystemExact, SystemDegraded, AppDefault }`。
- `RightToLeft.isRightToLeft(tag)` — 显式脚本优先，否则查语言表；两张表都是封闭的。
- `LocaleFormatter.formatDecimal(Double, tag)` / `formatPercent(Double, tag)` /
  `formatDate(Long, tag, DatePattern)`；`DatePattern { ShortDate, LongDate, ShortDateTime, TimeOnly }`。
- `LanguagePreference(resolver, store, applier, observeSystemPreferences)` — `current` / `load()` /
  `setOverride(tag?)`。
- `LanguageStore` + `NoLanguageStore` / `InMemoryLanguageStore`；`LanguageApplier` + `NoOpLanguageApplier`。
- `FrameworkLocaleApplier(context)` — API 33 `android.app.LocaleManager` 实现（不含 AppCompat）。
- `LanguageError { InvalidTag, UnsupportedLanguage, StoreWriteFailed }`、
  `LanguageApplierError { UnsupportedApi, PlatformRejected }` — 两个 sealed 家族都是 `Exception`，
  但只通过 `AppResult.Failure` 返回，不会从 API 里抛出来。

### `LanguageTag.parse` 接受/拒绝什么

接受：`en`、`EN-us` → `en-US`、`pt-br` → `pt-BR`、`zh-hans-cn` → `zh-Hans-CN`、`SR-latn-rs` → `sr-Latn-RS`、
`sr-Latn`、`es-419`、`fil`。

拒绝（`LanguageError.InvalidTag`）：空/纯空白、超过 35 字符、非 ASCII 字母数字（`en_US`、`en US`、`é-ES`）、
空子标签（`en--US`、`-en`、`en-`）、语言子标签不是 2–8 个字母（`123`）、第四段既不是 4 字母脚本也不是地区
（`en-US-POSIX-x`、`zh-Hans-Latn-CN`）、以及变体/扩展/私有用途（`en-a-bbb`）——本模块对这些没有数据。

### `setOverride` 的四步与各自的失败语义

1. **校验**：`InvalidTag` / `UnsupportedLanguage` → **什么都不变**（不写盘、不调 applier、不发新值）。
2. **持久化**：`LanguageStore` 抛异常 → `StoreWriteFailed`，同样什么都不变。
3. **发布**：`current` 变成新的解析结果。
4. **应用**：`LanguageApplier` 拿到的就是你选的那个 tag（`null` = 跟随系统），它的 `AppResult` 原样返回。

**存储是真相。** 第 4 步失败时**不回滚**：用户的选择已经落盘，下次启动仍然生效，`current` 也照实反映
落盘值（否则它和磁盘不一致，重进页面看到的是另一个语言）。失败只意味着"这次没立刻生效"，宿主据此提示
"重启后生效"即可。

## 宿主实现一：`LanguageApplier` 的三种写法

### A. 跟随系统（不碰平台）

```kotlin
val applier = NoOpLanguageApplier()   // 永远 Success，语言设置仍然落盘并反映在 current 里
```

适用：Compose 宿主自己按 `current` 换字符串表、截图/预览 harness、只在测试里跑的逻辑。

### B. AppCompat（API 24–32 唯一能用的路径，宿主侧）

本模块**不带** AppCompat，所以这一段只能待在宿主里。`AppCompatDelegate` 在 pre-T 上靠自己的
`AppLocalesMetadataHolderService` 持久化 locale，所以它和 `LanguageStore` 是两套持久化——两者都要写，
否则"重启后 `current` 说 pt-BR、系统资源却是 en"：

```kotlin
class AppCompatLanguageApplier : LanguageApplier {
    override suspend fun apply(tag: LanguageTag?): AppResult<Unit> {
        val locales =
            if (tag == null) LocaleListCompat.getEmptyLocaleList() else LocaleListCompat.forLanguageTags(tag.toString())
        AppCompatDelegate.setApplicationLocales(locales)   // pre-T 会重建 Activity
        return AppResult.Success(Unit)
    }
}
```

约束（和 `feature-settings` 里那份 `LocaleManager` 完全一致）：消费方 Activity 必须是 `AppCompatActivity`；
pre-T 调用会重建 Activity，页面瞬态状态要用 `rememberSaveable`。

### C. API 33 框架 `LocaleManager`（本模块自带的 `FrameworkLocaleApplier`）

```kotlin
val applier = FrameworkLocaleApplier(context)        // 33+ 直接用；24–32 返回 UnsupportedApi(33)
```

宿主侧前置条件（本类替不了）：`res/xml/locale_config.xml` 列出所有 ship 的 tag、manifest 上
`android:localeConfig` 指向它、Activity 能接受系统重建。tag 不在 `localeConfig` 里 → 平台抛异常 →
`LanguageApplierError.PlatformRejected`。

### 和 `feature-settings` 的 `LocaleManager.kt` 是什么关系

`feature-settings/android/src/main/kotlin/io/sanato/appkit/feature/settings/LocaleManager.kt` 是早期做法：
一个 `object` 直接调 `AppCompatDelegate.setApplicationLocales`，**没有**解析、没有 supported 列表、
没有 `Source`、没有"降级/默认"的概念。本模块取代的是那部分**逻辑**（"现在该用哪个 tag"、"重启后该用
哪个 tag"、"跟随系统到底解析成了什么"），而不是那一行 AppCompat 调用——那一行仍然是宿主示例（上面 B）。
两者可以共存：页面层继续调 AppCompat，解析和持久化交给 `LanguagePreference`。

## 宿主实现二：`LanguageStore`

```kotlin
class DataStoreLanguageStore(private val settings: DataStore<Preferences>) : LanguageStore {
    override suspend fun readOverride(): String? =
        settings.data.first()[stringPreferencesKey("app_language")]

    override suspend fun writeOverride(tag: String?) {
        settings.edit { prefs ->
            val key = stringPreferencesKey("app_language")
            if (tag == null) prefs.remove(key) else prefs[key] = tag
        }
    }
}
```

契约：只存覆盖值（`null` = 跟随系统）；**读不出来就当没有覆盖**（本模块对 `readOverride` 抛异常的处理
就是 `null`，不会让 `load()` 失败）；写抛异常则 `setOverride` 返回 `StoreWriteFailed` 且不应用。

## 格式化：为什么不能用默认 locale

`String.format("%.1f", x)`、`NumberFormat.getNumberInstance()`（无参）、`SimpleDateFormat("...")`
（无参）都读**进程** locale。App 被用户切成 `de-DE` 而设备是 `en-US` 时，它们会打印 `1.5`，而同一屏
的其他文案是德语的 `1,5`。本模块的三个格式化函数永远用 `LanguageTag` 对应的 `Locale`：

```kotlin
LocaleFormatter.formatDecimal(1234.5, tag("en-US"))   // "1,234.5"
LocaleFormatter.formatDecimal(1234.5, tag("de-DE"))   // "1.234,5"
LocaleFormatter.formatPercent(0.25, tag("de-DE"))     // "25 %"（0.25 是"比例"，不是 25）
LocaleFormatter.formatDate(epoch, tag("de-DE"), DatePattern.LongDate)   // "1. Januar 2021"
```

`DatePattern` 是枚举而不是 pattern 字符串：`YYYY`（周历年）写成 `yyyy`（日历年）是这类代码的经典 bug，
只在跨年的那一周显形（2021-01-01 会印成 2020）。枚举让这个错误无法表达，`LocaleFormatterTest` 就盯着这一天。

时区刻意用进程默认，不用地区推：`pt-BR` 用户在日本，要的是东京时间。

## 不要"优化"掉的地方

1. **`NumberFormat`/`DateFormat` 每次调用新建。** 它们可变且非线程安全，缓存共享实例是并发 bug；格式化
   不是热路径。
2. **覆盖不降级**（见上）。改成降级会让 `Source` 撒谎。
3. **RTL 不试探。** 用 `Character.getDirectionality` 之类的启发式在语言层面是错的（`ku` 库尔德语两种
   书写方向都有）。两张封闭表 + 显式脚本优先，是唯一可解释的答案。
4. **`require(supported.isNotEmpty())`。** 一个没有任何可解析目标的 resolver 无法满足"永不返回不支持的
   tag"，构造期炸掉比运行期返回随机值好。
5. **`FrameworkLocaleApplier` 的低版本分支单独放在 `@RequiresApi(33)` 的嵌套 object 里。** 直接写在
   同一个方法里会让 API 24–32 的设备在校验阶段去解析 `android.app.LocaleManager`。

## AI 执行：验证这一段（可直接照抄）

```bash
cd <repo root>

# 1. 单测（49 个）。成功判据：BUILD SUCCESSFUL，且
#    core-i18n/build/test-results/testDebugUnitTest/*.xml 里 failures="0" errors="0"
./gradlew :core-i18n:testDebugUnitTest

# 2. 公开 API 快照。改了公开签名才需要 apiDump，然后把 core-i18n/android/api/core-i18n.api 一起提交
./gradlew :core-i18n:apiDump
./gradlew :core-i18n:apiCheck          # 判据：BUILD SUCCESSFUL（说明改动是纯增量）

# 3. 格式化与 lint。spotlessApply 在根项目上是全仓库任务；只想确认自己的文件时先跑 spotlessCheck
./gradlew spotlessApply
./gradlew :core-i18n:lintDebug         # 判据：core-i18n/build/reports/lint-results-debug.txt 里 "No issues found."

# 4. 模块边界。判据：BUILD SUCCESSFUL（:core-i18n 只允许依赖 :core-common）
./gradlew verifyModuleGraph
```

只跑 `:core-i18n:*` 的任务：`feature-settings` / `app` / `ios` 常被别的改动占着。

## 测试覆盖了什么、没覆盖什么

| 不变量 | 守卫它的测试 |
|---|---|
| 解析/规范化矩阵 + 全部拒绝形态 | `LanguageTagTest` |
| 解析顺序、`Source` 归属、永不返回不支持的 tag、`fallbackChain` 顺序 | `LanguageResolverTest` |
| RTL 两张表 + 脚本优先 + 大小写无关 | `RightToLeftTest` |
| 同一数值在不同语言下不同、百分号位置、永不产生周历年、**忽略 `Locale.setDefault`** | `LocaleFormatterTest` |
| `setOverride` 四步各自的失败语义、存储是真相、`null` = 跟随系统 | `LanguagePreferenceTest` |
| 低于 API 33 的 applier 报 `UnsupportedApi` | `FrameworkLocaleApplierTest`（Robolectric @ sdk 24） |

**覆盖缺口（写在这里而不是假装有测试）**：

- **API 33+ 真正生效的路径没有自动化测试。** `FrameworkLocaleApplier` 的 33+ 分支要在 API 33 及以上的
  设备/模拟器上才能验证（Robolectric 的 `ShadowLocaleManager` 只记录调用，证明不了系统真的重建了
  Activity 并换了资源）。当前只有 `SDK_INT < 33` 的守卫有测试。要验证 33+ 请用真机或 API 33 模拟器：
  选德语 → 杀进程重进 → 系统设置里看 app 语言是否仍是德语。
- **"宿主 truly 重建了 UI"不属于本模块。** 本模块交付的是解析结果，重启行为是 appcompat / 框架的事，
  在 `feature-settings` 那一侧验证（pre-T 的 Activity 重建 Robolectric 也测不出来）。
- **时区**跟随进程默认，没有测试把时区当输入（测试里显式固定 UTC 后还原），因为它不是本模块的输入。
