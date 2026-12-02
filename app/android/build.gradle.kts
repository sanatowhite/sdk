import java.io.File
import java.security.MessageDigest
plugins {
    alias(libs.plugins.sanato.android.application)
    alias(libs.plugins.sanato.android.hilt)
    alias(libs.plugins.kotlin.compose)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.aboutlibraries)
    alias(libs.plugins.baselineprofile)
    // Firebase 是这个模板的默认遥测后端(见 :telemetry-firebase README)——
    // 不再走 telemetryFirebaseEnabled 开关。fork 者换掉 app/android/google-services.json
    // 指向自己的 Firebase 项目就行;仓库里提交的是一份指向不存在项目的占位
    // json,能让 :app 开箱编译/运行,但真实上报不到任何地方。
    alias(libs.plugins.google.services)
    alias(libs.plugins.firebase.crashlytics)
}

android {
    namespace = "io.sanato.apptemplate"

    buildFeatures {
        compose = true
    }
}

// The demo's `sdk-bom` row asserts that the demo covers every *published* module. The list has to
// come from the build, not from a hand-maintained copy in the demo code, so it is generated from
// the same fact `verifySdkModuleList` gates on (which subprojects apply `maven-publish`) and
// shipped as a raw resource. `:logkit` rides along because it ships in the app even though it is
// not published.
abstract class GenerateSdkModulesResource : DefaultTask() {
    @get:Input
    abstract val modules: ListProperty<String>

    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty

    @TaskAction
    fun write() {
        // The variant API hands us a `res` *root*; AGP only indexes typed subdirectories.
        val rawDirectory = File(outputDir.get().asFile, "raw").apply { mkdirs() }
        rawDirectory.resolve("sdk_modules.txt").writeText(modules.get().joinToString("\n") + "\n")
    }
}

val generateSdkModulesResource =
    tasks.register<GenerateSdkModulesResource>("generateSdkModulesResource") {
        description = "Writes the published-module list the demo's sdk-bom row asserts against."
        modules.set(
            providers.provider {
                rootProject.subprojects
                    .filter { it.plugins.hasPlugin("maven-publish") }
                    .map { it.path }
                    .sorted() + ":logkit"
            },
        )
    }

androidComponents {
    onVariants { variant ->
        variant.sources.res
            ?.addGeneratedSourceDirectory(generateSdkModulesResource, GenerateSdkModulesResource::outputDir)
    }
}

baselineProfile {
    // 生成物提交进版本库，是构建输入不是输出——见 baselineprofile/README 里的说明。
    // 不在每次构建时自动跑一遍 instrumented test（很慢），改为手动/发版触发。
    automaticGenerationDuringBuild = false
}

aboutLibraries {
    // 离线模式:构建期不联网抓 license,CI 不会因为这一步变成不确定的网络依赖。
    offlineMode = true
}

