package io.sanato.appkit.feature.im

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.navigation.NavController
import androidx.navigation.NavGraphBuilder
import androidx.navigation.compose.composable
import androidx.navigation.toRoute
import io.sanato.appkit.core.common.UiState
import io.sanato.appkit.core.im.ImCapabilities

/**
 * Hilt 入口：会话列表。宿主把这两个 destination 挂进自己的 `NavHost`：
 *
 * ```
 * NavHost(navController, startDestination = Home) {
 *     composable<Home> { ... }
 *     imGraph(navController) { /* 需要“账号切换”时在这里调 coordinator.drainAndClear() */ }
 * }
 * ```
 *
 * 不想要 `imGraph` 的导航可以只调 [ImConversationsRoute] / [ImThreadRoute]，
 * 它们的参数全是宿主自己的回调。
 */
@Composable
public fun ImConversationsRoute(
    onNavigateBack: () -> Unit,
    onOpenConversation: (conversationId: String, title: String?) -> Unit,
    viewModel: ImViewModel = hiltViewModel(),
) {
    val state by viewModel.conversations().collectAsStateWithLifecycle(initialValue = UiState.loading())
    ImConversationListScreen(
        state = state,
        onOpenConversation = { conversation -> onOpenConversation(conversation.id, conversation.title) },
        onRetry = viewModel::resync,
        onNavigateBack = onNavigateBack,
    )
}

/**
 * Hilt 入口：消息流 + 输入框。草稿是屏幕级 `rememberSaveable`，不放进
 * ViewModel：换会话/进程重建时草稿跟着页面走，不会串到另一个会话。
 */
@Composable
public fun ImThreadRoute(
    conversationId: String,
    title: String?,
    capabilities: ImCapabilities,
    onNavigateBack: () -> Unit,
    viewModel: ImViewModel = hiltViewModel(),
) {
    val state by viewModel.messages(conversationId).collectAsStateWithLifecycle(initialValue = UiState.loading())
    var draft by rememberSaveable(conversationId) { mutableStateOf("") }

    ImThreadScreen(
        title = title,
        state = state,
        capabilities = capabilities,
        draft = draft,
        onDraftChange = { draft = it },
        onSend = {
            viewModel.send(conversationId, draft, capabilities)
            draft = ""
        },
        onRetrySend = viewModel::retry,
        onRetryLoad = viewModel::resync,
        onNavigateBack = onNavigateBack,
    )
}

/** 把两个 destination 挂进宿主 NavHost；结束会话/登出由宿主用 coordinator 处理。 */
public fun NavGraphBuilder.imGraph(
    navController: NavController,
    capabilities: ImCapabilities,
) {
    composable<ImConversationsRoute> {
        ImConversationsRoute(
            onNavigateBack = { navController.popBackStack() },
            onOpenConversation = { conversationId, title ->
                navController.navigate(ImThreadRoute(conversationId = conversationId, title = title))
            },
        )
    }
    composable<ImThreadRoute> { entry ->
        val route = entry.toRoute<ImThreadRoute>()
        ImThreadRoute(
            conversationId = route.conversationId,
            title = route.title,
            capabilities = capabilities,
            onNavigateBack = { navController.popBackStack() },
        )
    }
}
