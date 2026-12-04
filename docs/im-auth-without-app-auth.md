# App 无 Auth 时的 IM 身份与注册方案（v1）

> **状态：设计稿，未实现。** 前置：[`im-sdk-architecture.md`](im-sdk-architecture.md) 的 §5.3/§5.3.1/§7.6。
> 目标：**不要求用户登录/注册**，app 装完就能收发；同时服务端能识别“哪台设备、属于谁”，并支持远程撤销。
>
> v1 范围：**单用户、单设备、1:1、无群聊**。多设备/群聊/账号体系是后续阶段。

---

## 0. 一页结论

| # | 决定 | 理由 |
|---|---|---|
| A1 | **不引入用户登录 UI**；v1 用 **设备身份（DIK）+ 一次性 enrollment code** | 装完即可用；服务端仍能按 `deviceId` 识别/撤销；不需要账号/密码/短信。 |
| A2 | **Slack transport**：transport 凭证是 `xoxb-`；app 身份是 DIK，注册走 Slack 控制频道 | Slack 不提供“设备”概念；`xoxb-` 只证明“能发到频道”，DIK 才证明“是哪台设备”。 |
| A3 | **Firebase transport**：个人版无域名推荐 **控制台预建单一专属账号（Email/Password，零公网入口）**；有 Tunnel/公网时可选 `/v1/enroll` 签发 **Custom Token** | 两者都得到稳定 `uid` 且不用 Anonymous Auth；预建个人账号彻底消灭“无域名调不到 `/v1/enroll`”的死循环。 |
| A4 | **不用 Firebase Anonymous Auth** | 重装即换 uid；无法绑定历史；容易被刷；Custom Token 可控、可撤销、可审计。 |
| A5 | **单设备硬上限**：一个 `tenant/user` 只允许 1 台 active 设备 | v1 不做多设备；多注册直接拒绝，防止 code 泄露后被多开。 |
| A6 | **enrollment code 只授权“注册设备”，不授权读消息** | code 泄露的爆炸半径 = 多注册一台设备；服务端有上限 + 可撤销 + 审计。 |
| A7 | **以后可升级到账号体系**：`:core-auth` + `:auth-firebase` 登录后，把 device 绑定到 account | v1 的 `deviceId`/DIK 保留，不需要重新握手；enrollment code 退役。 |

**一句话流程**：

```
首次启动：生成 DIK + deviceId
  → 输入/内置 enrollment code
  → Slack transport：控制频道 device.register（DIK 自签 + code）
    Firebase transport：POST /v1/enroll（code）→ custom token → Firebase Auth
  → 服务端验 code + 签 device.registered / 签发 custom token
  → 绑定 (tenantId, userId, deviceId, dikPub, uid?)
  → 之后冷启动只做 DIK 签名的 session.request，不再需要 code
```

---

## 1. 为什么不直接“无身份”

“app 没有任何 auth”不等于“服务端不需要身份”。没有身份会有四个直接问题：

1. **无法撤销**：设备丢了/换手机，服务端不知道哪条连接/哪台设备该踢。
2. **无法限流**：所有请求看起来一样，只能按 IP，容易被刷。
3. **无法隔离数据**：Firebase Rules / 服务端存储都需要一个主体键（`uid`/`deviceId`）。
4. **无法审计**：出问题不知道是谁、哪台设备。

所以 v1 不做“用户登录”，但必须做“**设备身份**”。这是最小身份，不是账号体系。

---

## 2. 身份层级

```
tenantId            部署/工作区（个人版固定一个，如 "home"）
  └─ userId         v1 单用户（服务端生成 "owner" 或 ULID；不对用户展示）
       └─ deviceId  app 首次启动生成（ULID），一台设备一个
            ├─ DIK         P-256，私钥在 Keystore / Secure Enclave，不可导出
            ├─ uid         Firebase Auth uid（仅 Firebase transport；服务端 custom token 决定）
            └─ transport
                 ├─ Slack:    xoxb-（bot token，服务端/app 持有）
                 └─ Firebase: Firebase ID Token（1h 自动刷新）
```

