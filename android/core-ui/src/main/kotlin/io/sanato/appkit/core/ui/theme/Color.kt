package io.sanato.appkit.core.ui.theme

import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.graphics.Color

// 品牌 seed color——API 24-30(无动态取色)以及关闭动态取色时的静态兜底方案。
// fork 出去的项目通常会替换成自己的品牌色,这里只需要一组自洽、可读的默认值。
//
// 公开的:宿主可以拿它做两件事——API 31+ 但关掉动态取色时直接复用品牌色,以及断言
// "AppTemplateTheme 到底挑了哪一套"(light/dark 必须真的不同,否则跟随系统深色主题是假的)。
private val SeedPrimary = Color(0xFF3B6939)
private val SeedSecondary = Color(0xFF53634F)
private val SeedTertiary = Color(0xFF38656B)

val LightColorScheme =
    lightColorScheme(
        primary = SeedPrimary,
        secondary = SeedSecondary,
        tertiary = SeedTertiary,
    )

val DarkColorScheme =
    darkColorScheme(
        primary = Color(0xFFA1D399),
        secondary = Color(0xFFBBCCB4),
        tertiary = Color(0xFFA1CED4),
    )
