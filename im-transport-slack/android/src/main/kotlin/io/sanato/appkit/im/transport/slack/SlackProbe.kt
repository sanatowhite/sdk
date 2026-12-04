package io.sanato.appkit.im.transport.slack

import io.sanato.appkit.core.common.AppResult

/**
 * Validates Slack credentials **before** anything is persisted.
 *
 * The settings screen hands the user's pasted `xoxb-` here first: a token that fails
 * `auth.test` must never be written to disk, otherwise the app retries a dead token forever and
 * the only feedback is a stuck "connecting" state.
 *
 * Kept separate from [SlackTransport] because a probe must not open a session, start a poll
 * worker, or touch [io.sanato.appkit.core.im.ImStore] — it is one request with no side effects.
 */
public object SlackProbe {
    public suspend fun authTest(
        credentials: SlackCredentialProvider,
        baseUrl: String = "https://slack.com/api/",
    ): AppResult<SlackAuth> = SlackWebApi(baseUrl = baseUrl, credentials = credentials).authTest()
}
