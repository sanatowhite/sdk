# Demo 签名身份（`demo-release.keystore`）

这个目录里的 keystore 是**故意提交进仓库**的，不是泄露。

## 它是干什么的

Android 要求「同一个包名的更新包必须用同一把私钥签名」，否则系统拒绝安装
（`INSTALL_FAILED_UPDATE_INCOMPATIBLE`）。而 CI runner 每次都是新机器，`~/.android/debug.keystore`
每次重新生成 —— 所以"让 CI 用 debug key 签 release 包"等于每个版本换一把钥匙，用户永远装不上下一个。

提交这把 key 之后，任何一次 `git clone` 都能直接：

```bash
./gradlew :app:assembleRelease       # 读仓库根的 keystore.properties → 用这把 key 签
```

产出一个**可安装、可互相覆盖升级**的 release APK，不需要配任何 secret。CI 的
`release.yml` 也优先用仓库里这份（见该 workflow 的 "Provide signing material" 步骤），
只有它被删掉之后才会去读 `RELEASE_KEYSTORE_BASE64` 等四个 secret。

## 它**不是**什么

- 不是能保护什么的东西。口令写在 `keystore.properties` 里，keystore 本身在仓库里，
  所以**任何能读这个仓库的人都能签出可以更新这个 app 的包**。它只解决"签名一致性"这一件事，
  不解决"谁能发版"。
- 不适合任何真实的、要上架或要分发给用户的应用。

## fork 的时候必须删掉

`tools/bootstrap.sh` 会主动 `git rm` 掉这个目录和仓库根的 `keystore.properties`，
并在结束时提示你去生成自己的。**不要保留它**：否则你的 app 和本模板的 demo app 共用签名身份，
任何拿到本模板仓库的人都能签出一个能覆盖安装你 APK 的包。

删掉之后要发版，二选一：

1. 本地：生成自己的 keystore，在仓库根写 `keystore.properties`（四个字段：
   `store.file` / `store.password` / `key.alias` / `key.password`），`store.file` 用绝对路径。
2. CI：把那四个值配成仓库 secret（`RELEASE_KEYSTORE_BASE64` 是 keystore 的 base64），
   workflow 会在没有 `keystore.properties` 时使用它们。

## 关键事实

- 别名 `demo`，RSA 4096，口令 `demo-release-password`（与 `keystore.properties` 一致）。
- SHA-256 指纹 `1336a6e3d8b86d912c7611de3675e02072105ad732968ccc70801e87b5e1ff26`
  —— 换了 key 这个值会变，`apksigner verify --print-certs` 能核对。
- Google 登录（Firebase）需要登记 keystore 的 SHA-1/SHA-256；demo 项目里登记的正是这一份。
