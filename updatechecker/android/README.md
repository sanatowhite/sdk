# :updatechecker

## 这是什么 / 不是什么

一个轻量级 Android 应用内更新检查库:请求一个远程 JSON,和当前 `versionCode` 比较,有新版本就让消费方展示更新弹窗,下载 APK、校验 SHA256、引导安装。发布坐标是 `com.github.sanatowhite.sdk:updatechecker:<version>`——现在和仓库里其余 18 个 SDK 模块同属一个统一发布集/同一个 tag(见 ADR 0008),不再是当年那个独立镜像仓库(`com.github.sanatowhite:version-check-sdk`,已废弃且对应的 tag 已删除,不再解析)。零内部模块依赖仍然是这个模块独有的硬约束(见下面的"四条铁律")。

**不是**:不含 UI(下载进度/更新弹窗由消费方自己用 `UpdateDownloadState`/`UpdateResult` 拼);不做认证;不依赖 OkHttp/Retrofit(刻意保持零第三方依赖,只用 `HttpURLConnection` + `org.json`);不依赖本仓库任何其他模块(硬约束,见下)。

## 独立引入

```groovy
// settings.gradle 加 JitPack 仓库
dependencyResolutionManagement {
    repositories {
        maven { url 'https://jitpack.io' }
    }
}
```

```groovy
dependencies {
    implementation 'com.github.sanatowhite.sdk:updatechecker:1.0.0' // 版本号对应仓库统一的 SDK tag(裸 semver,不带 v 前缀)
}
```

想一次引入多个模块并保持版本对齐,用 `:sdk-bom`(见根 README):`implementation(platform('com.github.sanatowhite.sdk:sdk-bom:1.0.0'))` 之后这里就不用再写版本号。

