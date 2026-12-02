package io.sanato.apptemplate.demo.ui.capabilities

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.sanato.apptemplate.demo.CapabilityRow
import io.sanato.apptemplate.demo.DemoEnvironment
import io.sanato.apptemplate.demo.ROW_SECTIONS
import io.sanato.apptemplate.demo.ui.Mono
import io.sanato.apptemplate.demo.ui.StatusBadge

/**
 * The module matrix. Stateless: it draws [state] and reports taps — `CapabilitiesViewModel` owns
 * everything else. One card per row, one card style, exactly as the spec's row layout says.
 */
@Composable
fun CapabilitiesScreen(
    state: CapabilitiesUiState,
    onRunAll: () -> Unit,
    onToggleRow: (String) -> Unit,
    padding: PaddingValues,
    modifier: Modifier = Modifier,
) {
    val byId = state.rows.associateBy { it.id }
    LazyColumn(
        modifier = modifier.fillMaxSize().padding(padding),
        contentPadding = PaddingValues(bottom = 24.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        item {
            SummaryRow(state = state, onRunAll = onRunAll)
        }
        ROW_SECTIONS.forEach { (section, ids) ->
            item(key = "section-${section.name}") {
                Text(
                    text = section.title,
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.primary,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier.padding(start = 12.dp, top = 14.dp, bottom = 2.dp),
                )
            }
            items(ids.mapNotNull(byId::get), key = { it.id }) { row ->
                CapabilityCard(
                    row = row,
                    expanded = row.id in state.expanded,
                    onClick = { onToggleRow(row.id) },
                )
            }
        }
    }
}

@Composable
private fun SummaryRow(
    state: CapabilitiesUiState,
    onRunAll: () -> Unit,
) {
    Column(modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(
                text = "${state.passCount} PASS · ${state.failCount} FAIL · ${state.skippedCount} SKIPPED",
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.SemiBold,
            )
            if (!state.hasRun) {
                Text(
                    text = "— tap “Run all”",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.clickable(onClick = onRunAll),
                )
            }
        }
        Mono(
            text =
                when {
                    state.running -> "running every probe…"
                    state.generatedAt != null -> "generatedAt=${state.generatedAt} rows=${state.rows.size}"
                    else -> "not run yet"
                },
        )
        state.matrixPath?.let { path -> Mono(text = path, maxLines = 1) }
        val rendered = DemoEnvironment.renderedScreens()
        if (rendered.isNotEmpty()) {
            Mono(text = "rendered tabs/screens: ${rendered.joinToString(", ")}", maxLines = 2)
        }
    }
}

@Composable
private fun CapabilityCard(
    row: CapabilityRow,
    expanded: Boolean,
    onClick: () -> Unit,
) {
    Card(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 8.dp),
        onClick = onClick,
    ) {
        Column(modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Mono(
                    text = row.id,
                    modifier = Modifier.width(128.dp),
                    color = MaterialTheme.colorScheme.onSurface,
                )
                Text(
                    text = row.module,
                    style = MaterialTheme.typography.titleSmall,
                    modifier = Modifier.weight(1f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                StatusBadge(status = row.status)
            }
            Mono(
                text = row.detail,
                modifier = Modifier.padding(top = 4.dp),
                maxLines = if (expanded) 8 else 2,
                minLines = if (expanded) 1 else 2,
            )
        }
    }
}
