# iOS 文档入口（`docs/ios-index.md`）

> **先读这个文件，再读具体的模块文档。** 这里只回答"我该读哪几份"，不重复任何实现细节。

## 这套文档是给谁的

写给**下一个要改这套 iOS 代码的 AI 会话**（人当然也能读，但排序按 AI 的用法来）。判据只有一条：

> 读完某份模块文档，**不看源码**就应该能正确改动那个模块；做不到就是文档没写完。

因此每份模块文档都有固定 8 节（缺一节等于没写）：它做什么/不做什么、公开 API 速查、不变量、
最小用法、常见坑、测试、与 Android 的差异。页面层多一节"状态与导航"。

## 三层文档，别混用

| 文档 | 读者 | 回答什么 | 什么时候读 |
|---|---|---|---|
| `docs/ios-index.md`（本文件） | AI（路由） | 我该读哪几份 | 每次任务开头 |
| `<module>/ios/README.md` | AI（改代码） | 这个模块的契约是什么、怎么改不炸 | 动某个 target 之前 |
| `docs/ios-usage.md` | 宿主开发者 / AI 帮你接入 | 怎么把它接进 app、常见需求怎么写 | 接入、排障、写示例 |
| [`ios-architecture.md`](ios-architecture.md) | 人（架构） | 为什么是这个模块图、和 Android 怎么对应 | 想理解设计取向时 |
| [`ios-agents.md`](ios-agents.md) | AI（铁律） | 三条命令、四层规则、工具链陷阱 | 第一次碰 iOS 侧时 |

## 模块索引（25 份文档，一个 target 一份）

Tier 1 能力层（`core-*` 的对应物）：

| 模块 | 一句话 | Android 对应 |
|---|---|---|
| [`AppKitCommon`](../core-common/ios/README.md) | `AppResult`/`UiState`/`AppBuildInfo` 这些跨模块共享的值类型 | `:core-common` |
| [`AppKitInit`](../core-init/ios/README.md) | 启动编排：`AppInitializer` + eager/deferred 两组 | `:core-init` |
| [`AppKitUI`](../core-ui/ios/README.md) | 主题、间距、loading/empty/error 状态视图 | `:core-ui` |
| [`AppKitNet`](../core-net/ios/README.md) | HTTP 客户端 + 重试 + 错误分类 + 长连接 + 网络状态 | `:core-net` |
| [`AppKitData`](../core-data/ios/README.md) | 用户设置（主题/开关/同意书版本）的持久化 | `:core-data` |
| [`AppKitTelemetry`](../core-telemetry/ios/README.md) | 遥测抽象 + 采样 + 卡顿/崩溃/hang 采集 | `:core-telemetry` |
| [`AppKitAuth`](../core-auth/ios/README.md) | 认证协议层（会话状态、token 存储、错误分类） | `:core-auth` |
| [`AppKitFiles`](../core-files/ios/README.md) | 本地文件仓库（原子写、路径安全、版本化 `ObjectStore`、目录迁移） | `:core-files` |
| [`AppKitFlags`](../core-flags/ios/README.md) | 特性开关（`LocalOverride(debug) > Remote > Cache > Default`） | `:core-flags` |
| [`AppKitI18n`](../core-i18n/ios/README.md) | 应用内语言（BCP-47 + 回退链 + RTL + 显式 Locale 格式化） | `:core-i18n` |

Tier 0 独立 SDK（零内部依赖，可单独拿出去用）：

