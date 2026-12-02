package io.sanato.appkit.feature.update

import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import io.sanato.appkit.core.ui.theme.AppTemplateTheme
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class UpdateDialogTest {
    @get:Rule
    val composeRule = createComposeRule()

    /**
     * Regression: the Downloading dialog used to have `onDismissRequest = {}` and
     * `confirmButton = {}` — a modal with no way out, and (before
     * `UpdateDownloader` stopped reporting a missing DownloadManager row as
     * `STATUS_RUNNING`) a state that could last forever. Without the fix there is
     * no "Close" node and this test fails with "no node found".
     */
    @Test
    fun `the downloading dialog can be closed`() {
        var dismissed = false
        composeRule.setContent {
            AppTemplateTheme(dynamicColor = false) {
                UpdateDialog(
                    state = UpdateUiState.Downloading(bytesDownloaded = 100L, totalBytes = 1_000L),
                    onDownload = {},
                    onInstall = {},
                    onDismiss = { dismissed = true },
                )
            }
        }

        composeRule.onNodeWithText("Close").performClick()

        assertTrue(dismissed)
    }
}