| 标识 | 谁生成 | 作用 | 是否长期 |
|---|---|---|---|
| `tenantId` | 服务端配置 | 多租户隔离；个人版固定 | 是 |
| `userId` | 服务端 | v1 单用户；以后映射到 `:core-auth` 的 `AuthUser.uid` | 是 |
| `deviceId` | app | 设备身份、路由、撤销、审计 | 是（重装会变） |
| `DIK` | app（Keystore/SE） | 签 `device.register` / `session.request`；证明“同一台设备” | 是（90 天轮换） |
| `uid` | 服务端（Firebase custom token） | Firebase Rules 的隔离键；仅 Firebase transport | 是（可 revoke） |
| `xoxb-` | Slack app 安装 | Slack transport 的写权限（仅个人私有 B2，**严禁打进 release 包**） | 是（静态，personal/debug flavor 注入） |
| `DSK` | 握手派生 | 消息 CEK 包裹 | 否（每会话） |

> **关键**：`userId` 不是“登录账号”，只是服务端的归属键。v1 可以不暴露给用户，甚至固定为 `owner`。

### 2.1 用户和设备的关系（v1）

v1 没有账号体系，所以“用户”不是登录账号，而是**归属键**：

```
tenant（部署/工作区，个人版固定 "home"）
  └─ user（v1 = 固定 "owner" 或服务端生成的 ULID；不对用户展示）
       └─ device（一台设备 = 一次 app 安装；v1 只允许 1 台 active）
            └─ DIK（这台设备的 P-256 身份密钥）
```

| 关系 | 基数 | 说明 |
|---|---|---|
| tenant → user | 1:N（v1 实际 1:1） | 个人版只有一个 owner；以后多用户再加 |
| user → device | **1:1（v1 单设备）** | 新设备注册会踢掉旧设备；多设备是 Phase 4 |
| device → DIK | 1:1 | 重装 = 新 device + 新 DIK |
| device → Firebase uid | 1:1（仅 Firebase transport） | uid 由服务端 custom token 决定 |

**谁是“用户”？** v1 就是部署的所有者（你）。服务端不要求你登录；`userId = "owner"` 就够了。以后接账号体系时，`:core-auth` 的 `AuthUser.uid` 替换 `owner`，`deviceId`/DIK 不变，不需要重新握手。

**为什么以设备为单位？** 密钥、会话、撤销、限流都落在设备上；用户只是归属。这样“没有用户 Auth”也能工作，而且以后加账号时不用推翻。

**“单设备”到底限制了什么？**

- 同一个 `tenant/user` 同时只有 1 台设备能收消息；新设备注册时旧设备被 revoke。
- 不是说“只能装一次”：重装会生成新 `deviceId`，可以重新注册（踢掉旧的自己）。
- 多设备（手机 + 平板）是 Phase 4：那时把 `user → device` 改成 1:N，加设备列表/每设备 DSK fan-out；`IME1`/`to_did` 已经支持，不用改协议。

---

## 3. Enrollment code

### 3.1 生成与生命周期

- 服务端管理台/CLI 生成，8 位 Base32（去掉 `0/O/1/I`），如 `K7QF-2M9X`。
- 存 `enrollment_codes(code_hash, tenant_id, user_id, max_uses, used_count, expires_at, created_at, revoked_at)`。
- **TTL 10 分钟**；单次使用；最多 5 次失败尝试后锁定 15 分钟（按 IP + tenant）。
- v1 单用户：`max_uses = 1`；个人版可在 app 配置里内置一个长期 code（见 §3.4）。
- 审计：每次验证记 `(code_id, device_id, ip, ua, result, at)`。

### 3.2 为什么不用“预共享固定密钥”

