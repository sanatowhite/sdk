package io.sanato.appkit.core.ui.theme

import androidx.compose.material3.Typography

// M3 默认 Typography() 已经是一套完整、可读的排版尺度——
// 只有 fork 出去的项目要换自定义字体时才需要在这里覆盖具体 TextStyle。
//
// 公开的:宿主要么复用它(自己的 MaterialTheme 只换颜色、不重猜字号),要么在测试/能力矩阵里
// 断言"主题真的给了一套排版,而不是一个空的 Typography()"。15 个槽位在 [AppTypography] 上
// 全部有实值;改这里等于改宿主的排版契约,不是内部实现细节。
val AppTypography = Typography()
