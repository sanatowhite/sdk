package io.sanato.appkit.core.ui.theme

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.sp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

/**
 * The theme values are public so a host — and the capability-matrix demo — can assert what
 * [AppTemplateTheme] actually picked instead of only looking at a screenshot. These tests are
 * the contract those assertions rely on: the two fallback schemes differ, and the type scale
 * carries real sizes rather than being an empty `Typography()`.
 *
 * Nothing here needs Android or Robolectric: `lightColorScheme`/`darkColorScheme`/`Typography`
 * are plain value constructors.
 */
class ThemeTokensTest {
    @Test
    fun `the light and dark fallback schemes differ`() {
        // Both schemes are wired into AppTemplateTheme; if a fork pastes the same seed colour
        // into both, following the system dark theme silently stops doing anything.
        assertNotEquals(LightColorScheme.primary, DarkColorScheme.primary)
        assertNotEquals(LightColorScheme.secondary, DarkColorScheme.secondary)
        assertNotEquals(LightColorScheme.tertiary, DarkColorScheme.tertiary)
        assertNotEquals(LightColorScheme.surface, DarkColorScheme.surface)
        assertNotEquals(LightColorScheme.onSurface, DarkColorScheme.onSurface)
    }

    @Test
    fun `the fallback schemes keep the brand seed colours`() {
        // These are the documented fallback on API 24-30 and whenever dynamic colour is off.
        assertEquals(Color(0xFF3B6939), LightColorScheme.primary)
        assertEquals(Color(0xFFA1D399), DarkColorScheme.primary)
    }

    @Test
    fun `the type scale carries real sizes on every slot`() {
        val styles =
            listOf(
                AppTypography.displayLarge,
                AppTypography.displayMedium,
                AppTypography.displaySmall,
                AppTypography.headlineLarge,
                AppTypography.headlineMedium,
                AppTypography.headlineSmall,
                AppTypography.titleLarge,
                AppTypography.titleMedium,
                AppTypography.titleSmall,
                AppTypography.bodyLarge,
                AppTypography.bodyMedium,
                AppTypography.bodySmall,
                AppTypography.labelLarge,
                AppTypography.labelMedium,
                AppTypography.labelSmall,
            )
        styles.forEachIndexed { index, style ->
            assertSpecified(index, style)
        }
    }

    @Test
    fun `the type scale matches the template's documented sizes`() {
        // A host that reuses AppTypography without a full MaterialTheme gets these sizes; a fork
        // that replaces the scale has to update this test, which is the point.
        assertEquals(16.sp, AppTypography.bodyLarge.fontSize)
        assertEquals(24.sp, AppTypography.bodyLarge.lineHeight)
        assertEquals(22.sp, AppTypography.titleLarge.fontSize)
        assertEquals(28.sp, AppTypography.titleLarge.lineHeight)
        assertEquals(11.sp, AppTypography.labelSmall.fontSize)
    }

    private fun assertSpecified(
        index: Int,
        style: TextStyle,
    ) {
        assertNotEquals("slot $index has no font size", TextUnit.Unspecified, style.fontSize)
        assertNotEquals("slot $index has no line height", TextUnit.Unspecified, style.lineHeight)
    }
}
