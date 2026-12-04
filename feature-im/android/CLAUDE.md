# CLAUDE.md — `:feature-im`

Directory-scoped guidance for Claude Code when working inside this module.
Only put things here that are **specific to this module** — anything true
repo-wide (JDK version, spotless, the four gate commands) belongs in the root
`CLAUDE.md`, not duplicated here.

## What this module is

`:core-im` 引擎的参考 Compose 页面：无状态 Screen（可截图/预览）+ Hilt Route + 一个
`ImViewModel`。它只做展示与输入，**不碰 transport、crypto、auth**。

## Dependency-direction rule

`:core-im` / `:core-common` / `:core-ui` 是 `api`（类型出现在公开签名里）；
`:im-hilt` 是 `implementation`。**不要**加 `:im-transport-*`、`:core-auth`、`:app` 依赖——
加任何一个都会把 Tier-2 页面变成装配层。`verifyModuleGraph` 的白名单在根 `build.gradle.kts`。

## Conventions

- 文案走 `res/values/strings.xml` + `values-zh`，key 前缀 `appkit_`（`resourcePrefix` 强制）。
  禁止在 Kotlin 里写死中文/英文 UI 文案。
- 公开签名里的 `@Composable` 参数顺序保持"数据 → 回调 → modifier 最后"。
- 状态用 `:core-common` 的 `UiState` + `:core-ui` 的 `StateContent`，不要自己再造四态分支。
- 失败重试必须走 `ImViewModel.retry(clientMessageId)`，不允许新生成 cmid。
- 能力门控只认 `ImCapabilities`，不允许 `if (provider == …)`。

## Testing quirks

- `ImViewModelTest` 用 `Dispatchers.setMain(StandardTestDispatcher())`，Turbine 断言
  `UiState` 的 loading → content 两帧；`FakeImClient` 只记录 send/retry，不复刻 outbox。
- 页面目前没有 Roborazzi 基线；要加截图测试时基线只能在 CI 录制（见根 `AGENTS.md`），
  本地 `recordRoborazziDebug` 的字体渲染和 CI 不一致。

## Gate

```bash
./gradlew :feature-im:test :feature-im:assembleDebug
```