dependencies {
    implementation(project(":core-common"))
    implementation(project(":core-common-hilt"))
    // WebSocket demo 页(ui/websocket/)直接用 WebSocketFactory/HttpClientFactory——
    // 之前只通过 :net-telemetry-hilt 的 api(project(":core-net")) 传递可见,这里
    // 显式加一条直接依赖,因为 :app 现在是真的在用它的类型,不只是传递可见。
    implementation(project(":core-net"))
    implementation(project(":core-init"))
    implementation(project(":core-init-hilt"))
    implementation(project(":core-ui"))
    implementation(project(":core-data"))
    implementation(project(":core-data-hilt"))
    implementation(project(":core-telemetry"))
    implementation(project(":core-telemetry-hilt"))
    implementation(project(":net-telemetry-hilt"))
    implementation(project(":updatechecker"))
    // 加密滚动日志 SDK——见 logkit/README.md。零内部依赖，:app 是唯一的接线方。
    implementation(project(":logkit"))
    // 默认遥测后端——见 app/android/build.gradle.kts 顶部 plugins{} 块的说明。
    implementation(project(":telemetry-firebase"))
    // 设置/关于/隐私政策/用户协议/同意/What's New——见 feature-settings/README.md。
    implementation(project(":feature-settings"))
    // 反馈页(邮件形式,附带截图/日志)——见 feature-feedback/README.md。
    implementation(project(":feature-feedback"))
    // 开源许可页——依赖下面 aboutLibraries{} 生成的 R.raw.aboutlibraries,
    // 见 feature-licenses/README.md。
    implementation(project(":feature-licenses"))
    // 更新检查对话框 + 状态持有——见 feature-update/README.md。
    implementation(project(":feature-update"))
    // Firebase Auth 托管登录(邮箱+密码/Google/Apple/手机验证码)——见
    // core-auth/auth-firebase/auth-net-hilt/feature-auth 各自 README.md。
    implementation(project(":core-auth"))
    implementation(project(":auth-firebase"))
    implementation(project(":auth-net-hilt"))
    implementation(project(":feature-auth"))
    // 断点续传下载库(并发上限/后台前台服务/通知栏进度)——demo 页在
    // ui/download/，见 downloadkit/README.md、downloadkit-hilt/README.md。
    implementation(project(":downloadkit"))
    implementation(project(":downloadkit-hilt"))
    // The four-tab demo (demo/) exercises every published module, so the app now depends on the
    // ones the old Home/WebSocket/Download screens did not need.
    implementation(project(":backupkit"))
    implementation(project(":backupkit-drive"))
    implementation(project(":core-files"))
    implementation(project(":core-flags"))
    implementation(project(":core-i18n"))
    implementation(project(":permissionkit"))
    // 运行时完整性自检（签名 + root 启发式），见 integritykit/README.md。
    implementation(project(":integritykit"))
    implementation(project(":safemodekit"))

    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.appcompat)
    implementation(libs.androidx.navigation.compose)
    implementation(libs.kotlinx.serialization.json)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(libs.androidx.lifecycle.viewmodel.compose)
    implementation(libs.androidx.datastore.preferences)

    val composeBom = platform(libs.androidx.compose.bom)
    implementation(composeBom)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.compose.material3)
    implementation(libs.androidx.compose.material.icons.core)
    implementation(libs.androidx.compose.ui.tooling.preview)
    debugImplementation(libs.androidx.compose.ui.tooling)

    debugImplementation(project(":debug-tools"))

    implementation(libs.androidx.profileinstaller)
    baselineProfile(project(":baselineprofile"))

    testImplementation(libs.junit4)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.turbine)
    testImplementation(libs.mockk)
    testImplementation(testFixtures(project(":core-data")))
    // LogKitInstallCorruptionReportingTest 要跑真实的 `LogKit.install()` + 真实 filesDir:
    // "损坏报告的注册必须发生在 DI 组装之前"这件事只有端到端跑一遍才成立,
    // 纯 JVM 测试连 Application/filesDir 都拿不到。
    testImplementation(libs.robolectric)
    testImplementation(libs.androidx.test.core)
}

/**
 * Refuses to build a release APK whose `:logkit` recipient public key is still the
 * template's throwaway key.
 *
 * Why this exists: `logkit/android/src/main/java/io/sanato/logkit/BuiltInRecipientKey.kt` ships a
 * public key whose *private* half is committed right next to it
 * (`logkit/android/keys/debug-private-key.pem`). That is deliberate for the template — a fresh
 * clone can read its own dev-build logs without running keygen first — but a fork that
 * forgets `tools/logkit-keygen.sh` (TEMPLATE.md fork checklist step 8) encrypts every
 * user's logs to a key anyone with this repository can decrypt. Before this task the only
 * protection was a paragraph of prose, and `.gitleaks.toml` allowlists that exact path, so
 * overwriting it with a production key would also have gone unnoticed.
 *
 * Gated on `-PrequireRecipientKeyRotation` (the release workflow sets it) so a fork can
 * still build release variants locally while it is trying things out.
 *
 * `BuiltInRecipientKey` is `internal`, so this reads the source file rather than the
 * compiled class — a plain text parse of the `byteArrayOf(...)` literal, which is exactly
 * what gets compiled.
 */