| 模块 | 一句话 | Android 对应 |
|---|---|---|
| [`AppKitUpdateChecker`](../updatechecker/ios/README.md) | 版本检查决策 + 一天一次节流，跳 App Store | `:updatechecker` |
| [`AppKitLogKit`](../logkit/ios/README.md) | 加密滚动日志管道（写/读 Android 的 `LKF1`） | `:logkit` |
| [`AppKitBackupKit`](../backupkit/ios/README.md) | 备份/恢复编排（快照 + 增量 entry + 媒体通道） | `:backupkit` |
| [`AppKitDownloadKit`](../downloadkit/ios/README.md) | 并发下载队列（续传、暂停/恢复、进度汇总） | `:downloadkit` |
| [`AppKitSafeModeKit`](../safemodekit/ios/README.md) | 安全模式（伪装页 + 长按解锁 + 生物识别） | `:safemodekit` |
| [`AppKitPermissionKit`](../permissionkit/ios/README.md) | 权限门面（状态机 + 不漏 request 的协调器 + 系统 gateway） | `:permissionkit` |
| [`AppKitIntegrity`](../integritykit/ios/README.md) | 运行时完整性自检（签名身份比对 + 越狱证据分级，只上报不阻止） | `:integritykit` |

Tier 3 桥（**只有宿主的组合根可以用**）：

| 模块 | 一句话 | Android 对应 |
|---|---|---|
| [`AppKitAuthNetBridge`](../auth-net-hilt/ios/README.md) | 把认证 token 接到 HTTP 上，401 单飞刷新 | `:auth-net-hilt` |
| [`AppKitNetTelemetryBridge`](../net-telemetry-hilt/ios/README.md) | 把网络耗时和 WS 生命周期接到遥测 | `:net-telemetry-hilt` |

Tier 2 页面层（无状态，状态归宿主）：

| 模块 | 一句话 | Android 对应 |
|---|---|---|
| [`FeatureAuth`](../feature-auth/ios/README.md) | 登录/注册/忘记密码/手机号/账号 6 屏 + 导航值 | `:feature-auth` |
| [`FeatureSettings`](../feature-settings/ios/README.md) | 设置页（外观/开关/法务/同意书/What's New/检查更新） | `:feature-settings` |
| [`FeatureFeedback`](../feature-feedback/ios/README.md) | 反馈页 + 邮件外壳 + 日志附件协议 | `:feature-feedback` |
| [`FeatureLicenses`](../feature-licenses/ios/README.md) | 开源许可列表（数据源可注入） | `:feature-licenses` |
| [`FeatureUpdate`](../feature-update/ios/README.md) | 更新提示弹窗 + App Store 跳转 | `:feature-update` |

工具（不是 SDK 的一部分）：

| 目标 | 一句话 | Android 对应 |
|---|---|---|
| [`LogKitDecrypt`](../logkit/ios/tools/LogKitDecrypt.md) | 离线解密 CLI（`swift run logkit-decrypt`） | `tools/logkit-decrypt` |

## 任务路由表（"我要做 X" → 读这几份）

| 你要做的事 | 先读 | 再读 |
|---|---|---|
| 加一个新模块 / 新的 target 依赖 | [`ios-agents.md`](ios-agents.md) 的四层规则 | [`ios-architecture.md`](ios-architecture.md) 的映射表 + `../tools/check-module-graph.swift` |
| 改网络层（重试、超时、错误、WS） | `../core-net/ios/README.md` | `../auth-net-hilt/ios/README.md`、`../net-telemetry-hilt/ios/README.md` |
| 加一个需要登录的请求 | `../auth-net-hilt/ios/README.md` | [`examples/ios/Composition.swift`](examples/ios/Composition.swift) |
| 改日志格式或滚动策略 | `../logkit/ios/README.md` | `../logkit/fixtures/README.md`（**两侧 fixture 必须同时重生成**） |
| 改更新检查的语义 | `../updatechecker/ios/README.md` | `../feature-update/ios/README.md`、`../feature-settings/ios/README.md` |
| 加一个设置项 / 文案 | `../feature-settings/ios/README.md` | `../core-data/ios/README.md` |
| 要本地存业务数据（缓存、离线对象、文件） | `../core-files/ios/README.md` | 它里面的 `ObjectStore` / `DirectoryMigrator` 两节 |
| 加一个特性开关 / 灰度 / 远程配置 | `../core-flags/ios/README.md` | `../core-files/ios/README.md`（缓存适配器的推荐写法） |
| 加一个登录方式的内存态/页面 | `../feature-auth/ios/README.md` | `../core-auth/ios/README.md` |
| 判断"这个包/这台设备是不是被动过" | `../integritykit/ios/README.md` | [`ios-usage.md`](ios-usage.md) 第 12 节 |
| 让某个页面能跳去另一个 feature | `../feature-settings/ios/README.md` 的"跨 feature 跳转" | [`ios-agents.md`](ios-agents.md) 的 `Feature*` 不变量 |
| 接入/排障（宿主视角） | [`ios-usage.md`](ios-usage.md) | [`ios-architecture.md`](ios-architecture.md) 的"跑一下 demo" |
| 看某个能力到底去哪了（和 Android 对照） | [`ios-architecture.md`](ios-architecture.md) 的"差异清单" | [ADR 0017](adr/0017-ios-scaffold-mirroring-the-android-module-graph.md) |

