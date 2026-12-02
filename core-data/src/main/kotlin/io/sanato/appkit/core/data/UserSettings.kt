package io.sanato.appkit.core.data

enum class ThemeMode { SYSTEM, LIGHT, DARK }

// 语言不进这里——由 AppCompatDelegate 托管(Phase 7),不是 DataStore 的职责。
data class UserSettings(
    val themeMode: ThemeMode = ThemeMode.SYSTEM,
    val dynamicColorEnabled: Boolean = true,
    val notificationsEnabled: Boolean = true,
    /**
     * 是否允许诊断数据离开设备(崩溃上报、分析事件,以及被勾选时的反馈附件)。
     *
     * **默认 `true`**(opt-out):克隆下来就能拿到崩溃率与基础分析,这是模板的默认取向。
     * 用户在设置页的 "Share diagnostics" 里关掉之后,这条偏好会通过宿主的 initializer
     * 喂给 `Telemetry.setCollectionEnabled`,Analytics/Crashlytics 会被真正关掉——不是
     * 只改界面文字。
     *
     * ⚠️ 面向 GDPR/中国个人信息保护法这类需要"事先同意"的司法辖区,宿主**必须**在首启
     * 或引导页把它改成 `false`,同时把 [consentVersion] 当作"问过没有"的标记使用:
     * `consentVersion < CURRENT_CONSENT_VERSION` = 还没问过。默认 `true` 的代价正是
     * "首次启动就在采集,而用户还没看到任何提示",这个取舍由宿主承担,模板提供机制
     * (开关真的生效 + 可注入默认值),不替宿主做法律判断。
     */
    val telemetryEnabled: Boolean = true,
    val consentVersion: Int = 0,
    // 全新安装也要写这个值(见 :app What's New 的接入点),否则首次启动就弹更新日志。
    val lastSeenWhatsNewVersionCode: Int = 0,
)