val verifyRecipientKeyRotation =
    tasks.register("verifyRecipientKeyRotation") {
        group = "verification"
        description = "Fails when :logkit still uses the template's throwaway recipient public key."

        val keySource = rootProject.file("logkit/android/src/main/java/io/sanato/logkit/BuiltInRecipientKey.kt")
        inputs.file(keySource)
        // SHA-256(SPKI DER)[0..3] of the template's committed throwaway keypair.
        val templateKeyId = 0xa5eda67a.toInt()

        doLast {
            check(keySource.isFile) { "missing ${keySource.path}" }
            val text = keySource.readText()
            val literal =
                Regex("""PUBLIC_KEY_SPKI_DER[^=]*=\s*byteArrayOf\(([^)]*)\)""", RegexOption.DOT_MATCHES_ALL)
                    .find(text)
                    ?.groupValues
                    ?.get(1)
                    ?: error("could not locate PUBLIC_KEY_SPKI_DER's byteArrayOf(...) in ${keySource.path}")
            val der =
                literal
                    .split(',')
                    .mapNotNull { it.trim().toIntOrNull() }
                    .map { it.toByte() }
                    .toByteArray()
            check(der.isNotEmpty()) { "parsed an empty SPKI DER from ${keySource.path}" }
            val digest = MessageDigest.getInstance("SHA-256").digest(der)
            val keyId =
                ((digest[0].toInt() and 0xFF) shl 24) or
                    ((digest[1].toInt() and 0xFF) shl 16) or
                    ((digest[2].toInt() and 0xFF) shl 8) or
                    (digest[3].toInt() and 0xFF)
            if (keyId == templateKeyId) {
                // The template's own demo release is the one legitimate exception, and it has to
                // say so out loud. `tools/bootstrap.sh` removes this flag from
                // .github/workflows/release.yml when forking, so a fork cannot inherit the
                // exemption by accident — it has to either rotate the key or re-add the flag
                // deliberately.
                if (providers.gradleProperty("allowTemplateRecipientKey").isPresent) {
                    logger.warn(
                        "[logkit] ⚠️ building with the TEMPLATE's throwaway recipient key " +
                            "(keyId=0x%08x) because -PallowTemplateRecipientKey is set. ".format(templateKeyId) +
                            "This is only correct for this repository's own demo app; every log it writes is " +
                            "decryptable by anyone holding this repository.",
                    )
                    return@doLast
                }
                throw GradleException(
                    ":logkit still uses the template's throwaway recipient key " +
                        "(keyId=0x%08x). ".format(templateKeyId) +
                        "Every log this app writes would be decryptable with " +
                        "logkit/android/keys/debug-private-key.pem, which is committed to this repository. " +
                        "Run tools/logkit-keygen.sh, paste the new public key into " +
                        "BuiltInRecipientKey.kt, and delete logkit/android/keys/debug-private-key.pem. " +
                        "See TEMPLATE.md fork checklist step 8.",
                )
            }
            logger.lifecycle("[logkit] recipient key rotated (keyId=0x%08x)".format(keyId))
        }
    }

// Only when asked for: `./gradlew :app:assembleRelease -PrequireRecipientKeyRotation`.
// Wired into assembleRelease (not into `check`) because that is the moment a fork would
// actually ship the key.
// `assembleRelease` is created by AGP during afterEvaluate, so `tasks.named` at
// configuration time would not find it. configureEach matches it whenever it appears.
tasks.configureEach {
    if (name == "assembleRelease" && providers.gradleProperty("requireRecipientKeyRotation").isPresent) {
        dependsOn(verifyRecipientKeyRotation)
    }
}
