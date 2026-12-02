package buildlogic

import com.android.build.api.dsl.ApplicationExtension
import org.gradle.api.GradleException
import org.gradle.api.Project
import java.util.Properties

/**
 * 三级读取优先级：CI 环境变量 > keystore.properties > 都没有。
 *
 * 【设计红线】没有签名文件时【必须】静默降级到 debug 签名，否则任何人 fork 下来
 * 第一次 `assembleRelease` 就编译不过——这是模板类项目最常见的"开箱即挂"。
 *
 * 【但发布流水线必须能要求真签名】`-PrequireReleaseSigning`（或
 * `REQUIRE_RELEASE_SIGNING=true`）把上面的降级变成硬失败。这两条不矛盾：
 * 本地/fork 是"能编就行"，发版是"编出来的必须能装到老版本上"。少了这个开关，
 * 一次路径写错（曾经就是 `store.file=../release.keystore`）会让每个 tag 都用
 * runner 上新生成的 debug key 签名，用户永远装不上下一个版本，而流水线全绿。
 *
 * 用 keystore.properties 而不是 local.properties：后者由 Android Studio 托管
 * sdk.dir，混进密钥容易被误提交/覆盖。
 */
internal fun Project.configureSigning(extension: ApplicationExtension) {
    val props =
        Properties().apply {
            val f = rootProject.file("keystore.properties")
            if (f.exists()) f.inputStream().use(::load)
        }

    fun read(
        propKey: String,
        envKey: String,
    ): String? =
        props.getProperty(propKey)?.takeIf(String::isNotBlank)
            ?: System.getenv(envKey)?.takeIf(String::isNotBlank)

    val storePath = read("store.file", "STORE_FILE")
    val storePassword = read("store.password", "STORE_PASSWORD")
    val keyAlias = read("key.alias", "KEY_ALIAS")
    val keyPassword = read("key.password", "KEY_PASSWORD")
    val storeFile = storePath?.let { rootProject.file(it) }

    val requireReleaseSigning =
        providers.gradleProperty("requireReleaseSigning").isPresent ||
            System.getenv("REQUIRE_RELEASE_SIGNING").orEmpty().equals("true", ignoreCase = true)

    val signingReady =
        storeFile != null && storeFile.exists() && storePassword != null &&
            keyAlias != null && keyPassword != null

    if (signingReady) {
        extension.signingConfigs.create("release") {
            this.storeFile = storeFile
            this.storePassword = storePassword
            this.keyAlias = keyAlias
            this.keyPassword = keyPassword
        }
        logger.lifecycle("[signing] release keystore: ${storeFile.name}")
    } else if (requireReleaseSigning) {
        // Say exactly which input is missing — the whole point is that this used to
        // surface as a warning followed by a debug-signed "release" build.
        val missing =
            buildList {
                if (storePath ==
                    null
                ) {
                    add("store.file")
                } else if (!storeFile!!.exists()) {
                    add("store.file (${storeFile.path} does not exist)")
                }
                if (storePassword == null) add("store.password")
                if (keyAlias == null) add("key.alias")
                if (keyPassword == null) add("key.password")
            }
        throw GradleException(
            "[signing] requireReleaseSigning is set but release signing is not configured; " +
                "missing or unusable: ${missing.joinToString()}. Refusing to ship a debug-signed release.",
        )
    } else {
        logger.warn(
            "[signing] no release keystore found -> release/staging will be signed with " +
                "the DEBUG key. Provide keystore.properties (store.file/store.password/" +
                "key.alias/key.password) or env STORE_FILE/STORE_PASSWORD/KEY_ALIAS/KEY_PASSWORD.",
        )
    }
}
