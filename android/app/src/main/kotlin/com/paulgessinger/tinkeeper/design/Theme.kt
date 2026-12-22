package com.paulgessinger.tinkeeper.design

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import com.paulgessinger.tinkeeper.R

/** The Shelf colours, from `docs/mockups/core-screens.html`. */
@Immutable
data class ShelfColors(
    val isDark: Boolean,
    val background: Color,
    val ink: Color,
    val secondary: Color,
    val shelf: Color,
    val hairline: Color,
    val fill: Color,
    /** Sheets and menus, which lie above the page. */
    val raised: Color,
    val tint: Color,
    val onTint: Color,
    /** Behind something selected. */
    val selection: Color,
    /** Below the minimum. */
    val attention: Color,
    /** Outlines of what is missing. */
    val ghost: Color,
    val danger: Color,
)

private val lightColors = ShelfColors(
    isDark = false,
    background = Color(0xFFFFFFFF),
    ink = Color(0xFF15201B),
    secondary = Color(0xFF57645D),
    shelf = Color(0xFFBCC7C1),
    hairline = Color(0xFFE1E7E4),
    fill = Color(0xFFEEF2F0),
    raised = Color(0xFFFFFFFF),
    tint = Color(0xFF0F5B46),
    onTint = Color(0xFFFFFFFF),
    selection = Color(0xFFD5E7DF),
    attention = Color(0xFF855400),
    ghost = Color(0xFF7D8A84),
    danger = Color(0xFFB3261E),
)

private val darkColors = ShelfColors(
    isDark = true,
    background = Color(0xFF0A0E0C),
    ink = Color(0xFFEFF4F1),
    secondary = Color(0xFFA0ADA7),
    shelf = Color(0xFF46534C),
    hairline = Color(0xFF232B27),
    fill = Color(0xFF1B2320),
    raised = Color(0xFF141A17),
    tint = Color(0xFF7FD3B2),
    onTint = Color(0xFF06271C),
    selection = Color(0xFF214437),
    attention = Color(0xFFF3B72F),
    ghost = Color(0xFF82908A),
    danger = Color(0xFFF2B8B5),
)

private val LocalColors = staticCompositionLocalOf { lightColors }

object Theme {
    val colors: ShelfColors
        @Composable @ReadOnlyComposable get() = LocalColors.current

    /** Expiry tags, the same in both appearances. */
    val tag = Color(0xFFF3B72F)
    val onTag = Color(0xFF2A1C00)

    /** The sign-in page is green in both appearances. */
    val brand = Color(0xFF0F5B46)
    val brandShelf = Color(0xFF2F7A63)

    private val wideFamily = FontFamily(Font(R.font.roboto_flex_wide, FontWeight.Bold))

    /** The wide face of titles and counts. */
    fun wide(size: TextUnit) = TextStyle(
        fontFamily = wideFamily,
        fontWeight = FontWeight.Bold,
        fontSize = size,
        lineHeight = 1.15.em,
        fontFeatureSettings = "tnum",
    )
}

/** Closer together than Material has it, so that more fits next to the packages. */
private val typography = Typography().run {
    copy(
        bodyLarge = bodyLarge.copy(letterSpacing = 0.sp),
        bodyMedium = bodyMedium.copy(letterSpacing = 0.sp),
    )
}

@Composable
fun TinkeeperTheme(isDark: Boolean = isSystemInDarkTheme(), content: @Composable () -> Unit) {
    val colors = if (isDark) darkColors else lightColors
    val scheme = (if (isDark) darkColorScheme() else lightColorScheme()).copy(
        primary = colors.tint,
        onPrimary = colors.onTint,
        primaryContainer = colors.selection,
        onPrimaryContainer = colors.ink,
        secondary = colors.tint,
        onSecondary = colors.onTint,
        secondaryContainer = colors.selection,
        onSecondaryContainer = colors.ink,
        tertiary = colors.tint,
        onTertiary = colors.onTint,
        background = colors.background,
        onBackground = colors.ink,
        surface = colors.background,
        onSurface = colors.ink,
        surfaceVariant = colors.fill,
        onSurfaceVariant = colors.secondary,
        surfaceTint = colors.tint,
        surfaceContainerLowest = colors.background,
        surfaceContainerLow = colors.raised,
        surfaceContainer = colors.raised,
        surfaceContainerHigh = colors.raised,
        surfaceContainerHighest = colors.fill,
        outline = colors.ghost,
        outlineVariant = colors.hairline,
        error = colors.danger,
    )
    CompositionLocalProvider(LocalColors provides colors) {
        MaterialTheme(scheme, typography = typography, content = content)
    }
}
