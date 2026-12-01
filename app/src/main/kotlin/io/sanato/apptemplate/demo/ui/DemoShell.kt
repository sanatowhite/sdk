package io.sanato.apptemplate.demo.ui

import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Build
import androidx.compose.material.icons.outlined.Home
import androidx.compose.material.icons.outlined.List
import androidx.compose.material.icons.outlined.Star
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.sanato.apptemplate.demo.CapabilityStatus

/**
 * The four tabs, in the order `docs/demo-parity.md` fixes for both platforms. `key` is what the
 * `demoTab` intent extra accepts, so `run-android-demo.sh` can drive the same list it screenshots.
 */
enum class DemoTab(
    val key: String,
    val label: String,
    val icon: ImageVector,
) {
    CAPABILITIES("capabilities", "Capabilities", Icons.Outlined.Home),
    COMPONENTS("components", "Components", Icons.Outlined.Star),
    SCREENS("screens", "Screens", Icons.Outlined.List),
    DIAGNOSTICS("diagnostics", "Diagnostics", Icons.Outlined.Build),
    ;

    companion object {
        fun fromKey(raw: String?): DemoTab =
            entries.firstOrNull { it.key.equals(raw?.trim(), ignoreCase = true) } ?: CAPABILITIES
    }
}

/** Intent extra names — the Android equivalent of the iOS `-demoTab` / `-demoMatrix` arguments. */
object DemoIntentExtras {
    const val TAB = "demoTab"
    const val RUN_ALL = "demoRunAll"
    const val MATRIX = "demoMatrix"
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DemoShell(
    tab: DemoTab,
    onTabSelected: (DemoTab) -> Unit,
    actions: @Composable RowScope.() -> Unit = {},
    content: @Composable (PaddingValues) -> Unit,
) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(tab.label) },
                actions = actions,
            )
        },
        bottomBar = {
            NavigationBar {
                DemoTab.entries.forEach { entry ->
                    NavigationBarItem(
                        selected = entry == tab,
                        onClick = { onTabSelected(entry) },
                        icon = { Icon(entry.icon, contentDescription = entry.label) },
                        label = { Text(entry.label) },
                    )
                }
            }
        },
        content = content,
    )
}

/**
 * The three status words are the shared vocabulary; the colours are the Android equivalents of
 * the iOS semantic roles (green / red / gray).
 */
@Composable
fun StatusBadge(
    status: String,
    modifier: Modifier = Modifier,
) {
    val background =
        when (status) {
            CapabilityStatus.PASS.label -> PassGreen
            CapabilityStatus.FAIL.label -> MaterialTheme.colorScheme.error
            else -> SkipGray
        }
    Surface(
        modifier = modifier,
        color = background,
        shape = MaterialTheme.shapes.small,
    ) {
        Text(
            text = status,
            color = Color.White,
            style = MaterialTheme.typography.labelSmall,
            fontWeight = FontWeight.Bold,
            modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp),
        )
    }
}

@Composable
fun Mono(
    text: String,
    modifier: Modifier = Modifier,
    color: Color = MaterialTheme.colorScheme.onSurfaceVariant,
    maxLines: Int = 1,
    minLines: Int = 1,
) {
    Text(
        text = text,
        modifier = modifier,
        fontFamily = FontFamily.Monospace,
        style = MaterialTheme.typography.bodySmall,
        color = color,
        maxLines = maxLines,
        minLines = minLines,
        overflow = TextOverflow.Ellipsis,
    )
}

private val PassGreen = Color(0xFF2E7D32)
private val SkipGray = Color(0xFF616161)
