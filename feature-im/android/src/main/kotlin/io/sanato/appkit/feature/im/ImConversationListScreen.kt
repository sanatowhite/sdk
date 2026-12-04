package io.sanato.appkit.feature.im

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.sanato.appkit.core.common.UiState
import io.sanato.appkit.core.im.ImConversation
import io.sanato.appkit.core.ui.components.AppScaffold
import io.sanato.appkit.core.ui.components.StateContent
import io.sanato.appkit.core.ui.theme.AppTheme

/**
 * Stateless conversation list. Data comes from `ImClient.conversations()`; this
 * screen only renders the four [UiState] states and delegates taps up.
 *
 * It deliberately has no `hiltViewModel()` — the Hilt entry point is
 * [ImConversationsRoute] — so a Roborazzi/Compose preview can render it with a
 * fixed list (docs/im-sdk-architecture.md §4.3 capability-matrix UI).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
public fun ImConversationListScreen(
    state: UiState<List<ImConversation>>,
    onOpenConversation: (ImConversation) -> Unit,
    onRetry: () -> Unit,
    onNavigateBack: () -> Unit,
    modifier: Modifier = Modifier,
) {
    AppScaffold(
        modifier = modifier,
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.appkit_im_title)) },
                navigationIcon = {
                    IconButton(onClick = onNavigateBack) {
                        Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = null)
                    }
                },
            )
        },
    ) { padding ->
        StateContent(
            state = state,
            onRetry = onRetry,
            emptyMessage = stringResource(R.string.appkit_im_empty),
            modifier = Modifier.fillMaxSize().padding(padding),
        ) { conversations ->
            LazyColumn(modifier = Modifier.fillMaxSize()) {
                items(conversations, key = { it.id }) { conversation ->
                    ConversationRow(conversation = conversation, onClick = { onOpenConversation(conversation) })
                }
            }
        }
    }
}

@Composable
private fun ConversationRow(
    conversation: ImConversation,
    onClick: () -> Unit,
) {
    ListItem(
        modifier = Modifier.fillMaxWidth().clickable(onClick = onClick),
        headlineContent = {
            Text(
                text = conversation.title ?: conversation.id,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        supportingContent = {
            conversation.lastMessage?.preview?.let { preview ->
                Text(
                    text = preview,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    style = MaterialTheme.typography.bodySmall,
                )
            }
        },
        trailingContent = {
            Row(
                horizontalArrangement = Arrangement.spacedBy(AppTheme.spacing.sm),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (conversation.unreadCount > 0) {
                    Text(
                        text = stringResource(R.string.appkit_im_unread_count, conversation.unreadCount),
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.primary,
                    )
                }
                conversation.lastMessage?.sentAtMillis?.takeIf { it > 0L }?.let { sentAt ->
                    Text(
                        text = formatImTime(sentAt),
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        },
    )
}

internal fun formatImTime(millis: Long): String {
    // HH:mm in the device's locale. A full date belongs to the thread header, not
    // the list row; keeping the list string short is what stops 24h/12h drift from
    // making the row wrap.
    val formatter = java.text.SimpleDateFormat("HH:mm", java.util.Locale.getDefault())
    return formatter.format(java.util.Date(millis))
}
