package io.sanato.appkit.feature.im

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.sanato.appkit.core.common.UiState
import io.sanato.appkit.core.im.ImCapabilities
import io.sanato.appkit.core.im.ImContent
import io.sanato.appkit.core.im.ImDeliveryStatus
import io.sanato.appkit.core.im.ImDirection
import io.sanato.appkit.core.im.ImMessage
import io.sanato.appkit.core.ui.components.AppScaffold
import io.sanato.appkit.core.ui.components.StateContent
import io.sanato.appkit.core.ui.theme.AppTheme

/**
 * Stateless message thread + composer.
 *
 * Capability gating is by [capabilities], never by provider name: a carrier with
 * `supportsEdit == false` simply does not get edit affordances, and
 * `maxTextLength` is what disables Send (docs/im-sdk-architecture.md §4.3).
 *
 * Outgoing status is rendered from [ImMessage.status]. `Sending` is not
 * "delivered" — the engine only advances it after the carrier accepts it
 * (docs/im-sdk-architecture.md §8.1).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
public fun ImThreadScreen(
    title: String?,
    state: UiState<List<ImMessage>>,
    capabilities: ImCapabilities,
    draft: String,
    onDraftChange: (String) -> Unit,
    onSend: () -> Unit,
    onRetrySend: (String) -> Unit,
    onRetryLoad: () -> Unit,
    onNavigateBack: () -> Unit,
    modifier: Modifier = Modifier,
) {
    AppScaffold(
        modifier = modifier,
        topBar = {
            TopAppBar(
                title = {
                    Text(
                        text = title ?: stringResource(R.string.appkit_im_thread_fallback_title),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                },
                navigationIcon = {
                    IconButton(onClick = onNavigateBack) {
                        Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = null)
                    }
                },
            )
        },
    ) { padding ->
        Column(modifier = Modifier.fillMaxSize().padding(padding)) {
            StateContent(
                state = state,
                onRetry = onRetryLoad,
                emptyMessage = stringResource(R.string.appkit_im_no_messages),
                modifier = Modifier.weight(1f).fillMaxWidth(),
            ) { messages ->
                LazyColumn(
                    modifier = Modifier.fillMaxSize(),
                    verticalArrangement = Arrangement.spacedBy(AppTheme.spacing.sm),
                    contentPadding = PaddingValues(AppTheme.spacing.md),
                ) {
                    items(messages, key = { it.id }) { message ->
                        MessageBubble(
                            message = message,
                            isMine = message.direction == ImDirection.Outgoing,
                            onRetrySend = onRetrySend,
                        )
                    }
                }
            }
            Composer(
                draft = draft,
                capabilities = capabilities,
                onDraftChange = onDraftChange,
                onSend = onSend,
            )
        }
    }
}

@Composable
private fun MessageBubble(
    message: ImMessage,
    isMine: Boolean,
    onRetrySend: (String) -> Unit,
) {
    Column(
        modifier = Modifier.fillMaxWidth(),
        horizontalAlignment = if (isMine) Alignment.End else Alignment.Start,
    ) {
        Surface(
            color =
                if (isMine) {
                    MaterialTheme.colorScheme.primaryContainer
                } else {
                    MaterialTheme.colorScheme.surfaceVariant
                },
            shape = MaterialTheme.shapes.medium,
            tonalElevation = 0.dp,
        ) {
            Text(
                text = message.bodyText(),
                modifier = Modifier.padding(horizontal = AppTheme.spacing.md, vertical = AppTheme.spacing.sm),
                style = MaterialTheme.typography.bodyMedium,
            )
        }
        Row(
            horizontalArrangement = Arrangement.spacedBy(AppTheme.spacing.xs),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (isMine) {
                Text(
                    text = statusLabel(message.status),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            if (message.status == ImDeliveryStatus.Failed) {
                // Retry reuses the outbox row (same clientMessageId); it must never
                // be a new send, or a timed-out message would duplicate.
                TextButton(onClick = { onRetrySend(message.clientMessageId) }) {
                    Text(stringResource(R.string.appkit_im_retry_send))
                }
            }
        }
    }
}

@Composable
private fun ImMessage.bodyText(): String {
    val unsupported = stringResource(R.string.appkit_im_unsupported_content)
    return when (val body = content) {
        is ImContent.Text -> body.text
        is ImContent.Markdown -> body.markdown
        is ImContent.System -> body.text ?: unsupported
        else -> unsupported
    }
}

@Composable
private fun statusLabel(status: ImDeliveryStatus): String =
    when (status) {
        ImDeliveryStatus.Draft, ImDeliveryStatus.Sending -> stringResource(R.string.appkit_im_status_sending)
        ImDeliveryStatus.Sent -> stringResource(R.string.appkit_im_status_sent)
        ImDeliveryStatus.Delivered -> stringResource(R.string.appkit_im_status_delivered)
        ImDeliveryStatus.Read -> stringResource(R.string.appkit_im_status_read)
        ImDeliveryStatus.Failed -> stringResource(R.string.appkit_im_status_failed)
    }

@Composable
private fun Composer(
    draft: String,
    capabilities: ImCapabilities,
    onDraftChange: (String) -> Unit,
    onSend: () -> Unit,
) {
    val sendable = ImViewModel.canSend(draft, capabilities)
    Row(
        modifier =
            Modifier
                .fillMaxWidth()
                .padding(AppTheme.spacing.md),
        horizontalArrangement = Arrangement.spacedBy(AppTheme.spacing.sm),
        verticalAlignment = Alignment.Bottom,
    ) {
        OutlinedTextField(
            value = draft,
            onValueChange = onDraftChange,
            modifier = Modifier.weight(1f),
            placeholder = { Text(stringResource(R.string.appkit_im_input_hint)) },
            maxLines = 4,
            supportingText =
                if (draft.length > capabilities.maxTextLength) {
                    { Text(stringResource(R.string.appkit_im_too_long, capabilities.maxTextLength)) }
                } else {
                    null
                },
        )
        Button(onClick = onSend, enabled = sendable) {
            Text(stringResource(R.string.appkit_im_send))
        }
    }
}
