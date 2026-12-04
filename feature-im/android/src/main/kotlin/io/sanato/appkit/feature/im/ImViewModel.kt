package io.sanato.appkit.feature.im

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dagger.hilt.android.lifecycle.HiltViewModel
import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.common.UiState
import io.sanato.appkit.core.im.ImCapabilities
import io.sanato.appkit.core.im.ImClient
import io.sanato.appkit.core.im.ImContent
import io.sanato.appkit.core.im.ImConversation
import io.sanato.appkit.core.im.ImConversationQuery
import io.sanato.appkit.core.im.ImDraft
import io.sanato.appkit.core.im.ImIds
import io.sanato.appkit.core.im.ImMessage
import io.sanato.appkit.core.im.asImError
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.launch
import javax.inject.Inject

/**
 * Reference view-model for the two IM screens. It owns **no** transport, no
 * crypto and no session state — everything comes from [ImClient], which the host
 * binds through `:im-hilt` after choosing a transport
 * (docs/im-usage-android.md §3–§4).
 *
 * Deliberate choices, copied from the engine's contract:
 * - `send()` success means "queued locally", so the list is the source of truth
 *   for delivery state. This view-model never invents a `Sent` state.
 * - conversation/message lists are `Flow`s from the store, not per-event state:
 *   a slow UI cannot lose a message (docs/im-sdk-architecture.md §4.6).
 * - `clientMessageId` is generated once per send and reused by [retry]; the UI
 *   never mints a new one on failure.
 */
@HiltViewModel
public class ImViewModel
    @Inject
    constructor(
        private val client: ImClient,
    ) : ViewModel() {
        private val errorFlow = MutableSharedFlow<Throwable>(extraBufferCapacity = 8)

        /** Transient failures worth a snackbar. Never carries message text. */
        public val errors: SharedFlow<Throwable> = errorFlow.asSharedFlow()

        public fun conversations(): Flow<UiState<List<ImConversation>>> =
            client
                .conversations(ImConversationQuery.default())
                .map<List<ImConversation>, UiState<List<ImConversation>>> { UiState.success(it) }
                .onStart { emit(UiState.loading()) }
                .catch { emit(UiState.failure(it.asImError())) }

        public fun messages(conversationId: String): Flow<UiState<List<ImMessage>>> =
            client
                .messages(conversationId)
                .map<List<ImMessage>, UiState<List<ImMessage>>> { UiState.success(it) }
                .onStart { emit(UiState.loading()) }
                .catch { emit(UiState.failure(it.asImError())) }

        /**
         * Queues one text message. A `Failure` here means "not accepted into the
         * outbox" (auth, too large, channel down) — the UI surfaces it and leaves
         * the draft intact; a successful queue is rendered by the store flow.
         */
        public fun send(
            conversationId: String,
            text: String,
            capabilities: ImCapabilities,
        ) {
            val body = text.trim()
            if (!canSend(body, capabilities)) return
            viewModelScope.launch {
                val draft =
                    ImDraft
                        .Builder(
                            clientMessageId = ImIds.clientMessageId(),
                            conversationId = conversationId,
                            content = ImContent.Text(body),
                            sentAtMillis = System.currentTimeMillis(),
                        ).build()
                when (val result = client.send(draft)) {
                    is AppResult.Success -> Unit
                    is AppResult.Failure -> errorFlow.emit(result.error.asImError())
                }
            }
        }

        /** Retries the **same** `clientMessageId` the outbox already holds. */
        public fun retry(clientMessageId: String) {
            viewModelScope.launch {
                when (val result = client.retry(clientMessageId)) {
                    is AppResult.Success -> Unit
                    is AppResult.Failure -> errorFlow.emit(result.error.asImError())
                }
            }
        }

        public fun markRead(
            conversationId: String,
            upToSeq: Long,
        ) {
            if (upToSeq <= 0L) return
            viewModelScope.launch {
                when (val result = client.markRead(conversationId, upToSeq)) {
                    is AppResult.Success -> Unit
                    is AppResult.Failure -> errorFlow.emit(result.error.asImError())
                }
            }
        }

        public fun setTyping(
            conversationId: String,
            typing: Boolean,
        ) {
            viewModelScope.launch { client.setTyping(conversationId, typing) }
        }

        public fun resync() {
            viewModelScope.launch { client.resync() }
        }

        public companion object {
            /**
             * One place for the "can I send this" rule so the button state and the
             * submit path cannot disagree. `maxTextLength` is the carrier ceiling
             * from [ImCapabilities]; counting `String.length` here matches what the
             * transports enforce on the wire (they also cap the whole envelope).
             */
            public fun canSend(
                text: String,
                capabilities: ImCapabilities,
            ): Boolean = text.isNotBlank() && text.length <= capabilities.maxTextLength
        }
    }
