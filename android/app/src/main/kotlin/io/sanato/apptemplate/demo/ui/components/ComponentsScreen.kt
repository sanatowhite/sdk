package io.sanato.apptemplate.demo.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.sanato.appkit.core.common.UiState
import io.sanato.appkit.core.ui.components.EmptyState
import io.sanato.appkit.core.ui.components.ErrorState
import io.sanato.appkit.core.ui.components.LoadingState
import io.sanato.appkit.core.ui.components.StateContent
import io.sanato.appkit.core.ui.theme.AppTheme
import io.sanato.appkit.core.ui.theme.Spacing
import io.sanato.apptemplate.demo.DemoEnvironment
import io.sanato.apptemplate.demo.ROW_UI

/**
 * `:core-ui` on screen: the theme (via the shell's `AppTemplateTheme`), the spacing scale, the
 * four state views and the typography ramp. Stateless — the toggle reports up to its ViewModel.
 */
@Composable
fun ComponentsScreen(
    state: ComponentsUiState,
    onToggleTheme: () -> Unit,
    padding: PaddingValues,
    modifier: Modifier = Modifier,
) {
    LaunchedEffect(Unit) { DemoEnvironment.markRendered(ROW_UI) }
    LazyColumn(
        modifier = modifier.fillMaxWidth().padding(padding),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item {
            SectionTitle("Theme")
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Dark theme", modifier = Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
                Switch(checked = state.darkTheme, onCheckedChange = { onToggleTheme() })
            }
            Text(
                text = "toggled ${state.toggles}× — dynamic colour is on above API 31",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }

        item {
            SectionTitle("Spacing scale")
            SpacingScale()
        }

        item {
            SectionTitle("State views")
            Text(
                text = "Loading / Empty / Error / StateContent(data)",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            StateViewBox { LoadingState() }
            StateViewBox { EmptyState(message = "Nothing here yet") }
            StateViewBox { ErrorState(message = "Something went wrong", onRetry = {}) }
            StateViewBox {
                StateContent(state = UiState.success("Loaded from core-ui"), onRetry = {}) { value ->
                    Text("StateContent → $value")
                }
            }
        }

        item {
            SectionTitle("Typography")
            Text("displaySmall", style = MaterialTheme.typography.displaySmall)
            Text("headlineSmall", style = MaterialTheme.typography.headlineSmall)
            Text("titleMedium", style = MaterialTheme.typography.titleMedium)
            Text("bodyMedium — the SDK's default body size", style = MaterialTheme.typography.bodyMedium)
            Text("labelSmall", style = MaterialTheme.typography.labelSmall)
        }
    }
}

@Composable
private fun SpacingScale() {
    val spacing = Spacing()
    val steps =
        listOf(
            "xs" to spacing.xs,
            "sm" to spacing.sm,
            "md" to spacing.md,
            "lg" to spacing.lg,
            "xl" to spacing.xl,
        )
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        steps.forEach { (name, value) ->
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(text = name, modifier = Modifier.width(32.dp), style = MaterialTheme.typography.bodySmall)
                Box(
                    modifier =
                        Modifier
                            .height(16.dp)
                            .width(value)
                            .background(MaterialTheme.colorScheme.primary),
                )
                Text(
                    text = " ${value.value.toInt()} dp",
                    style = MaterialTheme.typography.bodySmall,
                    modifier = Modifier.padding(start = AppTheme.spacing.sm),
                )
            }
        }
    }
}

@Composable
private fun StateViewBox(content: @Composable () -> Unit) {
    HorizontalDivider()
    Box(modifier = Modifier.fillMaxWidth().height(120.dp)) { content() }
}

@Composable
private fun SectionTitle(title: String) {
    Text(
        text = title,
        style = MaterialTheme.typography.titleMedium,
        fontWeight = FontWeight.SemiBold,
        modifier = Modifier.padding(bottom = 6.dp),
    )
}