- 固定密钥进 APK 可被提取；虽然只授权注册，但泄露后可以被无限注册。
- 一次性 code 的爆炸半径更小；配合单设备上限，泄露也只能注册一台（且可撤销）。
- 个人版如果嫌每次输入麻烦，可以内置一个 **长期 code**，但服务端必须：
  - 限制 `max_uses`（如 3 次，覆盖重装）；
  - 记录每次使用；
  - 允许管理台一键 revoke 所有设备并换新 code。

### 3.3 重装 / 换设备

- 重装：DIK 丢失 → 新 `deviceId` + 新 DIK → 需要新的 code（或内置长期 code 的下一次 use）。
- 换设备：旧设备需要先 revoke（或服务端允许“新设备注册时踢掉旧设备”，v1 推荐后者，避免用户卡死）。
- 服务端策略：`tenant/user` 已有 active 设备时，新 `device.register` 带 `replace_existing=true` → 撤销旧设备、删旧 DSK、清未投递队列，再注册新设备。

### 3.4 个人版的最简路径

- 服务端启动时打印一个 **bootstrap code**，或写在 `config.yaml`。
- app 首次启动：如果 BuildConfig 里有 `IM_ENROLLMENT_CODE`，自动用它注册；否则弹一个输入框。
- 注册成功后把 `deviceId` + DIK 存 Keystore/本地；后续不再需要 code。
- 服务端单设备上限保证：即使 code 泄露，也只能覆盖同一台逻辑设备。

---

### 3.5 一次性输入 vs 内置限次 code：有什么影响

| | **一次性输入** | **BuildConfig 内置限次 code** |
|---|---|---|
| 首次体验 | 装完要输一次 | 零输入，装完即用 |
| 安全 | code 不在 APK，泄露面小 | code 可被反编译提取；靠 `max_uses` + 单设备上限 + 可 revoke 兜底 |
| 重装/换设备 | 需要新 code（管理台/CLI 生成） | 内置 code 的剩余次数；用完要换 APK 或管理台重发 |
| 运营 | 每次安装要人工生成 code | 基本免运维 |
| 适用 | **对外分发**、多用户 | **个人/内部**、单用户 |

**推荐（按你的“个人产品”定位）**：BuildConfig 内置一个 `max_uses = 1~3` 的 code；服务端开 `replace_existing = true`，新装/重装直接踢掉旧设备。以后要分发给别人，再换成“输入一次性 code”，协议不用改。

**对 crypto/协议没有任何影响**：code 只用于 `device.register`/`/v1/enroll` 这一次；之后都是 DIK 签名 + DSK 握手。code 的形态（输入 vs 内置）不影响 `IME1`/`AAD`。

---

## 4. Slack transport 的注册流程

### 4.1 前提

- 个人私有 Slack workspace + internal Slack app，`xoxb-` 可写专用频道/控制频道（见主文档 §7.3.1）。
- 服务端用 Socket Mode（`xapp-`）或轮询读控制频道。
- 控制频道 `#im-control` 与消息频道分开。

### 4.2 首次注册

```
App                                           Slack                          Server
 | 1. 生成 DIK + deviceId                       |                              |
 | 2. 输入/内置 enrollment code                 |                              |
 | 3. chat.postMessage(control, text=json) ---->|                              |
 |    {type:"im.control.v1", op:"device.register",                              |
 |     deviceId, body:{dikPub, platform, appVersion, enrollmentCode},           |
 |     nonce, ts, sig=Sign_DIK(...)}            |                              |
 |                                              |<-- 轮询/Socket Mode 读到 -----|
 |                                              |   验 code（Redis GETDEL）     |
 |                                              |   验 DIK 自签                 |
 |                                              |   检查单设备上限              |
 |                                              |   写 devices                  |
 |                                              |--- device.registered ------->|
 |<-- 轮询控制频道 -----------------------------|   （SIK 签，含 deviceId/tenantId）|
 | 4. 存 deviceId；不再需要 code                |                              |
```

### 4.3 后续冷启动

