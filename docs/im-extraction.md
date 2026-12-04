# IM 模块的隔离边界与拆分清单

> 目的：现在所有模块都在 `app-template` 这一个 Gradle 根里，但**每个 IM 模块都按"以后要单独搬出去"
> 的形状写**。本文写清边界（谁可以依赖谁、公共面只用什么类型）、以及真的拆的时候要改哪几处。
> 契约/接入见 [`im-sdk-architecture.md`](im-sdk-architecture.md)、
> [`im-usage-android.md`](im-usage-android.md)、[`im-usage-server.md`](im-usage-server.md)。

---

## 1. 边界（`verifyModuleGraph` 机检，不是自觉）

```
:core-im-crypto         → (nothing)                       # Tier 0，纯 JDK crypto
:core-im                → :core-common, :core-im-crypto  # Tier 1，契约 + 引擎
:im-transport-slack     → :core-im(api), :core-net(impl) # Tier 3，只搬信封
:im-transport-feishu    → :core-im(api), :core-net(impl) # Tier 3，只搬信封
:im-transport-firebase  → :core-im(api), :core-net(impl) # Tier 3，只搬信封
:im-hilt                → :core-im, :core-im-crypto, :core-net, :core-common
```

规则：

1. **IM 子树对外只暴露四种类型**：`io.sanato.appkit.core.common.AppResult`、`map`、
   `io.sanato.appkit.core.net.AppError`、`io.sanato.appkit.core.net.HttpClientFactory`。
   `grep -r "^import io.sanato" core-im*/android/src/main im-*/android/src/main` 应该只有这四种
   （`im-hilt` 的 `toAppError()` 是唯一允许的 `:core-net` 使用者）。
2. **任何 IM 模块不得依赖 `:core-auth` / `:feature-*` / `:app` / `demo`**——设备身份走
   `ImDeviceKeyStore` 接缝，登录态由宿主注入。
3. **transport 之间不共享代码**：Slack / 飞书 / Firebase 各有自己的 API 接口与模型，哪怕字段看起来一样。
   共享一个 `:im-channel-common` 会让"拆掉一条承载"变成"改公共模块"。
4. **`:im-hilt` 不认识任何 transport**，也不认识 `:core-auth`（避免三向桥，主文档 §9.2）。
5. **kits 规则同样适用**：`:core-im-crypto` 零内部、零三方运行时依赖，新增依赖就是默认拒绝。

## 2. 每个模块的拆分成本

| 模块 | 搬出去要带什么 | 需要替换的外部类型 | 难度 |
|---|---|---|---|
| `:core-im-crypto` | 整个 `<module>/android` + `fixtures/` + `api/` | **无**（零内部依赖） | 低——已经是独立库形状 |
| `:core-im` | `core-im/android` + `api/` | `AppResult`/`map`（`:core-common`） | 低——两个符号，可 vendor 一个 30 行 `AppResult` |
| `:im-transport-slack` | `im-transport-slack/android` + `api/` | `AppResult`、`HttpClientFactory` | 低——OkHttp 直连也必须改成内部构造 |
| `:im-transport-feishu` | `im-transport-feishu/android` + `api/` | 同上 | 低 |
| `:im-transport-firebase` | `im-transport-firebase/android` + `api/` + `res/raw/rtdb-rules.json` | 同上 | 低 |
| `:im-hilt` | `im-hilt/android` + `api/` | `AppError`（`:core-net`）、Hilt、`ImScope` | 中——要么保留 `:core-common`/`:core-net`，要么只拆 `toAppError()` |
| `:feature-im` | `feature-im/android` | `:core-im`/`:core-common`/`:core-ui`/`:im-hilt`、Compose、Navigation | 低——纯 UI，拆走时必须一起带走 `:im-hilt` 的装配约定 |

`fixtures/` 是**跨端共享文件**，不是"测试资源"：拆出去之后仍要和 iOS / 服务端约定同一个来源
（当前是 `core-im-crypto/fixtures/`，见主文档 §5.10）。拆模块时**不要**把它复制成三份各自演化。

## 3. 真的拆成独立仓库时改哪几处

以 `:core-im-crypto` 为例（其他模块同理，按 §2 的"要替换的外部类型"加一步）：

1. 复制 `<module>/android` 到新仓库根（布局可以平铺，不必保留 `android/` 这一层）。
2. `settings.gradle.kts` 只 `include(":core-im-crypto")`；`projectDir` 指向根。
3. `version.properties` 只保留 `sdkGroup`/`sdkVersion`（tag 用裸 semver，ADR 0008）；
   新仓库**不要**复用原仓库的 `app-v*` 命名空间。
4. `build.gradle.kts` 的 `plugins {}` 只保留 `sanato.android.library` / `published` / `api.check`；
   新仓库若没有 `build-logic`，复制这三个 convention（或退回手写 AGP 配置）。
5. 删掉 `apiCheckAll` 聚合里的其他模块条目；保留 `<module>:apiCheck`。
6. `fixtures/` 的消费路径从 `../fixtures` 改成仓库内 `fixtures/`，并在 README 标明"这份文件同时被
   哪几端读取"。
7. CI：保留 `test` + `apiCheck` + `lint`；加 `gitleaks`（fixtures 只用测试密钥，allowlist 锚定到
   具体文件内容，ADR 0018）。
8. 发布坐标换成新 group；**不要**改已经发布过的 artifact 名（会打断消费方）。

`:core-im` 额外一步：把 `AppResult`/`map` 换成 vendor 的 30 行副本，或把 `:core-common` 作为
唯一内部依赖一起带过去（推荐后者：它本身就小、也已经在 JitPack 上）。

## 4. 反向约束（别为了"方便"破坏隔离）

1. **不要新增 `:im-common` / `:im-protocol` 纯 JVM 模块**（v1 明确不做，主文档 §3.1 注）。
   需要共享契约时用 `IME1` 规范 + fixtures，不是共享代码。
2. **不要让 transport 依赖 `:core-im` 的 `internal`**——只能用它 `api` 暴露的接口。
3. **不要把 `ImError` 映射进 `:core-net` 的 `AppError` 层级**（加子类会让消费方的 `when` 编译不过，
   ADR 0012）；只允许 `:im-hilt` 里那一个单向桥。
4. **不要给 `:core-im` 加 `:core-net` 依赖**：引擎不做网络 I/O；加了就永远拆不干净。
5. **不要在 `:im-hilt` 里绑定具体 transport**：宿主必须能选，也必须在拆分后仍然能选。

## 5. 每次改 IM 模块后的机检

```bash
./gradlew verifyModuleGraph verifySdkModuleList verifySdkBomConstraints \
          testDebugUnitTest apiCheckAll spotlessCheck
grep -rn "^import io.sanato" core-im*/android/src/main im-*/android/src/main \
  | grep -v "core.common\|core.net\|core.im"
# 期望：没有输出。出现别的 io.sanato.* 就是边界被破坏
```