配套的静态发行仓库是 [sanatowhite/version_check](https://github.com/sanatowhite/version_check)——一个"轻量应用商店":推 release APK + 更新 JSON 上去,已装旧版的用户通过 `raw.githubusercontent.com` 拉取 JSON 得知新版本、下载链接和 SHA256。

## AI 接入指南(可直接执行)

**要不要用这个模块**:想要"应用内检查更新"能力,且不想自己搭一套下载/校验/安装流程时用。想要 Compose UI 而不是原生 `AlertDialog`,用 `:feature-update`(它内部就依赖这个模块,`UpdateCheckHost` 一行接入)。

**接入步骤(裸用这个模块,原生 UI)**:
1. 加坐标(见上方"独立引入"的两个代码块)。
2. 照抄本文件"API 用法"一节的三个代码块(检查更新 / 自动检查节流 / 弹窗下载校验安装)。
3. 把 `CONFIG_URL` 换成自己的更新配置 JSON 地址,JSON 字段按下面"远程 JSON 契约"表格来。

**验证**:`./gradlew :updatechecker:test` 通过;真机上指向一个真实可访问的测试 JSON,确认 `check()` 返回 `UpdateResult.Available`/`UpToDate`/`Error` 符合预期(伪造一个比当前 `versionCode` 大的值触发 `Available`)。

**不要做的事**:不要给这个模块加认证/token 刷新;不要换成 OkHttp/Retrofit(见下面"四条铁律")。

## 公开 API

- `UpdateChecker(context, configUrl)` / `UpdateChecker(context, configUrl, fetcher)` — `suspend fun check(): UpdateResult`。
- `UpdateResult` — sealed:`Available(info)` / `UpToDate` / `Error(message)`。
- `UpdateInfo` — `versionCode`/`versionName`/`apkUrl`/`sha256`/`releaseNotes`/`force`。
- `ConfigFetcher` — 接口,默认实现 `HttpConfigFetcher`;测试时可以自己实现注入。
- `Sha256Verifier.matches(file, expectedHex)`。
- `UpdateDownloader(context)`(**Phase 8 新增**)——`fun download(info): Flow<UpdateDownloadState>` 带进度的下载(下载完成后做包名/签名/版本/摘要校验),`fun install(file)` 引导安装(装之前重新校验一次,并从私有存储的副本装)。旧的 `ApkDownloader` 是 internal 且无进度,新增这个类是为了给消费方一条能观察进度的公开路径,不是替换。
- `AutoCheckPolicy(store, now)` / `AutoCheckPolicy(context)` — 节流与"跳过版本"这两件事的唯一入口:`shouldAutoCheck()` / `markAutoChecked()` / `skipVersion(code)` / `lastAutoCheckDay` / `skippedVersionCode`。时钟和存储都可注入,见下面「每日一次的自动检查节流」。
- `AutoCheckStore` — 那两件事的存储接口;默认实现 `SharedPreferencesAutoCheckStore(context)`(与旧版本同一份 prefs 与 key),测试/自建存储用 `InMemoryAutoCheckStore()`。
- `UpdateDownloadState`(**Phase 8 新增**)——sealed:`Idle`/`InProgress(downloaded, total)`/`Verifying(file)`/`ReadyToInstall(file)`/`Failed(reason)`。

## API 用法

### 检查更新(协程,挂起函数)

```kotlin
lifecycleScope.launch {
    val result = UpdateChecker(context, CONFIG_URL).check()
    when (result) {
        is UpdateResult.Available -> UpdateChecker.showUpdateDialog(activity, result.info)
        is UpdateResult.UpToDate -> { /* 已是最新版本 */ }
        is UpdateResult.Error -> { /* 网络/JSON 错误,result.message 是原因 */ }
    }
}
```

- `check()` 内部会:请求 `configUrl` → 解析 JSON → 用 `PackageInfoCompat.getLongVersionCode` 读取当前 app 的 `versionCode` → 和远程 `versionCode` 比较(严格大于才算有更新)。
- 全程跑在 `Dispatchers.IO`,可以直接在主线程协程里调用。
- 任何异常(网络失败、JSON 格式错误、字段缺失)都会被捕获并转成 `UpdateResult.Error(message)`,不会抛出。

### 每日一次的自动检查节流

```kotlin
if (UpdateChecker.shouldAutoCheck(context)) {
    // 调用 check()
}
```

规则是"一个**本地日历日**最多自动查一次"，键是 `yyyy-MM-dd` 字符串而不是时间差——23:59
打开一次、00:01 再打开一次，两边都该能查；设备时钟回拨一天也只是"另一个日期"，不会把检查
永久锁死，也不会让节流当天失灵。

`check()` 无论成功、失败（`UpdateResult.Error`，网络/JSON 出错）**都会**记下"今天查过了"：
失败的尝试也算一次尝试，否则一个挂掉的配置端点会变成"每次启动都打一次网络"。想更早重试是
宿主的决定——手动调用 `check()` 本来就不看这个节流。

节流和"跳过这个版本"这两个事实现在有一个公开的家：`AutoCheckPolicy`。它接受可替换的存储和
可注入的时钟，所以宿主（和测试）不用去翻模块私有的 `SharedPreferences`：

```kotlin
val policy = AutoCheckPolicy(context)          // 生产：SDK 自己的 SharedPreferences

policy.lastAutoCheckDay                        // "2026-03-07"，没查过是 null
policy.skippedVersionCode                      // 用户跳过的版本号，没跳过是 null
policy.skipVersion(info.versionCode)           // 等价于 UpdateChecker.skipVersion(...)

// 测试/能力矩阵：换掉存储和时钟，跨午夜、回拨都能断言
val fake = AutoCheckPolicy(InMemoryAutoCheckStore(), now = { fixedMillis })
fake.markAutoChecked()
check(!fake.shouldAutoCheck())                 // 同一天第二次被抑制
```

- `shouldAutoCheck()` 只读不写，`markAutoChecked()` 才消耗当天的额度；宿主自己发请求
  （比如用自己的 `ConfigFetcher` 或自己的 UI 流程）时可以用 `UpdateChecker.markAutoChecked(context)`
  手动记账。
- `UpdateChecker.shouldAutoCheck(context)` / `UpdateChecker.markAutoChecked(context)` 仍然是默认
  实例的薄封装，行为与以前一致。
- `InMemoryAutoCheckStore` 给测试用；想接自己的存储就实现 `AutoCheckStore`（两个属性：
  `lastAutoCheckDay`、`skippedVersionCode`）。
- 节流只约束**自动**检查。用户在设置页点"检查更新"时无条件调 `check()`。

### 弹窗、下载、校验、安装

```kotlin
UpdateChecker.showUpdateDialog(activity, info)
```

`showUpdateDialog` 之后的整条链路都是 SDK 内部自动完成的,调用方不需要再处理:

1. 弹出 `AlertDialog`,标题带版本号,正文是 `info.releaseNotes`。`info.force == true` 时弹窗不可取消(拦截返回键、隐藏"稍后提醒"按钮)。
2. 用户点"立即更新" → 若 Android 8+ 且未授权"安装未知来源应用",先跳转系统设置页申请该权限;`startActivity` 抛 `ActivityNotFoundException` 时不会崩,而是把弹窗放回来。**从设置页回来后流程继续**(没授权就再弹一次弹窗、已授权就直接开始下载)——强制更新不会因为这一跳被跳过。
3. 用 `DownloadManager` 下载 APK 到 `getExternalFilesDir("apk_updates")`。下载任务用 `VISIBILITY_HIDDEN` + `setVisibleInDownloadsUi(false)`:**不发系统"下载完成"通知、不出现在系统下载列表里**,所以不存在"SDK 说校验失败,用户点系统通知直接装那份未校验的包"这条旁路。因为是隐藏下载,**本模块的 `AndroidManifest.xml` 必须声明 `android.permission.DOWNLOAD_WITHOUT_NOTIFICATION`**(normal,安装即授予)——Android 14+ 对 `VISIBILITY_HIDDEN` 做权限检查,缺失时 `enqueue()` 抛 `SecurityException("Invalid value for visibility: 2")` 直接让宿主闪退。
4. 下载完成广播到达后,**不直接信任广播**,而是用 `DownloadManager.query()` 二次确认下载状态确实是 `STATUS_SUCCESSFUL`(因为 Android 13+ 要求该广播用 `RECEIVER_EXPORTED` 注册,理论上任何 app 都能发送伪造广播),然后在 IO 线程上做完整校验(见下面「我们校验什么/不校验什么」)。
5. 任何一项校验失败 → 删掉下载到的文件 + `downloadManager.remove(id)` + Toast 失败原因,不安装。
6. 校验通过后,把字节复制到应用私有目录,通过 SDK 自己的 `FileProvider` 生成该副本的 `content://` URI,发起 `ACTION_VIEW` 安装 Intent(装的是副本,外部存储里那份被换掉也不影响)。

如果想要带进度的下载(而不是用 `showUpdateDialog` 的一体化弹窗流程),用 Phase 8 新增的 `UpdateDownloader`:

```kotlin
UpdateDownloader(context).download(info).collect { state ->
    when (state) {
        is UpdateDownloadState.InProgress -> // state.downloaded / state.total
        is UpdateDownloadState.Verifying -> // 校验中(包名/签名/版本/摘要)
        is UpdateDownloadState.ReadyToInstall -> UpdateDownloader(context).install(state.file)
        is UpdateDownloadState.Failed -> // state.reason 是具体原因,不是"失败了"
        UpdateDownloadState.Idle -> {}
    }
}
```

`download()` 的失败语义:任何校验不通过都**已经把文件删掉、把 DownloadManager 任务 remove 掉**才 emit
`Failed`;`install(file)` 会重新校验一次(见下),不符就删文件、不安装(它的公开签名返回 `Unit`,
拒绝只记日志,没有返回值可给)。校验读整个文件,所以 `download()` 里它跑在 `Dispatchers.IO`;
收集这个 flow 的 scope 是主线程也不会 ANR。

### 我们校验什么 / 不校验什么(安装之前)

**`sha256` 只能证明"文件没在传输中损坏",不能证明"这份 APK 是谁给的"**:`sha256` 和 `apkUrl` 来自
**同一份**配置文档,能把文档改掉的人也能把摘要一起改好。所以安装前 `ApkVerifier` 拿下载到的包和
**已安装的这个 App** 比四件事:

| 比对 | 怎么比 | 挡住什么 |
|---|---|---|
| 包名 | `getPackageArchiveInfo(...).packageName == context.packageName` | 换包名伪装成同一个 App 名的安装包 |
| 签名证书 | 包内证书的 SHA-256 集合 == 已安装 App 的证书 SHA-256 集合(集合比较,顺序无关;**多签名包要求全套匹配**,不能"匹配其中一个") | 更新源被接管后塞进来的别人签名的包 → 任意代码执行 |
| 版本号 | 包内真实 `longVersionCode` == 配置里声明的 `versionCode` | 配置说 8、实际给 7(降级到有漏洞的旧版) |
| 摘要 | `Sha256Verifier` 比 `info.sha256` | 传输损坏 / 截断 |

- `GET_SIGNING_CERTIFICATES` + `signingInfo.apkContentsSigners` 是 API 28+ 的路径;minSdk 是 24,
  所以 24–27 退回 `GET_SIGNATURES` + `PackageInfo.signatures`。读 flag 和读字段在同一个
  `SDK_INT` 分支里,不会出现"用新 flag 取、读旧字段"的错配。
- **签名轮换**(APK Signature Scheme v3):新包只带轮换后的证书时,只要该证书在已安装 App 的
  `signingCertificateHistory`(签名谱系)里就放行——否则正常轮换会把自己挡在门外。轮换只支持
  单签名,所以这条兜底同样限制在"两边各一个签名"的形状;多签名包仍然要求集合完全相等。
- **TOCTOU**:下载落点在外部存储、文件名可预测(`update-<versionCode>.apk`),API ≤ 29 上拿到
  `WRITE_EXTERNAL_STORAGE` 的应用能在"校验通过"到"用户点安装"之间换掉同名文件。因此
  `install(file)` 会**重新校验**(有校验记录时连摘要/版本一起比),并把通过校验的字节复制到
  应用私有目录(`filesDir/apk_updates`),装的是那份副本。
- **并发/线程**:校验是对整个文件的读 + `PackageManager` 解析,所以在 `download()` 里跑在
  `Dispatchers.IO`;`UpdateDownloadReceiver` 用 `goAsync()` + IO 线程,不在主线程算 SHA-256。

**不校验的**(不要以为它替你做了):

- **不校验证书链是否可信、证书是否由某个 CA 签发**——那是"签名校验",不是"信任校验"。这里回答的
  是更新场景真正需要的那个问题:"这份包和现在装着的这个,是同一个签名吗"。
- 不防设备已被 root / 进程被注入——那种前提下应用内任何校验都没有意义。
- 不校验 `versionName`、`minSdk`、APK 申请的权限有没有变化(要管这些得自己拿到 `UpdateInfo`
  再读 `PackageInfo`)。
- 不校验 APK 内容是否"良性"——只保证"是我们的下一个版本"。

### 只接受 https(行为变更)

`configUrl` 和 JSON 里的 `apkUrl` 现在**必须**是 `https`,否则 `check()` 直接返回
`UpdateResult.Error`,message 里带 `must be an https url`,不会发起请求。原因同上:明文 HTTP 的
配置在传输路径上就能被改,改完连 `sha256`/`versionCode` 都是自洽的——最后只剩签名比对在挡,
那不该是唯一一道。把 scheme 交给 `HttpURLConnection`/`DownloadManager` 的重定向实现细节去决定,
不如在 SDK 里明确拒绝。

**影响面**:如果本地/内网调试还在用 `http://` 的更新 JSON 或 APK 地址,现在会稳定失败(不崩、
不抛异常,就是 `UpdateResult.Error`)。改用 https(自签证书也行,只要设备信任)或者临时改代码。
`UpdateDownloader.download(info)` 对 `apkUrl` 有同样的检查,不符直接 emit `Failed`。

## 远程 JSON 契约

`UpdateConfigParser` 要求远程 JSON **必须**包含以下字段,缺一个就会抛 `MalformedConfigException`(被 `check()` 捕获并转成 `UpdateResult.Error`):

| 字段 | 类型 | 必需 | 说明 |
|---|---|---|---|
| `versionCode` | number(Long) | ✅ | 用于和本地 `versionCode` 比较 |
| `versionName` | string | ✅ | 展示在更新弹窗标题里 |
| `apkUrl` | string | ✅ | APK 直链,`DownloadManager` 直接下载这个 URL。**必须是 `https`**,否则 `check()` 返回 `Error` |
| `sha256` | string | ✅ | APK 的 SHA-256(hex,大小写不敏感),下载完成后强制校验。注意它只防传输损坏,不证明 APK 的来源——见「我们校验什么/不校验什么」 |
| `force` | boolean | ✅ | `true` = 强制升级,弹窗不可取消 |
| `releaseNotes` | string | ❌(默认空串) | 更新弹窗正文,建议中文用户可读的更新说明 |

示例:

```json
{
  "versionCode": 8,
  "versionName": "1.1.0",
  "apkUrl": "https://raw.githubusercontent.com/sanatowhite/version_check/main/sanato-diary-v1.1.0-code8-release.apk",
  "sha256": "3f9a...",
  "releaseNotes": "v1.1.0 更新内容\n- 新增私密日记转换\n- 修复若干问题",
  "force": false
}
```

## 与 sanatowhite/version_check 配合实现更新分发

`version_check` 仓库本身没有任何服务端逻辑,就是一个存放"每个 app 的更新 JSON + release APK"的 git 仓库,靠 `raw.githubusercontent.com` 当免费 CDN 用。整条链路:

```
宿主 app 发布新版本
  → 打 release APK
  → 生成一份符合上表字段的 JSON
  → 把 JSON 和 APK 推到 sanatowhite/version_check 仓库根目录
  → 宿主 app(所有已装旧版本的用户)启动时用本 SDK 请求这份 JSON 的 raw 链接
  → 发现 versionCode 更大 → 弹窗 → 下载 → 校验 → 安装
```

### 命名约定

`version_check` 仓库是**扁平结构**,同一目录下混放多个 app 的产物,靠文件名前缀区分:

- 更新 JSON:`<app-slug>_update_version.json`(例如 `sanato-diary_update_version.json`)
- APK:`<app-slug>-v<versionName>-code<versionCode>-release.apk`(例如 `sanato-diary-v1.1.0-code8-release.apk`)

`<app-slug>` 每个接入方自己定,只要在自己的发布脚本里固定下来即可(不同 app 的 slug 不同,互不冲突)。

### 每个 app 在仓库里只保留一个 APK

`version_check` 只是免费的 raw 文件托管,不是真正的对象存储,**同一个 app 的历史 APK 不需要留档**——旧版本用户升级后旧包就没有意义了,留着只会让仓库越来越大、clone 越来越慢。所以每次发布新版本时,推送新 APK 的**同时要删除该 app 之前推送的旧 APK**(按 `<app-slug>-v*-release.apk` 前缀匹配,只删自己 app 的,不动其它 app 的文件),仓库里始终保持"每个 app 恰好一个 APK + 一个 JSON"。

### 更新源仓库地址

- 网页 / clone:https://github.com/sanatowhite/version_check
- push 用 SSH remote:`git@github.com:sanatowhite/version_check.git`
- 客户端(本 SDK)实际请求的下载地址,规律是 `https://raw.githubusercontent.com/sanatowhite/version_check/main/<文件名>`——`git@github.com` 是**运维/发布方**推送用的地址,`raw.githubusercontent.com` 是**客户端 SDK**读取用的地址,两者指向同一个仓库,不要混淆。

### 完整发布步骤(AI 可以直接照抄执行,不依赖任何外部脚本)

下面每一步都是真实可执行的命令,把 `<占位符>` 换成具体值即可。

**准备好这几个值:**

- `APP_SLUG`:这个 app 自己定的短标识,一旦定下来以后每次发布都要用同一个(例如 `sanato-diary`、`fenfenbo`)。
- `VERSION_NAME` / `VERSION_CODE`:这次要发布的版本号,通常从宿主 app 的 `build.gradle`(`versionName` / `versionCode`)里读。
- `RELEASE_APK`:已经签名打好的 release APK 本地路径。
- `CHANGELOG_TEXT`:给用户看的中文更新说明。
- `FORCE`:是否强制升级(`true`/`false`),默认 `false`,只有重大安全修复等场景才设 `true`。

**1. clone 或更新本地对 `version_check` 的检出:**

```bash
# 第一次:
git clone git@github.com:sanatowhite/version_check.git /path/to/version_check_checkout
# 已经 clone 过:
cd /path/to/version_check_checkout
git fetch origin
git checkout main
git reset --hard origin/main   # 保证和远端一致,避免本地残留脏状态
```

**2. 算 release APK 的 SHA256(客户端安装前会校验这个值,必须准确):**

```bash
shasum -a 256 "<RELEASE_APK>" | awk '{print $1}'
```

**3. 删除这个 app 之前发布过的旧 APK(仓库里每个 app 只保留一个 APK,避免无限膨胀):**

```bash
cd /path/to/version_check_checkout
for f in "<APP_SLUG>"-v*-release.apk; do
  [ -e "$f" ] && git rm -q "$f"
done
```

只删 `<APP_SLUG>-v*-release.apk` 前缀匹配的文件,不要动其他 app 的产物。

**4. 按命名约定复制新 APK 进去:**

```bash
cp "<RELEASE_APK>" "/path/to/version_check_checkout/<APP_SLUG>-v<VERSION_NAME>-code<VERSION_CODE>-release.apk"
```

**5. 生成 / 覆盖这个 app 的更新配置 JSON**(文件名固定不变,所以直接覆盖写就天然只有一份,不需要额外删除旧 JSON):

```bash
cat > "/path/to/version_check_checkout/<APP_SLUG>_update_version.json" <<EOF
{
  "versionCode": <VERSION_CODE>,
  "versionName": "<VERSION_NAME>",
  "apkUrl": "https://raw.githubusercontent.com/sanatowhite/version_check/main/<APP_SLUG>-v<VERSION_NAME>-code<VERSION_CODE>-release.apk",
  "sha256": "<第2步算出来的sha256>",
  "releaseNotes": "<CHANGELOG_TEXT>",
  "force": <FORCE>
}
EOF
```

字段必须齐全(`versionCode`/`versionName`/`apkUrl`/`sha256`/`force` 缺一个客户端就会解析失败),`releaseNotes` 里的换行、引号注意做 JSON 转义(如果用脚本生成,优先用 `python3 -c "import json,sys; print(json.dumps(...))"` 或任意 JSON 库拼,不要手写字符串拼接,容易转义出错)。

**6. 提交并推送(这一步是真实对外发布,推送后所有装了旧版本的用户下次检查更新就会看到——执行前必须已经拿到用户对版本号/changelog/是否 force 的明确确认):**

```bash
cd /path/to/version_check_checkout
git add "<APP_SLUG>-v<VERSION_NAME>-code<VERSION_CODE>-release.apk" "<APP_SLUG>_update_version.json"
git commit -m "Publish <APP_SLUG> <VERSION_NAME>"
git push origin main
```

**7. 验证发布是否生效**(raw.githubusercontent.com 有缓存,推送后可能要等几十秒到几分钟才刷新):

```bash
curl -s "https://raw.githubusercontent.com/sanatowhite/version_check/main/<APP_SLUG>_update_version.json"
```

确认返回的 `versionCode`/`versionName`/`sha256` 和这次发布的一致,再告诉用户"已发布,下载链接是 `https://raw.githubusercontent.com/sanatowhite/version_check/main/<APP_SLUG>-v<VERSION_NAME>-code<VERSION_CODE>-release.apk`"。

> **设计决定(不要重新提议):把上面这套步骤包装成脚本时,脚本本身不要迁移进本仓库。** 每个接入方按上面的步骤在自己的 app 仓库里各自维护一份发布脚本(改几个变量即可)。本仓库只负责客户端 SDK 和这份可执行的发布步骤文档,不维护发布侧的共享代码。

### 宿主 app 侧的最小接入示例

```kotlin
object UpdateCheckConfig {
    const val CONFIG_URL =
        "https://raw.githubusercontent.com/sanatowhite/version_check/main/<app-slug>_update_version.json"
}

// 首页启动时自动检查(每天最多一次)
if (UpdateChecker.shouldAutoCheck(this)) {
    lifecycleScope.launch {
        val result = UpdateChecker(this@HomeActivity, UpdateCheckConfig.CONFIG_URL).check()
        if (result is UpdateResult.Available) {
            UpdateChecker.showUpdateDialog(this@HomeActivity, result.info)
        }
    }
}
```

`check()` 自己会记下"今天查过了",所以上面这段不需要再调 `markAutoChecked`。只有当你绕过
`check()` 自己发请求时,才需要在请求结束后(成功或失败都算)调一次
`UpdateChecker.markAutoChecked(this)` 记账。

## 发布 SDK 新版本

这个模块不再单独打 tag——它和其余 18 个 SDK 模块共用同一个发布流程(`sdk-release.yml`,见 ADR 0008),发布新版本的步骤:

1. 改动完成、合并到 `main`,更新 `version.properties` 的 `sdkVersion=`。
2. 打裸 semver tag(不带 `v` 前缀,例如 `1.0.1`)并推送:`git tag 1.0.1 && git push origin 1.0.1`——这会触发 `sdk-release.yml`,一次性构建、验证、发布全部 19 个模块(含 `:updatechecker`)。
3. 消费方把依赖版本改成新 tag 即可(`com.github.sanatowhite.sdk:updatechecker:1.0.1`),JitPack 会在第一次被请求时自动构建该 tag。

## 经验教训 / 踩过的坑

这些是开发过程中真实踩过、已经修过的坑,记录下来避免以后(包括 AI)重新踩一遍或者"优化"回去:

- **FileProvider 不能直接用 `androidx.core.content.FileProvider` 本类,必须建一个专属子类。** 如果 SDK 的 manifest 里声明的 `<provider>` 直接用 `android:name="androidx.core.content.FileProvider"`,而宿主 app 自己往往也声明了一个同类名的 FileProvider(哪怕 authority 不同),manifest merger 会冲突报错装不上。解法是 SDK 自己定义一个空的子类 `UpdateCheckerFileProvider : FileProvider()`(见 `UpdateCheckerFileProvider.kt`),manifest 里用这个子类名 + 固定 authority `${applicationId}.versioncheck.fileprovider`,和宿主 app 自己的 FileProvider 类名、authority 都不会撞。**以后任何库要往宿主 app 里塞 FileProvider,都得走这个"专属子类"套路,不能图省事直接用官方类名。**
- **`UpdateCheckerFileProvider` 必须加 consumer Proguard 规则 `-keep`,否则宿主 app 开 R8 混淆后会找不到这个类。** 因为它只在 manifest 里通过类名反射实例化,代码里没有任何地方直接 `new` 它,R8 静态分析看不出它被用到,默认会被裁掉或改名。规则在 `consumer-rules.pro` 里,会随 `implementation` 依赖自动应用到消费方,不需要消费方自己配置。
- **下载完成广播在 Android 13+ 必须用 `RECEIVER_EXPORTED` 注册,但这意味着任何 app 都能发送伪造广播。** `DownloadManager` 的 `ACTION_DOWNLOAD_COMPLETE` 广播来自系统的 `com.android.providers.downloads` 进程(和宿主 app 不同 UID),Android 13+ 要求跨 UID 广播接收方显式声明 `RECEIVER_EXPORTED` 才能收到;但这也打开了"同设备任何恶意 app 可以发一条伪造的下载完成广播"的口子。**对策是不信任广播本身,拿到广播后立刻用 `DownloadManager.query()` 反查真实的下载状态(`STATUS_SUCCESSFUL`),状态不对就当没收到、继续等真正的广播**——再加上安装前必定校验签名+包名+版本+摘要,伪造广播拿不到任何好处(见 `UpdateDialogPresenter.kt` / `UpdateDownloadReceiver.kt` 里的详细注释)。
- **`VISIBILITY_HIDDEN` 在 Android 14+ 需要 `android.permission.DOWNLOAD_WITHOUT_NOTIFICATION`,缺了就是宿主闪退。** 这是 1.7.0 发布后真实踩到的坑:SDK 里 `setNotificationVisibility(VISIBILITY_HIDDEN)` 没配套权限,Android 14+ 上 `DownloadManager.enqueue()` 抛 `SecurityException("Invalid value for visibility: 2")`,宿主点"立即更新"直接崩。修法有两条,只能选一条:改成 `VISIBILITY_VISIBLE_NOTIFY_COMPLETED`(会重开下面那条绕过校验的安装路径,**禁止**),或者在 SDK 自己的 manifest 里声明这个 normal 权限(现做法)。**权限要放在 SDK manifest 里、不能指望每个宿主 app 自己记得加**——这正是"SDK 自带的 provider/权限通过 manifest merger 合并"那条契约的用途。回归测试是 `ManifestPermissionsTest`(读合并后 manifest 的 `requestedPermissions`),删掉权限行它立刻变红。
- **`VISIBILITY_VISIBLE_NOTIFY_COMPLETED` 是一条绕过校验的安装路径,别"为了用户方便"改回去。** 它是唯一会发系统"下载完成"通知的模式(而且 `setVisibleInDownloadsUi` 默认就是 true,文件同时会出现在系统下载列表里)。攻击场景不需要任何竞争窗口:`apkUrl` 被降到明文/被劫持 → 字节被替换 → 本 SDK 说"校验失败,请重试" → 用户点系统通知里的"下载完成",安装器直接装那份**没经过本 SDK 校验**的包。现在统一 `VISIBILITY_HIDDEN` + `setVisibleInDownloadsUi(false)`,失败的下载还会 `file.delete()` + `downloadManager.remove(id)`。"可以安装了"这个信号只从宿主 UI(`ReadyToInstall`)出。
- **`sha256` 不是"这包是我们发的"的证据。** 摘要和 `apkUrl` 在同一份 JSON 里,更新源被接管时摘要会跟着被改好。必须用 `PackageManager.getPackageArchiveInfo` 读包自己的包名/签名/版本,和**已安装的 App** 比(见 README 的「我们校验什么/不校验什么」)。`apiCheck` 检查不到这个——它是行为,不是签名。
- **校验是"读整个文件",不许在主线程做。** `BroadcastReceiver.onReceive` 在主线程,`UpdateDownloader.download()` 的消费方是 `viewModelScope`(主线程);大包 + 慢存储 → ANR。现在 receiver 用 `goAsync()` + IO 协程,flow 里用 `withContext(Dispatchers.IO)`。改这块时注意:Robolectric 的主线程叫 `SDK 34 Main Thread`,断言"没在主线程跑"要按 `Looper.getMainLooper().thread` 的身份比,不能比线程名。
- **`FileProvider` 的 `sCache` 是静态的,按 authority 缓存 `PathStrategy`。** 单测里每个用例 `filesDir` 都不同,前一个用例缓存下来的 root 会让后一个用例抛 `Failed to find configured root`(跨测试类时尤其明显,`ApkFixtures.resetFileProviderCache()` 就是为此)。生产环境 paths 不变,不受影响。
- **`DownloadManager` 的目标文件是"先删再下"的**:`enqueue()` 会删掉同名残留(`ERROR_FILE_ALREADY_EXISTS`/1009 会永久失败),所以测里要模拟"enqueue 之后才写文件",不能在 enqueue 之前写好。
- **JitPack 是"首次请求才现场构建"的,不是预先构建好的。** 打新 tag 推上去之后,第一次有人声明依赖该 tag 时 JitPack 才会拉取仓库现场编译,可能要等一两分钟,期间 Gradle sync 会报"找不到该依赖"看起来像失败,重试/等一下通常就好,不代表 tag 或配置有问题。
- **每个 app 在 `version_check` 仓库里只应该保留一个 APK。** 这不是本仓库的逻辑(发布脚本不在这里维护,见上面的设计决定),但作为契约的消费方/生产方双方都要知道:如果哪天新增了 app 的发布脚本却忘了清理旧 APK,`version_check` 仓库会无限增大——发布脚本里必须包含"推送新 APK 前先删掉该 app 前缀下的旧 APK"这一步。

## 已知限制 / 不要做的事(四条铁律)

这几条不是建议,是发布出去之后不可逆的约束——CI 有 `apiCheck`(`api/updatechecker.api` 快照对比)机械检查"只许新增,不许删改",但下面这几条它检查不到,只能靠开发者自己守:

1. **依赖内部模块数必须是 0**——这是"可发布模块不得依赖不可发布模块"这条通用规则(`verifyModuleGraph`)在这个模块上最严格的特例:不只是不能依赖不可发布模块,是压根不能有任何 `project()` 依赖,发布的 POM 不能带上消费方拿不到的坐标。
2. **零第三方依赖只有两个,且必须声明对**——`androidx.core:core-ktx`(`implementation`,见 ADR 0009 的 `internal FileProvider` 判例)和 `kotlinx-coroutines-android`(`api`,`UpdateDownloader.download(): Flow<...>` 是真泄漏)。不要"顺手"换成 OkHttp,那会给所有消费方强塞一个依赖。
3. **只 apply 两个纯叠加 mix-in 插件**(`sanato.android.library.published` + `sanato.api.check`),不 apply `sanato.android.library` 本身或任何其他 convention plugin——那些插件很可能被未来改动加上 Compose/`javax.inject`、改 `consumerProguardFiles` 甚至 `namespace`,全都会改变发布产物。前两个插件结构上做不到这件事(见 `SanatoPublishedLibraryConventionPlugin.kt` 的说明),这正是这条铁律能被遵守而不是被违反的原因。
4. **Java 字节码目标保持 11**——现在是每个发布模块的统一家规(仓库里只有不发布的 `:app` 是 17),消费方可能还在更旧的 AGP/JDK 上。

新增公开 API 之后的检查点(已走过一遍,记录在案供下次参考):

```bash
./gradlew :updatechecker:apiCheck   # 应该失败,报告"Public API of :updatechecker changed"
# 人工 review：diff 只能是新增的类/方法，不能有已存在签名被删除或修改
git diff updatechecker/android/api/updatechecker.api
./gradlew :updatechecker:apiDump    # 确认只有新增后，重新生成 golden 文件并提交
```

`consumer-rules.pro` 里那条 `UpdateCheckerFileProvider` 的 keep 规则同理不能动;`install()` 相关代码的 FileProvider authority 必须继续是 `${applicationId}.versioncheck.fileprovider`,不要与 `:app` 自己的 `${applicationId}.fileprovider`(反馈页附件用)混淆——两个是完全独立的 provider 声明。
