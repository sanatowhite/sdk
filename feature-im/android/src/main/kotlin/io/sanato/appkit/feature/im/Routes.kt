package io.sanato.appkit.feature.im

import kotlinx.serialization.Serializable

// Navigation Compose 类型安全路由，同 :feature-settings / :feature-auth 的写法。
//
// conversationId 会随回退栈 Bundle 持久化，并在 :app 的 AppNavHost 里作为
// destination route 进日志——它是 canonical 会话 id（`slack:…` / `feishu:…` /
// `fb:…`），本来就是服务端可见的路由字段，不含正文。**不要把消息正文、标题或
// 用户输入放进路由参数。**
@Serializable
public data object ImConversationsRoute

@Serializable
public data class ImThreadRoute(
    public val conversationId: String,
    public val title: String? = null,
)
