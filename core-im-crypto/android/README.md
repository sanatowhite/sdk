# :core-im-crypto

## 这是什么 / 不是什么

IM 的**加密带**：`IME1` 信封容器（AES-256-GCM 正文 + 双向 `DSK` 包裹 `CEK`）、HKDF-SHA256、P-256 签名/验签/ECDH、握手 transcript 规范化、`ImDeviceKeyStore` 接缝。

发布坐标 `com.github.sanatowhite.sdk:core-im-crypto:<version>`。**零内部依赖、零三方运行时依赖**——只用 JDK 的
`javax.crypto` / `java.security`。`dependencies {}` 是空的，测试才用 JUnit4 + org.json。

**不是**：

- **不是 E2EE。** 服务端仍然解密（L2 网关模型，见 `docs/im-sdk-architecture.md` §5.1）。产品文案不能写"端到端加密"。
- **不是密钥存储。** 私钥只在宿主的 `ImDeviceKeyStore` 实现里（Android Keystore / iOS Secure Enclave）；
  本模块只定义接缝，`InMemoryImDeviceKeyStore` 只用于测试和 demo。
- **不手写密码学原语。** HKDF 是 RFC 5869 的 30 行实现（`:logkit` 同款理由：零依赖 + 已被 fixtures 锁死），
  AES-GCM / ECDSA / ECDH 全部走 JCA。**绝不要**在这里加 ratchet / MLS。

## 独立引入

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-im-crypto:1.0.0")
}
```

不引任何 AndroidX / coroutines / 三方 SDK，可以直接进纯 JVM 网关（`:im-protocol` 的复用路径见
`docs/im-sdk-architecture.md` §6.0）。**不需要** `core-common`。

## 一行用法

```kotlin
val codec = Ime1Codec()
val routing = Ime1Routing.Builder(
    conversationId = "slack:T024BE91L:C024BE92M",
    clientMessageId = "cli_01J...",
    senderUserId = "owner",
    clientSentAtMillis = System.currentTimeMillis(),
).setSenderDeviceId("dev_01J...").build()

val sealed = codec.seal(
    plaintext = "hello".toByteArray(),
    routing = routing,
    dsk = session.keys.c2s,          // 32B，仅内存
    direction = Ime1Direction.C2S,
    sessionId = session.sessionId,
    dskId = session.dskId,
    targetDeviceId = "dev_01J...",
)

val plaintext = codec.open(sealed, routing, session.keys.s2c, Ime1Direction.S2C, session.sessionId, "dev_01J...")
```

`sealed` 就是外层 JSON 里的 `sealed` 字段（base64 后）。`headerLength` 是读方跳转依据，**不要**按结构体大小推算。

## `IME1` 布局（normative，与 §5.4 逐字对齐）

```
off  len  field
  0    4  magic "IME1"
  4    1  formatVersion = 1
  5    1  contentCipher = 1 (AES-256-GCM)
  6    1  keyWrapCipher = 1 (AES-256-GCM)
  7    1  kdf = 1 (HKDF-SHA256)
  8    2  headerLength (v1 = 94；读方强校验 94 <= headerLength <= 4096)
 10    1  contentType (1 text, 2 markdown, 3 media-manifest, 4 file-manifest,
                      5 card-json, 6 receipt, 7 system)
 11    1  flags (bit0 压缩=v1 拒绝, bit1 附件, bit2 编辑, bit3 origin)
 12    4  dskId
 16    1  nonceLength = 12
 17    1  wrappedKeyLength = 60
 18    4  payloadLength
 22   12  contentNonce
 34   60  wrappedKey = nonce_wrap(12) || enc(CEK)(32) || tag(16)
 94    N  ciphertext
 94+N 16  contentTag
