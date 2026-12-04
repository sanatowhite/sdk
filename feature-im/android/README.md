# :feature-im

## 这是什么 / 不是什么

`:core-im` 引擎的**参考 Compose UI**：会话列表 + 消息流 + 输入框。两个页面都是
"无状态 Screen + 带 Hilt 的 Route"（和 `:feature-settings` / `:feature-auth` 同形），
数据全部来自 `ImClient.conversations()` / `messages()` 的 Flow，动作只调
`send()/retry()/markRead()/setTyping()`。

发布坐标 `com.github.sanatowhite.sdk:feature-im:<version>`。依赖 `:core-im`（api）、
`:core-common`（api，`UiState` 出现在参数里）、`:core-ui`（api）、`:im-hilt`（implementation，默认装配）。

**不是**：

- **不是 transport。** 不认 Slack/飞书/Firebase；宿主用一行 `@Binds` 选承载（见 `:im-hilt`）。
- **不是完整的聊天产品。** 没有群聊/线程/附件/反应/已读回执/消息搜索——v1 能力矩阵里这些是 false，
  页面也就没有对应入口。
- **不是状态管理库。** 只有两个 Route 和一个 `ImViewModel`；宿主可以只复用无状态的
  `ImConversationListScreen` / `ImThreadScreen`，自己的 ViewModel 直接喂数据。

## 独立引入

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-im:1.0.0")
    implementation("com.github.sanatowhite.sdk:im-hilt:1.0.0")
    implementation("com.github.sanatowhite.sdk:im-transport-feishu:1.0.0") // 宿主自选
    implementation("com.github.sanatowhite.sdk:feature-im:1.0.0")
}
```

不用 Hilt 就只依赖 `:core-im` + `:core-ui`，直接调无状态 Screen。

## 最小接入（可直接照抄）

```kotlin
NavHost(navController, startDestination = Home) {
    composable<Home> { HomeScreen(onOpenIm = { navController.navigate(ImConversationsRoute) }) }

    // 能力矩阵来自宿主当前绑定的承载（不是硬编码 provider）
    imGraph(navController, capabilities = ImCapabilities.feishuBot())
}
```

只想自己控制导航时：

```kotlin
composable<ImConversationsRoute> {
    ImConversationsRoute(
        onNavigateBack = { navController.popBackStack() },
        onOpenConversation = { id, title -> navController.navigate(ImThreadRoute(id, title)) },
    )
}
composable<ImThreadRoute> { entry ->
    val route = entry.toRoute<ImThreadRoute>()
    ImThreadRoute(
        conversationId = route.conversationId,
        title = route.title,
        capabilities = ImCapabilities.feishuBot(),
        onNavigateBack = { navController.popBackStack() },
    )
}
```

**前置条件**（`:im-hilt` 的要求，缺一个 Hilt 就编译失败）：

1. `@Binds` 一个 `ImTransport`（三条承载任选）；
2. 提供 `ImClientContext`（`deviceId`/`userId`/`ImChannel`）；
3. 提供 `ImSessionProvider`；
4. 提供 `@ImScope CoroutineScope`。

完整装配见 [`docs/im-usage-android.md`](../../docs/im-usage-android.md) §3–§4。

## 公开 API

| 类型 | 用途 |
|---|---|
| `ImConversationListScreen` | 无状态会话列表：四态（loading/empty/error/content）、未读数、最后一条 preview |
| `ImThreadScreen` | 无状态消息流 + 输入框；按 `ImDeliveryStatus` 显示 `Sending/Sent/Failed`，失败可重试 |
| `ImConversationsRoute` / `ImThreadRoute` | Hilt 入口（`hiltViewModel()`），挂在宿主 `NavHost` 里 |
| `ImViewModel` | 参考实现：Flow → `UiState`、`send/retry/markRead/setTyping/resync`、`canSend` 单点门控 |
| `imGraph(navController, capabilities)` | 一次挂两个 destination |
| `ImConversationsRoute` / `ImThreadRoute`（`@Serializable`） | 类型安全路由；只带 canonical `conversationId` 与展示标题，**不带正文** |

## 不要做

1. **不要在页面里 `if (provider == "slack")`**：能力门控只认 `ImCapabilities`。
2. **不要把 `send()` 的 `Success` 画成"已送达"**：它只表示进了本地 outbox；状态看 `ImMessage.status`。
3. **不要在失败重试时生成新的 `clientMessageId`**：`retry()` 复用 outbox 行，生成新 id 必然重复发送。
4. **不要把消息正文/标题放进路由参数或日志**：路由会进 SavedState 和 `AppNavHost` 的日志。
5. **不要在这里绑 transport 或加 `:core-auth` 依赖**：这是 Tier-2 页面，不是装配层。

## 验收

```bash
./gradlew :feature-im:test        # ViewModel/门控单测
./gradlew :feature-im:assembleDebug
```

## 已知限制

- 没有 Roborazzi 基线：截图测试和 `:app` 演示矩阵（`docs/demo-parity.md` 的 `im-ui` 行）在下一轮补，
  基线只能在 CI 上录制。
- 没有分页加载（`history()` 已具备，页面先只渲染 store 的最近 50 条）。
- 草稿是页面级 `rememberSaveable`，不跨会话保留。
