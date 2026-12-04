# CLAUDE.md — `:im-transport-feishu`

Directory-scoped guidance for Claude Code when working inside this module.
Only put things here that are **specific to this module** — anything true
repo-wide (JDK version, spotless, the four gate commands) belongs in the root
`CLAUDE.md`, not duplicated here.

## What this module is

飞书（Lark）自建应用 bot 当**纯管道**：`POST /im/v1/messages` 上行、`GET /im/v1/messages` 轮询下行、
专用会话做控制帧。它只搬 `ImEnvelope`，不碰明文、不碰 crypto、不碰 `:core-auth`。
README 的「与 Slack transport 的差异」表是 normative —— 改行为先改那张表。

## Dependency-direction rule

只允许 `:core-im`（`api`）+ `:core-net`（`implementation`）+ OkHttp/serialization（`implementation`）。
公开构造器/公开签名里不得出现 `OkHttpClient`/`Retrofit`/任何 `com.lark.*`（ADR 0009/0011）。
`verifyModuleGraph` 的白名单在根 `build.gradle.kts` 的 `allowedProjectDeps`。

## Testing quirks

- `FeishuOpenApiMockServerTest` 用 `mockwebserver3.MockResponse(code = …, body = …)`，`RecordedRequest.path`
  在 mockwebserver3 里**不存在**（用 `request.url`），Scopes 的 `clock` 注入成固定值才能断言 token 缓存。
- `FeishuTransportTest` 用 `FakeFeishuApi`（同包可见），不需要 socket；`runTest` + `UnconfinedTestDispatcher`
  的订阅顺序必须在 `connect()` 之前，否则 replay-0 的 `SharedFlow` 会丢首条。
- token 刷新只允许 **一次**：`executeAuthed` 的「401/99991663 → 刷新 → 重试一次」是回归点，
  改成本地重试循环会把租户配额打爆。

## Gate

```bash
./gradlew :im-transport-feishu:test
./gradlew :im-transport-feishu:apiCheck
```