```

算法 id 不在白名单 → `ImCryptoError.UnsupportedAlgorithm`，**绝不回落**。`headerLength < 22+nonce+wrappedKey`
是 v0.1 的越界缺陷（62 下界），现在一律 `HeaderCorrupted`。

## `AAD` / `AAD_wrap` / transcript 的字节规则

全部用 `Ime1Lp`（大端、长度前缀）拼，**不用 JSON**（键顺序/空白/数字格式/Unicode 归一化都会让两端算出不同字节）。

```
lp(String)    = u32_be(utf8ByteLength) || utf8
lp(ByteArray) = u32_be(size)           || bytes
```

- 正文 AAD：`"IME1-AAD\0"` + 算法头 + 路由字段（见 §5.5）。
- `AAD_wrap`：`"IME1-WRAP\0"` + 算法头 + `dskId` + `direction` + `targetDeviceId` + `sessionId` + `conversationId` + `clientMessageId`。
- 握手 transcript（服务端签名覆盖的字节，**协议 V2：首个字段是 `hostId`**）：
  `"IM-SESSION-V2-SERVER\0"` + `hostId` + `sessionId` + `u32(dskId)` + `deviceId` + `serverKeyId`
  + `keyAgreement` + `clientEphPub` + `serverEphPub` + `wrappedMasterSecret` + `clientNonce`
  + `serverNonce` + `u64(serverTimestamp)` + `u64(expiresAt)`。
  **字符串字段用 UTF-8，`sha256(body)` 用原始字节；`clientEphPub`/`clientNonce`/`serverEphPub`/
  `wrappedMasterSecret`/`serverNonce` 是「线上 Base64 字符串本身」，不要解码再编码。**
- 设备握手请求（`session.request`，DIK 签）：
  `"IM-SESSION-V2\0"` + `hostId` + `deviceId` + `keyAgreement` + `clientEphPub` + `clientNonce`
  + `serverKeyId` + `u64(clientTimestamp)`。
- 非会话请求 / 响应（relay transport，DIK/SIK 签）：
  `"IM-REQ-V2\0"` + `hostId` + `deviceId` + `method` + `path` + `sha256(body)` + `u64(ts)` + `u64(seq)` + `nonce`；
  `"IM-RESP-V2\0"` + `hostId` + `deviceId` + `nonce` + `method` + `path` + `u32(status)` + `sha256(body)`。
- `hostId = upper-hex(SHA-256(SIK SPKI DER)[:8])`，由客户端从**pin 住的 SIK 公钥**算出，不是单独配置项。
  `enroll` / `device.registered` 仍是 V1（发生在 host-bound 会话之前）。

服务端（任何语言）必须复现这些前缀与字段顺序。改任何一处都要重新生成 fixtures 并同步 iOS / 服务端测试。

## 密钥层级与派生

```
Z        = ECDH(clientEphPriv, serverEphPub)        # 或 RSA-OAEP 解出的 32B
salt     = SHA-256(transcript)
DSK_c2s  = HKDF(ikm = Z, salt, info = "im/dsk/c2s/v1" || lp(deviceId) || lp(sessionId) || u32(dskId), L = 32)
DSK_s2c  = HKDF(..., info = "im/dsk/s2c/v1" ...)
```

- **双方向独立密钥**是硬要求：共用一把会让 c2s/s2c 的 GCM nonce 碰撞并允许反射攻击（v0.1 缺陷 S1）。
- `DSK` **只在内存**；进程重启必重握手。本地离线缓存用 `LSK`（Keystore/Keychain），**绝不能**用 `DSK`（否则冷启动永远解不开，缺陷 S7）。
- nonce 组成：`4B 随机 salt` + `8B 内存单调计数器`；DSK 每次握手新生成，所以不需要持久化计数器。

## AI 接入指南（可直接执行）

```bash
# 单元测试（fixtures + HKDF + 篡改/截断/未知算法）
./gradlew :core-im-crypto:test

# 公开 API 快照（只增不减）
./gradlew :core-im-crypto:apiCheck

# 重新生成 golden vectors（**只在 spec 变更时**，然后 review diff 并同步 iOS/服务端）
IM_REGENERATE_FIXTURES=true ./gradlew :core-im-crypto:testDebugUnitTest \
    --tests '*Ime1FixtureGeneratorTest*'
```

验收：上面四条命令退出码 0；`git status` 里 `core-im-crypto/fixtures/*.json` 只有在**故意**改格式时才变。

**不要做**：

1. 不要把 `SecretKey` / `Cipher` / `GCMParameterSpec` / `KeyStore` 放进任何公开签名——本模块的公开 API 只有
   `ByteArray` 与自有类型（`javap` 快照看得见）。
2. 不要给本模块加依赖。要加就先改 `docs/im-sdk-architecture.md` §10.3 并按 §10.4 走评审。
3. 不要在 `public inline` 函数里 `throw` 本模块的异常类型——那会把类型写进消费方字节码（ADR 0009）。
4. 不要"顺手"把 `Ime1Codec` 的随机源换成可预测实现。测试用 `randomBytes` 参数注入，生产永远 `SecureRandom`。

## 公开 API

| 类型 | 用途 |
|---|---|
| `Ime1Codec` | `seal` / `open` / `parseHeader` |
| `Ime1Header` | 固定头 + 解析（含算法白名单、长度校验） |
| `Ime1Routing` | 参与 AAD 的路由字段（Builder） |
| `Ime1ContentType` | 内容类型 id ↔ wire 名 |
| `Ime1Direction` | `C2S` / `S2C`（决定用哪把 DSK） |
| `Ime1Lp` | 长度前缀编码（normative） |
| `Hkdf` | RFC 5869 HKDF-SHA256 |
| `Ime1Transcript` | 三种签名 transcript 的构造 |
| `Ime1KeySchedule` | `DSK_c2s` / `DSK_s2c` 派生 |
| `Ime1Signature` | P-256 ECDSA 验签 |
| `ImDeviceKeyStore` | 设备密钥接缝（`publicKey` / `sign` / `keyAgreement` / `unwrapRsa` / `rsaWrapPublicKey`） |
| `InMemoryImDeviceKeyStore` | 软件实现，**仅测试/demo** |
| `ImCryptoError` | 失败层级（不含密钥/明文信息） |

## 已知限制 / 不要做的事

- **没有 `IMA1` 附件分块帧**：v1 只做文本（§0.3）。附件是 Phase 3，帧格式已在 §5.7 冻结但未实现。
- **`InMemoryImDeviceKeyStore` 不是安全边界**：私钥在堆上，可被调试器导出。
- **不校验 Root Signed Keyset**：v1 用宿主预置的 SIK 公钥（`ImServerTrust`），轮换是 Phase 3。
- **HKDF 是手写的**：只用 fixtures 保证正确性，没有形式化验证。改它 = 改协议。