```
App:
  -> session.request {deviceId, clientEphPub, nonce, ts, sig=Sign_DIK(...)}
  <- session.response {sessionId, dskId, serverEphPub, serverNonce, serverSignature}
  -> 派生 DSK_c2s / DSK_s2c
```

- **不再带 enrollment code**；DIK 就是设备身份。
- 服务端按 `(deviceId, dikPub)` 查设备；签名对不上 → 拒绝。
- 设备被 revoke → 回 `device.revoked`（SIK 签）；app 清 DSK/LSK/ImStore，要求重新注册。

### 4.4 失败与重试

| 失败 | 处理 |
|---|---|
| code 错误/过期 | 控制频道回 `enroll.invalid`；app 提示重新输入 |
| 已有 active 设备 | 若 `replace_existing=true` → 踢旧设备；否则回 `enroll.conflict` |
| Slack 429 | app 退避重试；控制频道串行 |
| 服务端未读/宕机 | code 在 TTL 内可重试；超过 TTL 重新生成 |
| DIK 签名不对 | 拒绝，app 重新生成 DIK（视为新设备） |

---

## 5. Firebase transport 的注册流程

### 5.1 前提

- Firebase 项目（Spark 免费层即可：Auth + RTDB/Firestore，不需要 Cloud Functions）。
- 服务端有 Firebase Admin SDK Service Account（只在服务端 KMS/Secret Manager）。
- app 集成 Firebase Auth SDK（Android/iOS）；**没有用户登录 UI**，只用 custom token / 匿名（不推荐匿名）。

### 5.2 首次注册（两条无死循环路径，按有无公网入口二选一）

#### 路径 A（个人版无公网域名最简推荐 ⭐：零 Worker、零 `/v1/enroll`、零公网入口）

如果服务端在内网且**没有任何公网 HTTPS 入口**：

```
1. 在 Firebase 控制台开启 Email/Password Auth，手动建 1 个个人专属账号（固定 uid）。
2. App 首次启动用 signInWithEmailAndPassword 拿到固定 uid + 长期 Refresh Token（SDK 自动 1h 刷新 ID Token）。
3. App 直接写 RTDB /handshake_req/{uid}/{nonce} {op:"device.register", deviceId, dikPub, enrollmentCode, sig=Sign_DIK(...)}。
4. 服务端 Admin SDK 纯出站监听 /handshake_req → 验 code + DIK 自签 + 单设备上限 → 写 /handshake_res/{uid}/{nonce}（SIK 签）。
5. 随后走 session.request / session.response 派生 DSK_c2s / DSK_s2c。
```

- **彻底打破“Worker 调不到内网 BE”死循环**，不需要任何公网 HTTPS 入口，Security Rules 依然严格按 `auth.uid === $uid` 锁死。

#### 路径 B（需要 Custom Token 且不建账号：必须配 Cloudflare Tunnel 暴露 `/v1/enroll`）

```
App                                           Server (via Tunnel)            Firebase
 | 1. 生成 DIK + deviceId                       |                              |
 | 2. 输入/内置 enrollment code                 |                              |
 | 3. POST /v1/enroll ------------------------->|                              |
 |    {deviceId, dikPub, enrollmentCode,       |  验 code（Redis GETDEL）      |
 |     platform, appVersion, sig=Sign_DIK(...)}|  验 DIK 自签                  |
 |                                              |  创建/复用 userId             |
 |                                              |  Admin SDK createCustomToken |
 |<-- {customToken, uid, expiresAt} -----------|  （uid = ULID 映射）           |
 | 4. FirebaseAuth.signInWithCustomToken ------>|----------------------------->|
 |<-- ID Token（1h 自动刷新）-------------------|<-----------------------------|
 | 5. write /handshake_req/{uid}/{nonce}        |                              |
 |    {op:"device.register", ...}               |                              |
 |                                              |<-- Admin SDK 监听 ------------|
 |                                              |   绑定 (uid, deviceId, dikPub)|
 |                                              |--- /handshake_res ----------->|
 |<-- 读 /handshake_res/{uid}/{nonce} ----------|                              |
 | 6. session.request/response → DSK_c2s/s2c    |                              |
```