## 三个命令（其余都在 [`ios-agents.md`](ios-agents.md)）

```bash
./tools/build-test.sh                                # 三个 gate：build / test / 模块图（在仓库根跑）
swift test 2>&1 | grep -A2 "Test Suite 'AppKitLogKitTests'"   # 只跑一个模块：全量跑再 grep
# --filter 在本机工具链上匹配不到任何用例（"Executed 0 tests" 且退出 0），别用它判断"这个模块绿了"。
./demo/ios/run-demo.sh                                    # 装进模拟器、四个 tab 各截一张图 + 能力矩阵门禁
```

## 模块文档是机检的，不是自觉的

`tools/check-module-graph.swift` 会检查**每个 library target 与可执行工具都有对应的
`<module>/ios/README.md`**（可执行工具是 `<module>/ios/tools/<Target>.md`）：加 target 而忘写文档，
gate 直接红；反过来，一个模块目录里躺着 README 却没有对应 target 也会红（说明 target 被改名/删掉
而文档留下了）。这条规则的理由和
"每个模块至少一个测试"一样——没有文档的模块，下一个 AI 只能靠猜。

## IM 模块（Android 已落地，iOS 是显式覆盖缺口）

Android 侧 `:core-im-crypto` / `:core-im` / `:im-transport-slack` / `:im-transport-firebase` / `:im-hilt`
已经落地（`docs/im-sdk-architecture.md` §0.4）。iOS 侧**没有** `AppKitIM*` target，所以本索引的"模块索引"
里也不会有它们——这是缺口，不是遗漏。原因与落地时的接缝约束写在
[`ios-architecture.md`](ios-architecture.md) 的「IM 模块」一节；简版：

- `Package.swift` 仍 `dependencies: []`（ADR 0017）。Firebase iOS SDK 会破坏它，所以 `AppKitIMTransportFirebase`
  只能走 **RTDB REST + SSE**（和 Android 的实现同一条路），这条是可行的，只是还没做。
- `:core-im` 的公开 API 只出现 `ByteArray` 与自有类型，四个接缝能一对一映射成 Swift protocol。
- 落地时必须读 `core-im-crypto/fixtures/*.json`（三端同一份），并给每个新 target 补
  `<module>/ios/README.md`——`tools/check-module-graph.swift` 会红。

在 IM 的 Android 端到端闭环（需要服务端）验证之前不要补 iOS：那等于同时铺开两个未验证的实现。
iOS 侧的契约清单、目标命名与移植验收见 [`im-usage-ios.md`](im-usage-ios.md)。

## 写文档的规矩（改这些文档时）

1. **不重复**：[`ios-architecture.md`](ios-architecture.md) 讲架构动机，[`ios-agents.md`](ios-agents.md) 讲铁律，模块文档只讲"这个 target 的契约"。
   同一句话出现在两处，必然有一天两处不一致。
2. **命令可复制**，带成功判据（"输出含 `✓ module graph OK`" 比"确认没问题"有用）。
3. **"不要做"必须写原因**，原因通常是某个真实踩过的坑；没原因的禁令会被下一个人删掉。
4. 发现注释与实现不一致时：**先修代码或注释**，再改文档；文档里出现 `⚠️` 说明这条还没修完。
