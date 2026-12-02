package io.sanato.appkit.core.data

enum class ThemeMode { SYSTEM, LIGHT, DARK }

// 语言不进这里——由 AppCompatDelegate 托管(Phase 7),不是 DataStore 的职责。
data class UserSettings(
    val themeMode: ThemeMode = ThemeMode.SYSTEM,
    val dynamicColorEnabled: Boolean = true,
    val notificationsEnabled: Boolean = true,
    /**
     * 是否允许诊断数据离开设备(崩溃上报、分析事件、反馈附件之外的一切遥测)。
     *
     * **默认 `false`**——这是 opt-in,不是 opt-out。理由:"从来没被问过"和"被问过、
     * 拒绝了"在用户体验上是同一件事(都还没同意),凭什么前者算同意?默认开着意味着
     * 全新安装的第一次启动就已经在采集/上传,而用户从没看到过任何提示。
     *
     * 想知道"用户到底有没有被问过",读 [consentVersion](与消费方的
     * `CURRENT_CONSENT_VERSION` 比较):小于它 = 还没问过,宿主应当负责问(常见做法是
     * 首启页上的一个开关,或隐私政策页里的勾选)。这个区别很重要:*问过且拒绝* 的
     * 用户不该每次启动都被再问一遍。
     *
     * 打开之后的效果是真实的:这条偏好由宿主的 initializer 喂给
     * `Telemetry.setCollectionEnabled`(模板实现见 `:app` 的 `TelemetryConsentModule`)。
     */
    val telemetryEnabled: Boolean = false,
    val consentVersion: Int = 0,
    // 全新安装也要写这个值(见 :app What's New 的接入点),否则首次启动就弹更新日志。
    val lastSeenWhatsNewVersionCode: Int = 0,
)