- **custom token TTL 5 分钟**、一次性；服务端只在验 code 后签发。
- **uid 格式**：建议用服务端生成的 ULID 映射（避免特殊字符）；注意 `conversationId` 固定为 `fb:<userId>:main`，不要把会随重装变化的 `deviceId` 塞进 `conversationId`。
- app 之后由 Firebase SDK 持久化 refresh token；冷启动直接 `currentUser.getIdToken()`，不再需要 code。
- 如果 Firebase Auth 状态丢失（清数据/重装）：重新 enrollment（新 deviceId + 新 code），服务端踢旧设备。

### 5.3 Bootstrap 没有公网入口怎么选

| 方案 | 需要公网入口？ | 成本 | 适用 |
|---|---|---|---|
| **路径 A：Firebase 控制台预建个人专属账号（Email/Password）** | **不需要（0 入口）** | 免费 | **个人单设备无域名首选**；无需 `/v1/enroll`，DIK 注册直接走 RTDB `/handshake_req` |
| **路径 B1：Cloudflare Tunnel（`cloudflared`）暴露内网 BE 的 `/v1/enroll`** | Tunnel 出站打通 | 免费 | 需要 Custom Token 时唯一可行的无自有域名方案（Service Account 仍只在内网 BE） |
| **路径 B2：Slack 控制频道 bootstrap** | **不需要** | 免费 | 已有 Slack workspace 时可借道一次换 custom token |

> ⚠️ **严禁两种错误做法**：① 不要把 Firebase Admin Service Account 放进 Cloudflare Worker 或客户端；② 不要在没有 Cloudflare Tunnel 打通内网的情况下企图让 Cloudflare Worker 回调内网 BE（物理不可达死循环）。

### 5.4 不用 Anonymous Auth 的原因

- Anonymous uid 在卸载/清数据/换设备后丢失，无法恢复历史。
- 服务端无法区分“同一个人重装”与“新用户”；单设备上限也管不住。
- 容易被脚本刷 uid；Rules 只能按 uid 隔离，不能防多开/滥用。
- Custom Token 的 uid 由服务端决定，稳定、可撤销、可审计；且不需要用户 UI。

---

## 6. 注册后的凭证与轮换

| 凭证 | 生命周期 | 轮换 | 撤销 |
|---|---|---|---|
| `enrollment code` | 10 min / 单次（个人版可长期但限次） | 管理台重新生成 | `revoked_at` |
| `DIK` | 90 天 | 旧 DIK 签新 DIK（双签 proof-of-possession） | 删设备时删公钥 |
| `DSK_c2s` / `DSK_s2c` | 每会话 / 24h / 2^20 条 | 重新 `session.request` | 删 session |
| `Firebase ID Token` | 1h | Firebase SDK 自动刷新 | `revokeRefreshTokens(uid)` |
| `Firebase custom token` | 5 min / 一次性 | 重新 `/v1/enroll` | 服务端不存 |
| `xoxb-`（Slack B2） | 静态（仅个人私有自用） | 90 天重装/换 token；仅从 `.gitignore` 的 `local.properties` 注入 debug/personal flavor | 服务端 vault 删除 + app 版本下线（release 构建硬闸禁止非空 `xoxb-`） |
| `deviceToken`（relay 以后） | 1h | 刷新 | `DELETE /devices/{id}` |

**撤销顺序（必须严格）**：

```
1. 服务端标记 device revoked（DB 事务）
2. 删 device_sessions（DSK）；删未投递 s2c / Slack 控制消息
3. Firebase: revokeRefreshTokens(uid)；Slack: 忽略该 deviceId
4. 客户端收到 device.revoked → 取消在途协程 → 清内存 DSK → 销毁 LSK → 清 ImStore
5. 审计记录
```

---

## 7. 安全边界

| 威胁 | 缓解 | 残余 |
|---|---|---|
| enrollment code 泄露 | 8 位 + TTL + 单次 + 失败锁定 + 单设备上限 + 审计 | 攻击者可在 TTL 内抢注一台设备；可 revoke |
| code 暴力破解 | 8 位 ≈ 40 bit + 5 次锁定 + IP/tenant 限速 | 分布式慢速爆破；v1 单用户风险低 |
| DIK 私钥被提取 | Keystore/SE 不可导出；root/越狱检测 | 已解锁设备 hook |
| custom token 被截获 | 5 min TTL + 一次性 + HTTPS | Worker/网关被攻破 |
| Firebase ID Token 被盗 | 1h TTL + Rules 按 uid 隔离 + 服务端限流 | 攻击者可读该 uid 的密文、可发消息；不能解密 |
| Slack `xoxb-` 泄露 | 仅个人私有 workspace；release 构建硬闸禁止打包；90 天轮换 | 可读写该 bot 所在频道；密文仍不可解 |
| 设备数超限 | 单设备硬上限；新注册踢旧设备 | 用户被踢下线（可接受） |

**不要**：

- 不要把 enrollment code 写进日志/telemetry。
- 不要把 Firebase Service Account 放进 app/Worker/仓库。
- 不要在 app 里持久化 DSK。
- 不要用 Anonymous Auth 代替 custom token。
- 不要允许“无 code 注册”（否则任何人可注册）。

---

## 8. 与 `:core-auth` 的关系（以后升级）

v1 **不依赖** `:core-auth`。`:core-im` 只认：

```kotlin
interface ImDeviceKeyStore { suspend fun publicKey(): ByteArray; suspend fun sign(data: ByteArray): ByteArray }
interface ImEnrollmentProvider { suspend fun enrollmentCode(): String? }   // 首次注册用；之后 null
interface ImTokenProvider { suspend fun token(): String? }                // Firebase ID Token / deviceToken
```

以后接入账号：

1. 宿主加 `:core-auth` + `:auth-firebase`，用户登录拿到 `AuthUser.uid`。
2. 服务端把当前 `deviceId` 绑定到 `userId`（`devices.user_id = authUser.uid`）。
3. enrollment code 退役；新设备注册走“已登录账号 + DIK”。
4. 已注册设备的 `deviceId`/DIK 不变，不需要重新握手；只需把 `userId` 从 `owner` 改成真实 uid。
5. 数据迁移：`tenant/user/device` 映射更新；消息归属不变。

> 换句话说：v1 的“设备身份”是账号体系的**子集**，升级时不需要推倒重来。

---

## 9. 测试清单

- code 正确/错误/过期/重用/超过 5 次锁定。
- 单设备上限：第二次注册 → `enroll.conflict`；`replace_existing=true` → 旧设备被踢。
- DIK 自签失败 → `enroll.invalid`。
- custom token 签发/登录/过期/撤销。
- Firebase Auth 丢失（清数据）→ 重新 enrollment。
- Slack 控制频道：重复 `device.register` 幂等；服务端宕机后重试；429 退避。
- 撤销：旧设备再连 → `device.revoked`；本地 DSK/LSK/ImStore 清空。
- 审计：每次 enrollment/revoke 有记录。

---

## 10. 需要你确认

1. **个人版是否接受“首次输入一次 code”**？如果不想输入，可以在 BuildConfig 内置一个限次 code（§3.4）。
2. **Firebase transport 的 `/v1/enroll` 放哪**：Cloudflare Worker、Slack 控制频道 bootstrap、还是自建网关 + 隧道？
3. **Firebase Auth 的 uid 格式**：`tenant:user:device` 还是 ULID 映射？（Firebase uid 对特殊字符有限制，建议 ULID。）
4. **单设备上限**：确认一个用户只允许 1 台 active 设备？如果是，认证会简单很多。
5. **以后是否要升级到账号体系**：如果要，v1 的 `userId` 先固定 `owner`，升级时再映射。
