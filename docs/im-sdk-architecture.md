# IM SDK 整体方案（设计稿 v0.2）

> **状态：设计稿 v0.2（已完成安全与流程二次 Review 修复 + 新增 Firebase RTDB/Firestore 无域名中转方案，未实现）。**
> 本文是给下一次实现会话 / 后端同事 / 安全评审用的完整方案，不是已采纳的 ADR。
> 里面每一个"决定"都标了理由和代价；本次 Review 发现并修复的 14 处安全/流程问题集中在 §0.2；需要拍板的地方集中在 §14。
>
> 相关既有裁决：[ADR 0008](adr/0008-sdk-publishing-architecture.md)（模块发布）、
> [ADR 0009](adr/0009-api-vs-implementation-judgment-rule.md)（`api`/`implementation`）、
> [ADR 0011](adr/0011-vendor-backed-backend-modules.md)（vendor-backed 模块）、
> [ADR 0012](adr/0012-firebase-auth-and-websocket.md)（WebSocket 与认证边界）、
> [ADR 0013](adr/0013-downloadkit-depends-on-core-net.md)（唯一的 `*kit → :core-net` 例外）、
> [ADR 0014](adr/0014-request-signing-and-device-enrollment.md)（设备注册与请求签名，设计稿）、
> [ADR 0017](adr/0017-ios-scaffold-mirroring-the-android-module-graph.md)（iOS 镜像）、
> [ADR 0018](adr/0018-security-review-gates.md)（安全门禁与"只增不减"的教训）。
>
> **配套文档（v1 必读）**：
> [`im-auth-without-app-auth.md`](im-auth-without-app-auth.md)（App 无 Auth 时的设备身份、enrollment code、Firebase custom token）；
> [`im-server-interaction.md`](im-server-interaction.md)（Slack/Firebase 双 transport 的服务端交互契约、状态机、错误映射、零付费部署）。

---

## 0. 一页结论

| # | 决定 | 一句话理由 |
|---|---|---|
| D1 | **通道适配器放服务端；传输适配器可以放端上** | Slack 作为"外部 IM 平台"时，bot token 不能进 APK；Slack 只作为"承载管道"时，端上只需要 write-only webhook 或用户级 OAuth，且内容已是密文。**transport 和 channel 是两件事**。 |
| D2 | **端上只保留"通道描述 + 能力矩阵"** | UI 需要知道某个通道能不能编辑/撤回/带附件，但不需要知道 Slack 的 `ts` 长什么样。 |
| D3 | **加密是"服务端作为端点的信封加密"** | Slack 作为 transport 时它只能看到密文；但服务端仍会解密处理。**不是 server-blind E2EE**（服务端也读不到）。产品文案不能写"端到端加密"。 |
| D4 | **两层 + 一条加密带**：`:core-im`（契约/引擎）、`:core-im-crypto`（信封与密码学）、`:im-transport-*`（承载实现：Firebase / Slack / Relay） | 对应你说的"接口架构层 / 承载实现层"，加密单独成层才能独立审计和跨端锁格式。 |
| D5 | **消息用"一次 CEK + 双层信封 + 下发时实时包裹"**，不预存 `device_envelopes.wrapped_key` | 服务端用 KMS 管的本地轮换 KEK 包每条 CEK（不打爆 KMS QPS）；下发/拉取历史时用设备当前活跃 `DSK_s2c` 实时包 32B CEK（<1μs），消除旧 `dskId` 离线解不开的 Bug。 |
| D6 | **加密容器用二进制 `IME1`，附件分块用轻量 `IMA1`，不用 JSON 做 AAD** | JSON 规范化是无穷无尽的坑；长度前缀二进制 + 跨端 golden vectors 才能字节级锁死；附件独立帧避免硬套 `IME1` 94B 头。 |
| D7 | **设备身份复用 ADR 0014 的注册结果** | 不再造第二套设备密钥/注册流程；`:core-im-crypto` 只定义 `ImDeviceKeyStore` 接缝，等 `:core-security` 落地后直接接上。 |
| D8 | **客户端通过 `ImTransport` 连一个承载**：无域名可选 **Firebase（RTDB/Firestore，个人与生产皆可）** 或 **Slack（仅个人私有 Workspace）**；有域名换 Relay | 换承载不改上层 `:core-im` / crypto / UI；多备一条不依赖 Slack ToS/限流的无域名生产信道。 |
| D13 | **无公网域名双路径**：① **Firebase RTDB/Firestore（推荐，零全局密钥进 APK）**；② **Slack B2（仅个人私有 Workspace 自用，`xoxb-` 禁止对外分发）** | 个人使用两条都能跑；一旦要对外发版给普通用户，严禁把 `xoxb-` 放进 APK，必须走 Firebase 或 Relay。 |
| D14 | **密钥自动轮换与域分离**：`DSK` 拆双向 `DSK_c2s`/`DSK_s2c`（每会话/24h/2^20 条），本地离线落盘用独立 Keystore `LSK`，SIK 走 Root 签名 Keyset | 彻底杜绝 AES-GCM nonce 碰撞、反射攻击、MITM 替换 SIK，以及冷启动后内存 DSK 丢失导致本地缓存解不开的问题。 |
| D15 | **Slack 服务端入站双实现，默认 Socket Mode**：`SlackSocketModeIngress`（默认，纯出站 WSS，先落盘再 3s ack）+ `SlackPollingIngress`（补洞与回退兜底） | 2025 年起 Slack 对非 Marketplace 新建个人 App 收紧 `conversations.history` 限流（可低至 1 req/min）；Socket Mode 纯出站、免域名且不受该限流制约。**两者输出同一个 `SlackEnvelope`，上层不改。** |
| D16 | **无公网 HTTPS 时的异步控制通道**：Firebase 走 `/handshake_req/{uid}/{nonce}`；Slack transport 走专用控制频道（明文签名 JSON，含 `sync.pull` 历史补洞） | 没有公网入口时，app 连不到 `POST /v1/sessions` 与 `GET /v1/sync`；控制消息只含公钥/nonce/签名/同步请求，不含正文，中转层可见也无害。 |
| D17 | **v1 Slack transport 范围：1:1 + 单设备 + 顶层消息**（Firebase transport 天然支持多设备与实时推送） | Slack 下多设备需要 CK 或每设备一条消息、线程需 `conversations.replies`；留到 Phase 3。 |
| D18 | **Socket Mode 只加速服务端入站；app 下行无轮询需 Firebase 长连接或 FCM/APNs** | app 不能持 `xapp-`；要"app 不轮询"直接选 Firebase transport，或为 Slack 另配推送。 |
| D19 | **新增 Firebase RTDB / Firestore 作为一等无域名中转信道**（`:im-transport-firebase`） | 复用仓库已有的 `:auth-firebase` + 云端 Security Rules 实现按 `uid` 强隔离，服务端纯出站 Admin SDK 监听，零域名、毫秒级实时、零全局密钥进 APK（见 §7.6）。 |
| D20 | **v1 单用户、单设备、1:1、无群聊**；不做多设备 fan-out | 少一个 CK/每设备一条消息的复杂度；单设备上限也让 enrollment/auth 大幅简化。多设备/群聊 Phase 4 再开。 |
| D21 | **App 无用户 Auth**：v1 用 **DIK + 一次性 enrollment code**；Firebase transport 用 **Custom Token**，不用 Anonymous Auth | 不需要登录 UI；服务端仍能按 `deviceId`/`uid` 识别、限流、撤销；Custom Token 稳定可恢复，Anonymous Auth 重装即丢 uid（见 `im-auth-without-app-auth.md`）。 |
| D22 | **零付费优先 Slack transport 或自建 relay；Firebase 只用于海外** | Slack 个人版免费但国内可访问性一般；**Firebase 官方不支持中国大陆**，Google 端点通常不可达；数据权威始终在自有服务器。 |
| D23 | **v1 不需要 Slack 官方 app 参与**：Slack app 只作为 **bot transport**；自建 app 与 server 用 `xoxb-` 在专用频道/DM 交换 `IME1` 密文；Slack 官方客户端不是参与者 | 保留 jarvis 的 Slack app 能力（`chat.postMessage`/文件/反应/`users.lookupByEmail`/`conversations.open`），新增 **receive**（`conversations.history` 轮询，Socket Mode opt-in）；桥接（Slack 官方 app 明文）是 Phase 4 可选，不进 v1。 |
| D9 | **服务端适配层用 SPI + 每通道一个适配器**，Slack 先做文本，后续加 WhatsApp/飞书 | 通道差异（Slack `ts`/4000 字符截断、WhatsApp 24h 窗口、飞书长连接/加密事件）必须被关在适配器里，不能漏进客户端模型。 |
| D10 | **幂等键 `clientMessageId` 贯穿端到端**；Slack 改用 `metadata` + 历史回查（不依赖无效的 `client_msg_id`） | Slack `chat.postMessage` Web API 静默忽略 `client_msg_id`；服务端调用前落 `PENDING` 行 + `metadata.event_payload.cmid` 写入 + 超时前历史回查才真正防重。 |
| D11 | **服务端不把明文落库**（默认），只存密文 + 内存轮换 KEK 包裹的 CEK + HMAC 幂等指纹 | 服务端在投递时瞬态解密；幂等比对用 `HMAC(key, plaintext)` 不比对每次变化的密文；搜索/索引另立项。 |
| D12 | **v1 只做文本 + 附件 + 编辑/撤回/已读的能力矩阵**；线程、反应、语音按通道能力逐步开 | 先把"发得出去、收得回来、不重复、不乱序、能解密"做对，再谈富交互。 |

**一句话架构**：端上把消息封进 `IME1` 信封 → 经可插拔 transport（Firebase RTDB/Firestore、个人自用 Slack、或自有 Relay）送到我们的后端 → 解封、归一化、按会话实时用 `DSK_s2c` 重包 CEK → 通道适配器（可选）把明文投给 Slack/WhatsApp/飞书 → 回复/推送回来后再封一次推给设备。**transport 换、channel 加，都不改端上协议。**

### 0.1 这次 review 的结论

> **2026-12-04 更新（以此为准）**：v1 **不需要 Slack 官方 app 参与**；Slack app 只是 **bot transport**，自建 app 与 server 用 `xoxb-` 交换 `IME1` 密文。桥接（Slack 官方 app 明文）是 **Phase 4 可选**。下面的 6 条是上一轮 review 的历史记录，仍然有效，但“Slack 官方 app 参与”不再是 v1 目标。

**核心闭环成立**：app 封 `IME1` → `chat.postMessage` 到 Slack → 服务端 ingress 解封/处理/重封 → `chat.postMessage` 回写 → app `conversations.history` 解封展示。

**按你这句话 review 出的 6 个缺口，已写进文档**：

| # | 缺口 | 落点 |
|---|---|---|
| 1 | 没有公网入口时，设备注册/DSK 握手走哪 | §5.3.1 Slack 控制通道 |
| 2 | `conversationId` 两端必须算出同一个字节 | §7.2 canonical `slack:<team>:<channel>[:<thread>]` |
| 3 | 多设备在 Slack transport 下没有 fan-out 落点 | §8.6 G：v1 单设备，Phase 3 CK/每设备一条 |
| 4 | app 直接轮询 Slack 的规模/限流边界 | §8.6 D、§2.4：v1 个人/内部；上规模改轮询我们的服务端/推送 |
| 5 | `Sent/Delivered/Read` 在 Slack 下到底哪些可达 | §8.6 E：只有 `Sent`，`Delivered` 可选，`Read` 没有 |
| 6 | 服务端会读到自己的回复形成回环 | §7.3.1 B2 步骤 7、§8.6 C：`bot_id`/`origin`/`from.deviceId` 过滤 |

**一个理解纠正**：Socket Mode 不会让 app 变成推送。它只替换**服务端 ingress**；app 下行要停轮询，得单独做 FCM/APNs（Phase 3）或 RTM（user token，legacy）。§8.6 F 把"切 Socket Mode 改哪一步"写死了：只改 C，不改 D。

**仍然开放**（§14）：默认无域名承载选 Firebase（RTDB/Firestore）还是个人 Slack B2、Slack 身份模型、多设备什么时候做、个人版 90 天历史接受度。

### 0.2 安全与流程深度 Review 修复台账（v0.1 → v0.2）

> 下列 14 项问题在 v0.1 安全与流程审查中被发现，**已在本文 v0.2 中全部修正**，集中登记于此防止后续实现或重构时回退。

| # | 级别 | 发现的问题（v0.1 原漏洞） | v0.2 修复落点 |
|---|---|---|---|
| S1 | **P0** | 双向共用同一把 `DSK` → 客户端与服务端计数器同从 0 起步立刻 **AES-GCM nonce 碰撞**（泄露 GHASH 密钥 H），且可被中间人做**反射攻击** | §5.3：HKDF 派生独立 `DSK_c2s` / `DSK_s2c`，各配独立 `4B salt + 8B` 内存单调计数器 |
| S2 | **P0** | 握手 `serverSignature` 漏签 `dskId`/`expiresAt`/`keyAgreement` 及 RSA 回退的 `wrappedDsk`（MITM 可向 API 24–30 设备注入全 0 密钥）；缺少 `(deviceId, clientNonce)` 重放去重 | §5.3、§5.3.1：`dikSignature` 覆盖 `keyAgreement`；`serverSignature` 覆盖 `keyAgreement`/`dskId`/`expiresAt`/`serverKeyId`/`serverEphPub` 或 `wrappedDsk`；服务端 Redis `SET NX EX 600` 去重 |
| S3 | **P0** | SIK 信任锚矛盾：`POST /devices` 与 `GET /keys` 无签名返回新 SIK 公钥，恶意 TLS 代理直接替换即可绕过防 MITM | §5.3、§5.8.3：客户端预置离线 **Root 公钥**，`GET /keys` 返回 Root 签名的 **Signed Keyset**（带单调 `version`），绝不信任未签名公钥 |
| S4 | **P0** | `AAD_wrap` 未定义；`IME1` 算法头未入认证；转发只换 `sealed[34..94)` 漏改 `sealed[12..16)` 的 `dskId`（接收端必解不开）；`headerLength` 下界 `62` 小于 94B 固定头导致越界 | §5.4、§5.5、§5.6：补全 `AAD_wrap` 规范；正文 AAD 覆盖算法头与 `origin`；下界改为 `>= 22 + nonceLen + wrappedKeyLen`；下发时动态拼装目标设备的 `dskId` + `wrappedKey` |
| S5 | **P0** | AAD 包含 `clientSentAtMillis`/`editTargetMessageId`/`editVersion`/`attachmentManifestHash`，但 §6.3 请求和 §5.4 推送 JSON 均缺失这些字段 → 服务端与接收端无法重建 AAD | §5.4、§5.5、§6.3、§8.6：要求所有 AAD 字段显式随信封传输；网关强校验 `routing.kind == header.contentType`；明确服务端代发消息 `origin=1` 时的 AAD 规范 |
| S6 | **P0** | 附件 `chunkAAD` 含 `sha256(plaintextChunk)`（解密前根本不知道明文哈希 → 解密死锁，且暴露明文指纹）；分块硬套 94B `IME1` 头且缺 `media-chunk` 枚举 | §5.7、§6.4：删除 `chunkAAD` 中的明文哈希；附件分块改用独立轻量帧 `IMA1`；服务端仅校验密文 `ciphertext_sha256`，明文哈希密封在消息 `media-manifest` 内 |
| S7 | **P0** | 本地密文落盘用 `sealed`（`DSK` 加密），但 `DSK` 只在内存、冷启动即销毁 → 本地缓存重启后永久解不开 | §4.7、§5.2、§10.1：分离传输密钥 `DSK` 与持久化本地存储密钥 **`LSK`**（Keystore/Keychain AES-256），登出/撤销销毁 `LSK` 别名并清库 |
| F1 | **P1** | 预写 `device_envelopes.wrapped_key` 在设备杀进程/换 DSK 后全部作废；新设备拉历史每条消息直调 KMS `Decrypt` 会打爆 KMS QPS 和账单 | §5.6、§6.10：服务端改**双层信封**（KMS 管本地轮换 KEK，内存 KEK 包 CEK）；去掉 `device_envelopes.wrapped_key`，改用轻量水位表 `device_cursors` + 下发时实时包裹 |
| F2 | **P1** | 编辑/删除消息只原地改 `messages` 行、不递增同步序 → 离线设备按 `afterSeq` 同步时永久丢失旧消息的编辑与撤回 | §4.5、§6.10、§8.5：拆分 `messageSeq` 与事件流 **`syncSeq`**（新增 `conversation_events` 表）；WS 只 ack 连续无缺口的最高 `contiguousSyncSeq` |
| F3 | **P1** | 幂等 409 冲突检查若比对 `sealed` 密文，重加密/换 DSK 重试会误报 409 | §6.7、§6.10：服务端存 `payload_mac = HMAC-SHA256(server_idempotency_key, cid || kind || plaintext)`，重放解封后比对 MAC |
| F4 | **P1** | Slack B2 共用 `xoxb-` 时 app 与服务端 `bot_id` 相同，按 `bot_id` 过滤会导致**双方互聋**；纯 `base64(sealed)` 无明文 `dir`/`did` 无法路由；`blocks` 放作者名与不泄露明文冲突；不存在“B4 短期代理 `xoxb-`” | §2.4、§7.3.1、§8.6：明确 B2 **仅限个人私有 Workspace 自用、禁止对外分发**；删去不存在的短期代理 `xoxb-`；禁用 `bot_id` 过滤，改用外层信封 `dir: c2s/s2c` + `did`；禁止在 `blocks` 放作者名；新增 **§7.6 Firebase RTDB/Firestore** 作为生产级无域名中转方案 |
| F5 | **P1** | Slack API 事实与算法错误：`chat.postMessage` 忽略 `client_msg_id`；文本超 4,000 字符易截断；Webhook 超时是 **3s**（非 5s）且 Socket Mode 先 ack 后入队会丢消息；轮询 `oldest=lastTs` 按创建 `ts` 过滤抓不到旧消息编辑；app 2s 轮询触发非 Marketplace App 严格 429 限流 | §4.3、§6.7、§6.9、§7.3.1–§7.3.3：Slack 幂等改 `metadata` + 历史回查；单条文本上限收紧至 ≤ 3,500 字符（明文 ~2.4KB）；Socket Mode/Webhook 改**先持久化入队再 3s 内 ack/200**；写明轮询编辑检测边界；app 轮询降频至 ≥5–15s 并标注配额边界 |
| F6 | **P1** | 登出 `SessionScopedStore { runBlocking { store.clear() } }` 有主线程 ANR/死锁风险，且未等在途请求取消就清库，会导致账号切换串号泄露；WhatsApp Cloud API 不支持撤回且状态回调会乱序；飞书 Webhook 缺时间戳防重放 | §4.3、§4.5、§6.9、§7.4、§7.5、§9.2：登出引入 `sessionEpoch` + `cancelAndJoin` + 销毁 `DSK`/`LSK`；投递状态机强制单调推进；飞书补 `X-Lark-Request-Timestamp` 防重放并标注长连接模式 |
| C1 | **P2** | 公开模型 `ImMessage`/`ImConversation`/`ImCapabilities` 使用 `data class` 违反本仓库 ADR 0018（加字段破 ABI）；`:im-transport-*` 对 `:core-net` 错写为 `api`；服务端接口缺少会话成员资格校验说明 | §3.1、§4.2、§4.3、§6.3、§10.3：可演化公开模型改普通 `class` + `Builder`；`:im-transport-*` 改为 `implementation(project(":core-net"))`；补齐服务端每请求成员与设备归属校验规则 |
| X1 | **P0** | 跨三份文档对齐修复（2026-12-04）：① RTDB 顶层路径未拆分导致 BE 监听全库拉爆且 App 缺 `startAfter` 增量游标；② Firebase `conversationId` 依赖不存在的 `uidB`；③ Slack `conversations.history` 漏传 `include_all_metadata=true` 且新建非 Marketplace App 轮询限流 1 req/min；④ `im-auth-without-app-auth.md` 的 `/v1/enroll` 存在 Worker 调内网死循环；⑤ `im-server-interaction.md` 存在 `origin=1` AAD `senderDeviceId` 冲突、`GET /v1/config` SIK 自签、`sync.pull` 缺失与旧表结构回退 | 主文档 §5.3.1/§7.3.3/§7.6/§8.6 + `im-auth-without-app-auth.md` §5 + `im-server-interaction.md` §3–§8 全部三端对齐；Slack BE 默认改 Socket Mode；RTDB 顶层拆 `/c2s`、`/s2c`、`/handshake_req`；补 `sync.pull`/`sync.page`；`xoxb-` 加 release 构建硬闸 |

### 0.3 v1 聚焦清单（按你的目标收敛，防止偏离）

**目标**：我自建 app 与 server 通过 **Slack app（bot）** 或 **Firebase** 交换消息；app 发送/接收；server 拉取、处理、回写；**单用户、单设备、1:1、文本**。**Slack 官方 app 不参与**（它读了也只会看到 base64）。

**v1 必须做：**

- `:core-im`：模型 + `ImClient` + outbox/dedupe + `ImStore`（内存）+ 文本 `ImContent`。
- `:core-im-crypto`：`IME1` 文本封/解、DSK 握手/轮换、AAD；**不带 `IMA1`/附件**。
- **Slack transport（保留 jarvis 能力 + 新增 receive）**：
  - 保留：`chat.postMessage`、`chat.update`/`chat.delete`、`users.lookupByEmail`、`conversations.open`、files 三步上传、`reactions.add/remove`。
  - 新增：`conversations.history` 轮询（默认）；Socket Mode（opt-in）。
  - `xoxb-` + 控制频道注册/握手；app/server 共用 bot；专用频道/DM。
- **Firebase transport**：RTDB `c2s`/`s2c` + Rules + custom token；**不做 Firestore/附件**。
- Server：enrollment、控制通道、Slack ingress/egress、Firebase listener、canonical store、幂等、GC、单设备上限。
- `:im-hilt` + 最小 `:feature-im`（单会话、文本气泡、输入框、发送状态）。

**v1 明确不做（防止偏离）：**

- **Slack 官方 app 用户参与 / 明文桥接（Phase 4 可选）**。
- 群聊、多设备、线程、已读回执、输入中；反应/已读的完整语义留到 Phase 3（发送端 `reactions.add` 可保留）。
- WhatsApp/飞书 channel、Relay transport、`/v1/messages` REST、Webhook。
- `IMA1` 附件/大文件、FCM/APNs 富推送、E2EE/MLS、`LSK` 加密数据库（先用内存/明文缓存并标注风险）。
- iOS 首发（如果工期紧；Android 先跑通）。

> **一句话**：v1 = 文本 + 单设备 + 1:1 + **Slack bot transport / Firebase transport** + jarvis 的 Slack app 能力（send/文件/反应）+ 新增 receive。其他全部 Phase 3+，不要提前实现。

### 0.4 实现状态（2026-12-04，P2 骨架已落地，Android 侧）

**接入文档（使用方从这里开始）**：[`im-usage-android.md`](im-usage-android.md)（Android 宿主）、
[`im-usage-server.md`](im-usage-server.md)（服务端契约与实施清单）、
[`im-usage-ios.md`](im-usage-ios.md)（iOS 现状与移植清单）、
[`im-extraction.md`](im-extraction.md)（模块隔离边界与拆分步骤）。

**已实现（本仓库，Android，可编译 + 单测全绿）：**

| 模块 | 内容 | 测试 |
|---|---|---|
| `:core-im-crypto` | `IME1` 容器（seal/open/parseHeader）、`Ime1Lp`、HKDF-SHA256、DSK 派生、三种 transcript、P-256 验签、`ImDeviceKeyStore` 接缝 + 软件实现、`fixtures/*.json` 金向量 | `:core-im-crypto:test`（18） |
| `:core-im` | 模型（`class` + `Builder`）、`ImError`、`ImTransport`/`ImStore`/`ImSealer`/`ImSessionProvider` 接缝、`ImEnvelope` + wire codec、`ImHandshake`、`ImSessionCoordinator`、`DefaultImClient`（outbox/dedupe/连续水位） | `:core-im:test`（11） |
| `:im-transport-slack` | `SlackTransport`（`chat.postMessage` + `conversations.history` 轮询）、`SlackControlChannel`（nonce 关联）、`SlackWebApi`（OkHttp）、凭据脱敏 | `:im-transport-slack:test`（8） |
| `:im-transport-feishu` | `FeishuTransport`（`im/v1/messages` 发送 + `start_time` 轮询 + `uuid` 幂等）、`FeishuControlChannel`（nonce 关联）、`FeishuOpenApi`（tenant token 缓存/单次刷新、分页、错误映射）、凭据脱敏 | `:im-transport-feishu:test`（15） |
| `:im-transport-firebase` | `RtdbRestDriver`（REST + SSE）、`FirebaseTransport`（`c2s`/`s2c`/`cursors`）、`FirebaseControlChannel`、`rtdb-rules.json` | `:im-transport-firebase:test`（6） |
| `:im-hilt` | `ImModule` 默认绑定、`ImScope`、`ImError.toAppError()` | 编译期由 demo/宿主覆盖 |
| `:feature-im` | 参考 Compose UI：会话列表 / 消息流（`Sending/Sent/Failed` + 重试）/ 输入框；无状态 Screen + Hilt Route + `ImViewModel`；`ImCapabilities` 门控 | `:feature-im:test`（5） |

**未实现（仍是本文后续阶段，不要当成已完成）：**

- **`IMA1` 附件分块帧 / Firebase Storage**（§5.7，Phase 3）——v1 只有文本；`ImContent.Media` 会被能力矩阵拒绝。
- **Socket Mode ingress**（§7.3.3.2，Phase 3）——客户端只做轮询；服务端 Socket Mode 尚未实现。
- **iOS 镜像**（§3.4，ADR 0017）——`Package.swift` 未加 target；iOS 覆盖缺口已在 `docs/ios-architecture.md` 记录。
- **`im-gateway` 服务端 / `/v1/enroll` / Postgres 表 / 附件 API**（§6）——不在本仓库，按本文契约独立实现。
- **本地持久化 `:im-store-sqlite` / `LSK`**（§4.7，Phase 3）——v1 只有 `InMemoryImStore`，冷启动重拉。
- **`:feature-im` 的截图基线 / demo 矩阵行**——页面已落地，Roborazzi 基线与 `:app` 的 `im-ui` 行下一轮补
  （基线只能在 CI 录制）。
- **多设备 / 群聊 / 线程 / 反应 / 已读回执 / 编辑检测**——Phase 3+。
- **Root Signed Keyset 轮换**（§5.8.3）——v1 用宿主预置的 `ImServerTrust` 固定 SIK 公钥。

> 验收口径：`./gradlew testDebugUnitTest apiCheckAll verifyModuleGraph verifySdkModuleList verifySdkBomConstraints spotlessCheck` 全绿；
> 传输层对 Slack/Feishu/Firebase 的**真实网络**闭环需要服务端接入后再验（见 §11.2 的 MockWebServer 清单）。

---

## 1. 目标、非目标、术语

### 1.1 目标

1. 端上 `implementation("com.github.sanatowhite.sdk:core-im:...")` 就能拿到一套**与具体 IM 平台无关**的会话/消息能力。
2. 同一套客户端代码，后端可以接 Slack，之后再加 WhatsApp、飞书，**客户端不需要发版**（除了能力矩阵的文案）。
3. 消息在客户端与服务端之间是**应用层加密**的；客户端本地缓存、日志、备份里不出现明文。
4. 多设备、离线、重连、乱序、重复投递都有明确语义，不靠"应该不会发生"。
5. Android 与 iOS 共享**同一份字节格式**，用 golden fixtures 双向锁死（照抄 `logkit/fixtures` 的做法）。
6. 服务端与客户端可以并行开发：协议文档 + fixtures 是契约，谁也不用等谁。

### 1.2 非目标（v1 明确不做）

- **E2EE（端到端加密）**。理由见 §5.1。原生用户对原生的 E2EE 是独立的 Phase 6，且必须用 MLS/Signal 这类成熟协议，不能手写 ratchet。
- **客户端直连 Slack/WhatsApp/飞书作为 channel**（给外部平台用户发消息、读历史、映射身份）。v1 的 channel 适配器只在服务端。
- **注意**：Slack 作为 **transport**（只搬密文的管道）是支持的，见 §2.4；这不算"直连 channel"。
- **服务端全文搜索 / 服务端消息内容索引**。需要时单独立项，且默认不落明文。
- **语音/视频通话、实时协作编辑、端上 AI 摘要**。
- **跨通道群聊桥接**（一个会话同时镜像到 Slack + WhatsApp）。v1 一个会话只绑一个通道，多绑留给后续。
- **自建 IM 协议的全部能力**（在线状态、正在输入、已读回执的完整语义）——按通道能力矩阵**能支持才开**。

### 1.3 术语

| 术语 | 含义 | 不要和什么混 |
|---|---|---|
| **channel（通道）** | 外部 IM 平台，里面有真实的第三方用户：Slack workspace、WhatsApp Business 号码、飞书 tenant。**服务端**持有它的凭证。 | 不是承载管道 |
| **transport（传输/承载）** | 客户端与我们的服务端之间交换信封的管道。可以是 relay（HTTPS/WSS），也可以是 Slack（incoming webhook + Socket Mode/轮询）。**内容已经是密文**。 | 不是外部 IM 平台 |
| **ImTransport** | 客户端侧的承载 SPI：`send(envelope)` / `incoming: Flow<Envelope>` / `state`。 | 不是服务端通道适配器 |
| **ImChannelAdapter** | 服务端侧的通道 SPI：把归一化消息投给 Slack/WhatsApp/飞书，或从 webhook 收进来。 | 不是客户端承载 |
| **ImTransportIngress** | 服务端侧的承载入口：从 Slack Socket Mode/轮询读信封，或向 Slack 写信封。 | 不是通道适配器 |
| **conversation（会话）** | 我们自己的会话实体，映射到某个通道里的一个 channel/DM/thread。 | 不是 Slack 的 `channel` 对象 |
| **binding（绑定）** | `conversation ↔ (channel, externalConversationId)` 的映射行。 | 不是 OAuth 授权 |
| **envelope（信封）** | 客户端/服务端之间传输的 `{routing, sealed}`，`sealed` 是 `IME1` 二进制。 | 不是邮件信封 |
| **CEK** | Content Encryption Key，每条消息随机 32 字节，用来 AES-GCM 加密正文。 | 不是 DSK |
| **DSK** | Device Session Key，每设备每会话一把，用来包裹 CEK。 | 不是设备长期身份密钥 |
| **DIK** | Device Identity Key，设备长期 P-256 密钥，私钥在 Keystore/Secure Enclave，用来签握手 transcript。 | 不是 DSK |
| **SIK** | Server Identity Key，服务端长期 P-256 签名密钥，客户端预置公钥并支持轮换。 | 不是 TLS 证书 |

### 1.4 威胁模型

**覆盖：**

| 威胁 | 机制 |
|---|---|
| 被动网络监听 / 抓到 TLS 终止后的明文 | TLS + `IME1` AEAD（应用层再加一层） |
| 主动 MITM / 恶意 TLS 终止代理 | 客户端用预置 SIK 验服务端握手签名；AAD 覆盖路由字段 |
| 抓到设备 token 后重放 | token 绑定 DIK；服务端校验设备签名；消息有 `seq`/`messageId` 去重 |
| 消息在客户端本地被别的 app / 备份读到 | 正文只以密文落盘；密钥在 Keystore/SE；备份排除 IM 数据库 |
| 跨会话/跨发送者替换密文 | AAD 绑定 `conversationId`/`senderUserId`/`senderDeviceId`/`clientMessageId` |
| 降级到弱算法 | `formatVersion` + 算法 id 白名单；未知 id 直接失败，不回落 |
| 重放旧消息 | 服务端按 `(deviceId, clientMessageId)` 幂等；客户端按 `seq` + `messageId` 去重 |
| 设备丢失 | 远程撤销 DIK + 丢弃该设备 DSK；未投递信封清除 |

**不覆盖（必须写进产品文案和评审记录）：**

| 威胁 | 为什么 |
|---|---|
| **服务端作恶 / 被攻破** | 服务端按设计要解密后才能投给 Slack；它能看到明文。这是网关模型的固有代价。 |
| **Slack/WhatsApp/飞书作恶 / 被攻破** | 它们按设计收到明文；我们无法对第三方通道做 E2EE。 |
| 拿到已解锁真实设备并 Frida hook 签名函数 | 客户端无法防御；靠服务端按 `deviceId` 限流、行为风控、Play Integrity/App Attest。 |
| 元数据（谁在什么时候和谁说话） | 服务端必须知道 `conversationId`/`senderId` 才能路由；只能尽量少收，不能藏。 |
| 消息被合法导出（eDiscovery） | 合规需求，另行设计保留/删除策略。 |

> ⚠️ **文案红线**：对外只能说"消息在设备与服务之间加密传输，服务端在投递时解密"，**不能说"端到端加密"**。
> 一旦说 E2EE，Slack 通道就是虚假宣传。

---

## 2. 分层：两层 + 一条加密带

```
┌─────────────────────────────────────────────────────────────────────┐
│  宿主 App / :feature-im（Compose / SwiftUI）                          │
│  会话列表、消息气泡、输入框、附件选择、能力门控                          │
└───────────────────────────────┬─────────────────────────────────────┘
                                │ 只用 :core-im 的契约
┌───────────────────────────────▼─────────────────────────────────────┐
│  L1 接口/引擎层  :core-im                                             │
│  ImClient / ImConversation / ImMessage / ImContent / ImCapabilities  │
│  ImStore / ImTransport / ImSealer 接缝；outbox / dedupe / sync 引擎   │
└───────────────┬─────────────────────────────────┬───────────────────┘
                │                                 │
┌───────────────▼──────────────┐   ┌──────────────▼───────────────────┐
│ L1.5 加密带 :core-im-crypto   │   │ L2 承载实现 :im-transport-*       │
│ IME1 容器 / HKDF / AES-GCM    │   │ REST + WSS，重连、退避、游标、outbox│
│ 设备密钥接缝 / golden vectors │   │ 依赖 :core-net + :core-im-crypto  │
└───────────────┬──────────────┘   └──────────────┬───────────────────┘
                │                                 │
                └──────────────┬──────────────────┘
                               │  HTTPS / WSS（应用层已是密文）
┌──────────────────────────────▼─────────────────────────────────────┐
│  我们的后端（独立服务，不在本仓库发布）                                │
│  认证/设备注册 → 会话握手 → 解封 → 归一化 → 存储密文 → fan-out 重包 CEK │
│  ┌───────────────────────────────────────────────────────────────┐  │
│  │ L2 通道适配层（服务端 SPI）                                     │  │
│  │ SlackAdapter / WhatsAppAdapter / FeishuAdapter                 │  │
│  └───────────────────────────────────────────────────────────────┘  │
└──────────────────────────────┬─────────────────────────────────────┘
                               │  厂商 API（TLS，明文）
                    ┌──────────▼──────────┐
                    │ Slack / WhatsApp / 飞书 │
                    └─────────────────────┘
```

### 2.1 transport 和 channel 不是一回事

| | transport（承载） | channel（通道） |
|---|---|---|
| 是什么 | 客户端 ↔ 我们的服务端之间交换信封的管道 | 外部 IM 平台，里面有真实的第三方用户 |
| 谁实现 | 端上 `ImTransport` + 服务端 `ImTransportIngress` | 服务端 `ImChannelAdapter` |
| 例子 | **Firebase RTDB/Firestore**、Slack 频道当管道、relay HTTPS/WSS | Slack workspace（给 Slack 用户看）、WhatsApp、飞书 |
| 凭证 | 生产用 Firebase per-user ID Token 或自有 deviceToken；个人私有 Slack B2 可持 `xoxb-`（严禁对外分发） | 只能服务端持 bot token / app secret |
| 内容 | 已经是 `IME1` 密文 | 服务端解密后的明文 |
| 没有公网域名 | 可以（Firebase 出站 Admin SDK；Slack Socket Mode/轮询） | Slack Socket Mode / 飞书长连接可出站；WhatsApp 必须公网 webhook |

**结论：**

- **通道适配器必须放服务端**（§2.1.1）：凭证、webhook、限流、历史回填、身份映射。
- **传输适配器可以放端上**（§2.1.2）：
  - **无域名生产首选 `FirebaseTransport`**（RTDB / Firestore，见 §7.6）：复用仓库已有的 `:auth-firebase` + 云端 Security Rules 实现单用户隔离，零全局密钥进 APK，服务端纯出站长连接监听，毫秒级双向实时。
  - **个人私有自用备选 `SlackTransport`**（B2 `xoxb-` / B1 User OAuth，见 §7.3.1）：适合个人私有 Workspace 1~2 台设备，但 **B2 绝对禁止对外分发给普通用户**（APK 里的 `xoxb-` 反编译即失守整个 Workspace）。
- 后续有自有域名/托管后，把 transport 换成 `RelayTransport`，`:core-im` / crypto / UI 一行不改；`ImChannelAdapter`（Slack/WhatsApp/飞书作为真正的外部平台）是另一条线，按需再开。

### 2.1.1 为什么通道适配器必须在服务端

1. **对外生产凭证无法放端上**。Slack bot token（`xoxb-`）能读写整个 workspace；WhatsApp Cloud API token 能代表整个 business 号码发消息；飞书 `app_secret` 能换 `tenant_access_token`。对外发版的 APK 里放任何一个，反编译/Frida 抓 Header 即失守并导致全员停服。
2. **webhook 需要一个公网 HTTPS 入口**。Slack Events API（要求 **3 秒内**返回 200）、WhatsApp Cloud webhook、飞书事件订阅都要求服务端验签、快速落库响应、重试去重。端上没有这个入口。
3. **限流和重试必须集中**。Slack 的 tier 限流是 per-workspace/per-method（非 Marketplace App 的 `conversations.history` 限流更严）；WhatsApp 是 per-phone-number；飞书是 per-tenant。端上 N 个用户各自重试会把整个 workspace 打进 429。
4. **历史回填和多设备同步需要权威存储**。新设备登录要拉历史；端上不可能替别的设备保存历史。
5. **身份映射**。Slack `U123`、WhatsApp `wa_id`、飞书 `open_id` 和我们的 `userId` 的对应关系只能服务端维护。

### 2.1.2 为什么 Firebase / 个人 Slack 作为 transport 可以放端上

1. **内容已经是 `IME1` 密文**：中转平台（Firebase 或 Slack）只能看到密文 blob 与最小路由元数据，看不到正文、明文作者名或附件内容。
2. **Firebase transport 满足对外生产安全红线**：端上只持当前登录用户的 Firebase ID Token，Security Rules 强制隔离 `/im_users/{uid}/c2s` 与 `s2c`，APK 里零全局密钥，服务端用 Admin SDK 纯出站监听，完全规避 Slack 限流与 ToS 风险（详解见 §7.6）。
3. **Slack transport 的权限与场景边界**：
   - **B2（`xoxb-` 进 APK）**：仅限**单人/极少数内部设备的私有 Workspace 自用**（jarvis 模式）；**严禁对外分发**。
   - **B1（User OAuth `xoxp-`）**：权限绑定单个已登录用户（仍需后端/Worker 持 `client_secret` 换 token），但端上无长连接只能轮询。
   - **B3（Incoming Webhook）**：单频道只写、不可读，下行需另配推送/对象存储。

### 2.2 端上 SDK 的职责边界

**做：**

- **transport**：`ImTransport` 实现（`FirebaseTransport` / `SlackTransport` / `RelayTransport`），只搬运 `ImEnvelope` 与控制帧，不碰明文。
- **crypto**：`IME1` 封/解、双向 `DSK_c2s`/`DSK_s2c` 生命周期、`IMA1` 附件分块加密、本地静态密钥 `LSK`。
- **engine**：会话/消息模型、outbox（乐观发送、`clientMessageId`、失败重试）、inbox（去重、`syncSeq` 缺口、`resync`）、能力矩阵。
- **store**：用独立 Keystore/Keychain `LSK` 密文落盘，读时解密，冷启动离线可读。
- **push**：唤醒后增量同步（推送只带 `conversationId`/`eventId`，不带明文）。
- **连接管理**：复用 `:core-net` 的 `WebSocketFactory`（relay）/ OkHttp（Slack）/ Firebase SDK（Firebase）。

**不做：**

- 不持有对外生产级的 channel 全局凭证（WhatsApp Cloud token / 飞书 `app_secret`；对外版同样不持 Slack `xoxb-`）。
- 不做 channel 级的身份映射、历史回填、webhook 验签。
- 不替服务端做通道级重试（服务端才是唯一知道"外部通道消息到底发出去没有"的一方）。
- 不做服务端搜索/索引。

### 2.3 服务端的职责边界

- **transport ingress**：Firebase Admin SDK 长连接、Slack Socket Mode/轮询、relay WSS；把信封读进来/写出去。
- **crypto**：DSK 双向握手/轮换/撤销、解封客户端信封、重封回复、本地轮换 KEK（由 KMS 托管）包裹 CEK。
- **channel**：OAuth/凭证管理、webhook 验签、事件去重、限流、重试、熔断、身份映射。
- **存储/同步**：密文落库、`conversation_events`（`syncSeq`）事件日志、下发时实时包裹 CEK、游标、离线补发。
- **推送/审计**：APNs/FCM data-only、指标、告警、审计日志。

### 2.4 没有公网域名时的部署形态对比

| 形态 | uplink（端 → 中转） | downlink（中转 → 端） | 端上凭证 | 生产可用？ | 适用场景 |
|---|---|---|---|---|---|
| **F. Firebase RTDB / Firestore（海外推荐 ⭐）** | app → Firebase `c2s/{uid}` | Firebase 实时长连接 `s2c/{uid}`（毫秒级，免轮询） | Firebase ID Token（per-user，Security Rules 强隔离） | ✅ **海外个人与对外生产**；❌ **中国大陆官方不支持** | **海外无域名首选**；复用本仓库 `:auth-firebase`；服务端纯出站 Admin SDK；零全局密钥进 APK（见 §7.6） |
| **B2. Slack 双向（jarvis 式 `xoxb-`）** | app → Slack `chat.postMessage` | app 轮询 `conversations.history`（≥5–15s） | 个人私有 `xoxb-` | ❌ **仅限个人私有自用** | 单人/1–2 台设备个人 Workspace 验证；无需 OAuth 回调；**严禁对外发版** |
| **B1. Slack User OAuth（可选）** | app → Slack `chat.postMessage` | app 轮询 `conversations.history` | `xoxe.xoxp-`（需 Worker 换 token） | ⚠️ 受限 | 用户均有 Slack 账号且接受轮询限流；需 1-on-1 Bot DM 隔离 |
| **B3. Slack Webhook + 推送（fallback）** | app → Incoming Webhook（只写） | 服务端 → FCM/APNs/S3 | 单频道只写 URL | ❌ 原型 | 仅写不读；推送不可靠丢包后无 REST 补拉入口 |
| **C. 自带域名托管 / 隧道 + Relay（毕业路径）** | app → Cloud Run / Fly.io / Tunnel → 网关 | 网关 → WSS / 推送 | 我们的 `deviceToken` | ✅ **对外生产终态** | 不依赖第三方中转；Cloud Run/Fly.io 免费送 HTTPS+WSS 域名 |

**推荐路径：**
- **无域名、个人自用也想一步到位且未来可平滑对外生产**：首选 **F（Firebase RTDB / Firestore）**，同时保留 **B2（个人私有 Slack）** 作为第二套可插拔实现验证多信道抽象。
- **有自有域名或上 Cloud Run/Fly.io 后**：切到 **C（`RelayTransport`）**，上层业务与密码学协议一行不改。

**零付费 + 中国可达性（按你的约束）：**

| 方案 | 费用 | 中国可访问性 | 结论 |
|---|---|---|---|
| **B2 Slack 个人 workspace** | 免费 | Slack 一般可访问但不稳定；企业网络可能拦 | **国内零付费首选**（能访问时）；单设备/1:1 够用 |
| **F Firebase Spark** | 免费额度 | ❌ **官方不支持中国大陆**，Google 端点通常不可达 | **只用于海外**；不要用于国内生产 |
| **C 自建 relay + Cloudflare Tunnel** | 免费/低价 | Cloudflare 在国内不稳定 | 数据必须留境内、且能接受隧道维护时的备选 |

> **Firebase 在国内是否支持**：官方文档明确“Firebase 服务可能不在中国大陆提供”，Auth/RTDB/Firestore 都依赖 Google 端点；用代理能通也不等于可生产/合规。**数据留在自有服务器**这点 Firebase 能满足（只做瞬态密文中转、消费即删），但“网络可达”不满足。国内零付费的现实选择是 **Slack transport**（如果 Slack 能访问）或 **自建 relay + 免费隧道**。

**B1（User OAuth）的两个硬约束：**

1. **`client_secret` 不能进 APK**。Slack OAuth v2 的 code exchange 需要 `client_secret`，必须由服务端/Worker 做；app 只拿短期 `access_token`。
2. **`redirect_uri` 必须是公网 HTTPS**。没有自有域名时用 **Cloudflare Worker**（`https://<name>.<account>.workers.dev/slack/oauth/callback`）只暴露这一个回调；app 通过异步控制通道拿结果。

> ⚠️ **已移除 v0.1 中的“B4 服务端返回短期 `xoxb-` 代理 token”**：Slack 官方无“按设备签发受限短期 `xoxb-`”机制（`xoxe.xoxb-` 仍是全 Workspace 全局共享权限）；且若 app 已有公网 HTTPS 调后端换凭证，直接走形态 C（Relay）即可，无需再绕道 Slack。

**目标形态判断（v1）：**

- **v1 不需要 Slack 官方 app 参与**。Slack 只是 **bot transport**：自建 app 和 server 用同一个 `xoxb-` 在专用频道/DM 交换 `IME1` 密文；Slack 官方客户端不读这个频道（或读了也只是 base64）。
- **Slack transport**：app 发 `IME1` → Slack → server 解封/处理/重封 → Slack → app 读 `IME1`。适合个人/内部、单设备、1:1。
- **Firebase transport**：app ↔ Firebase RTDB ↔ server；完全不碰 Slack app。适合海外/生产、实时、多设备基础。
- **桥接（Slack 官方 app 用户参与）是 Phase 4 可选**：只有当你以后想让 Slack 官方客户端的真人也参与时才需要；v1 不做（`im-server-interaction.md` §3.5 保留设计）。

细节见 §7.3.1（Slack transport）与 §7.6（Firebase transport）。

---

## 3. 模块拓扑

### 3.1 新增模块（Android）

| 模块 | Tier | 依赖 | 职责 |
|---|---|---|---|
| `:core-im-crypto` | 0 | **无** | `IME1` 容器、`IMA1` 附件分块帧、HKDF-SHA256、AES-256-GCM、`ImDeviceKeyStore`/`ImKeyAgreement`/本地 `LSK` 接缝。零内部依赖、零三方运行时依赖。 |
| `:core-im` | 1 | `:core-common` | transport 无关契约 + 引擎：模型、`ImClient`、`ImStore`、`ImTransport`、`ImSealer`、能力矩阵、错误层级、outbox/dedupe/sync。 |
| `:im-transport-firebase` | 3 | `:core-im`, `:core-common` | **Firebase RTDB / Firestore 作为无域名生产中转管道**（vendor-backed，遵循 ADR 0011：Firebase SDK 全部 `implementation` 且不进公开签名；复用现有 `:auth-firebase` 登录态）。 |
| `:im-transport-slack` | 3 | `:core-im`, `:core-net` | **Slack 作为承载管道（个人私有 Workspace 自用/原型）**：`SlackOAuth` + `SlackCredentialProvider`（B2/B1/B3）、`chat.postMessage`、`conversations.history` 轮询；只搬 `ImEnvelope`，不碰明文。 |
| `:im-transport-feishu` | 3 | `:core-im`, `:core-net` | **飞书自建应用 bot 作为承载管道（国内零付费）**：`FeishuCredentialProvider`（`app_id`/`app_secret` → 2h `tenant_access_token`）、`im/v1/messages` 发送与轮询、`uuid` 幂等；只搬 `ImEnvelope`，不碰明文。 |
| `:im-transport-relay` | 3 | `:core-im`, `:core-net` | **我们的后端作为承载管道**：REST + WSS；复用 `HttpClientFactory`/`WebSocketFactory`/`safeApiCall`。有域名/托管后替换。 |
| `:im-hilt` | 3 | `:core-im`, `:core-im-crypto`, `:core-net`, `:core-common` | 绑定 `ImClient`/`ImStore`/`ImSealer`/`ImTokenProvider`；**不依赖任何 transport**，宿主用一行 `@Binds` 选 `FirebaseTransport`、`SlackTransport` 或 `RelayTransport`。 |
| `:feature-im` | 2 | `:core-im`, `:core-common`, `:core-ui`, `:im-hilt` | 参考 Compose 聊天页：会话列表 / 消息流 / 输入框 / 能力门控。Compose-heavy，不套 `apiCheck`。 |
| `:im-store-sqlite`（可选，Phase 3） | 3 | `:core-im`, `:core-im-crypto` | 持久化加密 `ImStore`（`android.database.sqlite` + Keystore `LSK` 列级加密，不引 Room——ADR 0007）。 |

> 模块计数：33 → 42（含 `:im-transport-feishu`/`:im-transport-firebase`/`:feature-im`，不含可选的 `:im-store-sqlite`）。iOS 24 → 30 个 library target（含可选的 `AppKitIMStore` 则 31）。
>
> **实际落地（2026-12-04，§0.4）**：Android 已加 7 个（`:core-im-crypto`/`:core-im`/`:im-transport-slack`/`:im-transport-feishu`/`:im-transport-firebase`/`:im-hilt`/`:feature-im`）→ **33 → 40**；`:im-transport-relay` 与 `:im-store-sqlite` 仍在 Phase 3/4，加齐才是 42。iOS 一个都还没加（见 `docs/ios-architecture.md` 的 IM 覆盖缺口）。
>
> ADR 0009 / 0011 的落点：`:core-im` 的公开签名里有 `Flow`/`AppResult`，所以 `kotlinx-coroutines-core` 和
> `:core-common` 是 `api`；`:core-im-crypto` 的公开签名只出现 `ByteArray` 与自有类型，
> `SecretKey`/`Cipher`/`GCMParameterSpec` 全部留在 `implementation` 内部；`:im-transport-*` 对 `:core-net` 及
> Firebase SDK 均使用 **`implementation`**（非 `api`），其公开构造器**不**接受 `OkHttpClient`/`Retrofit`/`FirebaseFirestore`/`FirebaseDatabase`，否则就是 ADR 0011 条件 2 的泄漏。

### 3.2 依赖图（`verifyModuleGraph` 的 `allowedProjectDeps` 增量）

```
:core-im-crypto         → (nothing)                                # Tier 0 铁律
:core-im                → :core-common, :core-im-crypto              # Tier 1（加密带在它下面，见 §2 分层图）
:im-transport-firebase  → :core-im, :core-net                      # Tier 3 承载（RTDB REST+SSE，零 Firebase SDK，见 §7.6.5）
:im-transport-slack     → :core-im, :core-net                      # Tier 3 承载（个人自用/原型）
:im-transport-feishu    → :core-im, :core-net                      # Tier 3 承载（飞书自建应用 bot，国内可直连，见 §7.5）
:im-transport-relay     → :core-im, :core-net                      # Tier 3 承载（自有网关）
:im-hilt                → :core-im, :core-im-crypto, :core-net,
                          :core-common                             # Tier 3 装配（core-net 只为 ImError.toAppError）
:feature-im             → :core-im, :core-ui, :core-common,
                          :core-common-hilt                        # Tier 2
:im-store-sqlite        → :core-im, :core-im-crypto                # Tier 3（可选）
```

`apiCheck` 覆盖 `:core-im-crypto`、`:core-im`、`:im-transport-firebase`、`:im-transport-slack`、`:im-transport-feishu`、`:im-transport-relay`、`:im-hilt`、`:im-store-sqlite`；`:feature-im` 排除（Compose 编译器会改 `@Composable` 的合成参数，`javap` 快照是噪音——ADR 0009）。四个手写清单要同步改：`settings.gradle.kts` 的 `include`、根 `build.gradle.kts` 的 `sdkModules` 和 `allowedProjectDeps`、`tools/bootstrap.sh` 的 `PUBLISHED_MODULES`、`sdk-bom` 的约束列表。

### 3.3 为什么不拆更多模块

- **不拆 `:core-im-protocol` 纯 JVM 模块**（v1）。服务端和端上共享契约靠 `IME1`/`IMA1` 规范 + fixtures，而不是共享代码——这正是 `logkit` 的 `LKF1` 做法。如果后端选 Kotlin/JVM 且想直接复用，再按 `:logkit` ↔ `:logkit-decrypt` 的 `srcDir` 共享模式抽 `:im-protocol`，不要为了"可能复用"提前拆。
- **`:core-im` 不做 `-hilt` 伴生；`:im-hilt` 是装配模块**。`:core-im` 只有契约 + 引擎；`:im-hilt` 把 `:core-im`/`:core-im-crypto`/`:core-net` 装起来，但**不认识 transport**——宿主 `@Binds` 选 Firebase/Slack/Relay。换 transport 不需要换 Hilt 模块。
- **transport 不放进 `:core-im`**。`:core-im` 必须能在没有 OkHttp、没有 Firebase、没有 Android 的 JVM 单测里跑；`:im-transport-*` 是唯一知道传输协议细节的地方。
- **不把 channel 适配器做成 Android 模块**。它们是服务端代码；即使后端是 Kotlin/JVM，也应该在 `server/` 或独立仓库，不污染 `sdkModules` 的发布面。
- **不把 Slack transport 和 Slack channel 混成一个模块**。前者在端上（搬密文），后者在服务端（映射 Slack 外部用户/历史）。

### 3.4 iOS 镜像

| Swift target | Android 对应 | 依赖 | 备注 |
|---|---|---|---|
| `AppKitIMCrypto` | `:core-im-crypto` | 无 | CryptoKit（P-256、AES-GCM、HKDF）；Secure Enclave 可用则用。 |
| `AppKitIM` | `:core-im` | `AppKitCommon` | 契约 + 引擎，actor 化 outbox/store。 |
| `AppKitIMTransportFirebase` | `:im-transport-firebase` | `AppKitIM`, `AppKitCommon` | Firebase RTDB/Firestore 承载（通过 protocol 接缝封装 Firebase iOS SDK，不泄露 vendor 类型）。 |
| `AppKitIMTransportSlack` | `:im-transport-slack` | `AppKitIM`, `AppKitNet` | Slack 承载（个人私有自用/原型）。 |
| `AppKitIMTransportRelay` | `:im-transport-relay` | `AppKitIM`, `AppKitNet` | 我们的后端承载：REST + WSS。 |
| `FeatureIM` | `:feature-im` | `AppKitIM`, `AppKitUI` | SwiftUI 页面。 |
| `AppKitIMStore`（可选） | `:im-store-sqlite` | `AppKitIM`, `AppKitIMCrypto` | SQLite3 C API + Keychain `LSK` 加密；不引三方。 |

iOS 侧没有 Hilt，也没有 `AppKitIMHilt`：`AppKitIM` 的 engine、`AppKitIMCrypto` 的 sealer、选中的 transport 由组合根（`docs/examples/ios/`）`new` 出来并注入；token 通过 `HTTPRequestInterceptor`/`WebSocketTokenProvider` 注入——与 `AppKitAuthNetBridge` 的形状一致。`Package.swift`、`tools/check-module-graph.swift`、`docs/ios-index.md` 的映射表要同步改。

---

## 4. 客户端接口层

### 4.1 公开 API（Kotlin）

```kotlin
package io.sanato.appkit.core.im

/**
 * 承载管道：只搬 ImEnvelope，不碰明文。
 * v1 实现：SlackTransport（incoming webhook + 推送/对象存储）、RelayTransport（REST + WSS）。
 * host 通过 @Binds 选一个；engine / crypto / UI 不知道是哪一个。
 */
interface ImTransport {
    val state: StateFlow<ImTransportState>
    val incoming: Flow<ImEnvelope>
    suspend fun send(envelope: ImEnvelope): AppResult<Unit>
    suspend fun connect()
    suspend fun close()
}

sealed interface ImTransportState {
    data object Idle : ImTransportState
    data object Connecting : ImTransportState
    data object Connected : ImTransportState
    data class Reconnecting(val attempt: Int, val delayMillis: Long, val cause: Throwable?) : ImTransportState
    data class Failed(val error: ImError) : ImTransportState
}

interface ImClient {
    val connection: StateFlow<ImConnectionState>
    val events: Flow<ImEvent>
    val channels: StateFlow<List<ImChannel>>

    fun conversations(query: ImConversationQuery = ImConversationQuery()): Flow<List<ImConversation>>
    fun messages(conversationId: String, limit: Int = 50): Flow<List<ImMessage>>

    suspend fun history(
        conversationId: String,
        before: ImCursor? = null,
        limit: Int = 50,
    ): AppResult<ImPage<ImMessage>>

    suspend fun send(draft: ImDraft): AppResult<ImMessage>
    suspend fun retry(clientMessageId: String): AppResult<ImMessage>

    suspend fun markRead(conversationId: String, upToSeq: Long): AppResult<Unit>
    suspend fun setTyping(conversationId: String, typing: Boolean)

    suspend fun update(messageId: String, content: ImContent): AppResult<ImMessage>
    suspend fun delete(messageId: String): AppResult<Unit>

    suspend fun connect(accountToken: String? = null): AppResult<Unit>
    suspend fun resync()
    fun close()
}
```

设计约束（照抄 `:core-auth` 的经验）：

- **不用 `sealed class` 做会持续加子类的错误**：`ImError` 是独立 sealed 层级，并提供单向 `ImError.toAppError()`；不把新子类塞进 `AppError`（会对消费方的穷尽 `when` 造成源码破坏，`apiCheck` 看不见——ADR 0012）。
- **可演化公开模型不直接用 `data class` 暴露主构造器**（`ImDraft`/`ImMessage`/`ImConversation`/`ImCapabilities`）：ADR 0018 指出给已发布的 `data class` 加构造参数会破坏 JVM 构造器与 `copy()` 的 ABI（被 `apiCheck` 拒绝）。下方代码用字段列表示意数据结构，**正式公开 API 实现必须采用普通 `class` + `Builder`（或 `@JvmOverloads` 工厂 + 手写 `equals/hashCode/toString`）**，未来加字段只增属性与 Builder setter，永不破 ABI。
- **`ImClient` 是接口，不是 `object`**：宿主可以包一层重试/日志；测试可以换成 `InMemoryImClient`。
- **`send` 返回 `AppResult<ImMessage>`，但语义是"已入本地 outbox"**，不是"已到 Slack"。真正的通道投递状态通过 `events` 的 `MessageUpdated` 推回来。这一点必须在 KDoc 里写死，否则 UI 会把"已排队"画成"已送达"。

### 4.2 核心模型

```kotlin
data class ImConversation(
    val id: String,
    val channelId: String,
    val kind: ImConversationKind,          // Direct / Group / Thread
    val title: String?,
    val participantIds: List<String>,
    val lastMessage: ImMessagePreview?,
    val unreadCount: Int,
    val lastSeq: Long,
    val capabilities: ImCapabilities,
    val updatedAtMillis: Long,
)

enum class ImConversationKind { Direct, Group, Thread }

data class ImMessage(
    val id: String,                        // 服务端 messageId
    val clientMessageId: String,           // 端上生成，幂等键
    val conversationId: String,
    val seq: Long,                         // 服务端会话内单调
    val sender: ImSender,                  // userId + deviceId + displayName + avatar
    val direction: ImDirection,            // Incoming / Outgoing
    val content: ImContent,
    val status: ImDeliveryStatus,
    val sentAtMillis: Long,
    val editedAtMillis: Long? = null,
    val deletedAtMillis: Long? = null,
    val replyTo: String? = null,
    val threadId: String? = null,
    val channelRef: ImChannelRef? = null,  // 仅诊断用，不暴露厂商原始 DTO
)

data class ImSender(
    val userId: String,
    val deviceId: String?,
    val displayName: String?,
    val avatarUrl: String?,
    val isExternal: Boolean = false,       // Slack/WhatsApp 侧没有我们账号的影子用户
)

enum class ImDirection { Incoming, Outgoing }
enum class ImDeliveryStatus { Draft, Sending, Sent, Delivered, Read, Failed }

sealed interface ImContent {
    data class Text(val text: String) : ImContent
    data class Markdown(val markdown: String) : ImContent
    data class Media(val items: List<ImMediaItem>, val caption: String? = null) : ImContent
    data class File(val name: String, val mimeType: String, val sizeBytes: Long, val attachmentId: String) : ImContent
    data class Location(val latitude: Double, val longitude: Double, val label: String? = null) : ImContent
    data class Card(val json: String) : ImContent
    data class Unsupported(val channelType: String, val rawJson: String) : ImContent
}
```

`ImContent.Unsupported` 是**必须**的：Slack 的 `message`  subtype、WhatsApp 的 interactive、飞书的卡片，v1 不可能全建模。收到不认识的就原样存、原样展示"暂不支持此消息类型"，**绝不丢**。

### 4.3 能力矩阵

```kotlin
data class ImCapabilities(
    val supportsEdit: Boolean,
    val supportsDeleteForEveryone: Boolean,
    val supportsThreads: Boolean,
    val supportsReactions: Boolean,
    val supportsReadReceipts: Boolean,
    val supportsTypingIndicator: Boolean,
    val supportsAttachments: Boolean,
    val supportsMarkdown: Boolean,
    val supportsMentions: Boolean,
    val supportsQuotedReply: Boolean,
    val requiresTemplateOutsideWindow: Boolean,
    val maxTextLength: Int,
    val maxAttachmentBytes: Long,
    val allowedMimeTypes: Set<String>,     // empty = no restriction known
)
```

| 能力 | Slack | WhatsApp Cloud | 飞书 |
|---|---|---|---|
| 编辑自己的消息 | ✅ `chat.update` | ❌ | ✅ `PATCH /im/v1/messages/{id}` |
| 撤回/删除 | ✅ `chat.delete`（自己的） | ❌（Cloud API 不支持撤回已发消息） | ✅ `DELETE`（撤回） |
| 线程 | ✅ `thread_ts` | ❌ | ✅（话题/回复，视版本） |
| 反应 | ✅ | ⚠️ 有限 | ✅ |
| 已读回执 | ❌ | ✅ statuses（注意乱序） | ✅（部分场景） |
| 正在输入 | ❌（bot 无） | ⚠️ 有限 | ⚠️ 视版本 |
| 附件 | ✅ 文件 API | ✅（16MB 量级，按类型） | ✅ |
| 富文本 | mrkdwn / Block Kit | 纯文本 + 少量格式 | 富文本 / 卡片 |
| 24h 窗口限制 | ❌ | ✅ 必须模板 | ❌ |
| 单条文本上限 | **≤ 3,500 字符安全**（>4,000 易被截断拆条；Block 3000/块） | 4096 字符 | 约 30k 字符（卡片另计） |

> 这些数字会随厂商 API 变化，**只放在服务端能力配置里**，客户端通过 `GET /v1/channels` 拿；不要把上限硬编码进 `:core-im`。

### 4.4 错误层级

```kotlin
sealed class ImError : Throwable() {
    class NotAuthenticated(cause: Throwable? = null) : ImError()
    class DeviceRevoked(val deviceId: String) : ImError()
    class SessionExpired(val sessionId: String?) : ImError()
    class Network(cause: Throwable? = null) : ImError()
    class RateLimited(val retryAfterMillis: Long) : ImError()
    class ChannelUnavailable(val channelId: String, val reason: String) : ImError()
    class UnsupportedContent(val channelId: String, val contentType: String) : ImError()
    class ContentTooLarge(val maxBytes: Long, val actualBytes: Long) : ImError()
    class Conflict(val serverMessageId: String) : ImError()
    class NotFound(val what: String) : ImError()
    class Protocol(val code: String, val detail: String? = null) : ImError()
    class Crypto(val reason: String, cause: Throwable? = null) : ImError()
    class Unknown(cause: Throwable? = null) : ImError()
}

fun ImError.toAppError(): AppError = when (this) { ... }   // 单向桥，不反向
```

服务端错误码到 `ImError` 的映射见 §6.8；`Crypto` 永远不把底层异常 message 直接透给 UI（可能含密钥 id/长度等诊断信息）。

### 4.5 三个状态机

**连接：**

```
Idle → Connecting → Connected
                 ↘ Reconnecting(attempt, delay) → Connecting
                 ↘ Failed(error)                  // 不可重试：DeviceRevoked / Protocol
```

**outbox（每条消息）：**

```
Draft → Sending → Sent → Delivered → Read
          ↘ Failed(retryable)  --retry()--> Sending
          ↘ Failed(fatal)      --用户看到"发送失败"-->
```

**同步（区分 `messageSeq` 与 `syncSeq`）：**

```
Bootstrap → Streaming(lastSyncSeq per conversation)
          ↘ GapDetected → Resync(conversationId, fromSyncSeq) → Streaming
          ↘ ResyncRequired(server) → Bootstrap
```

规则：

- `Sending` 超时**不等于失败**：服务端可能已经收下并投给外部通道。客户端只能带同一个 `clientMessageId` 重试，由服务端幂等返回原结果。
- **区分消息序 `messageSeq` 与事件同步序 `syncSeq`**：新增消息、编辑、撤回、反应都追加一条单调递增的 `syncSeq` 事件（`conversation_events` 表）。离线设备上线按 `afterSyncSeq` 同步，绝不会漏掉历史消息的编辑或撤回。
- **投递状态单调推进**：`Draft < Sending < Sent < Delivered < Read`，禁止低状态覆盖高状态（例如 WhatsApp 经常先推 `read` 再推 `delivered`）。
- **只 ack 连续最高水位 `contiguousSyncSeq`**：若收到 `syncSeq=10` 与 `syncSeq=12`（缺 `11`），可以暂存 `12` 并立刻触发 `resync(fromSyncSeq=11)`，但**绝不能对 `12` 发 `ack`**，否则服务端将水位推至 `12` 导致 `11` 永久丢失。
- `DeviceRevoked`/`SessionExpired`：停止自动重连，清空会话态，要求重新登录（`SessionExpired` 可以先尝试一次 re-handshake）。

### 4.6 协程与线程

- `ImClient` 的所有 `suspend` 函数在调用方协程上执行；内部 I/O 切到注入的 `ioDispatcher`（默认 `Dispatchers.IO`）。
- `messages`/`conversations` 返回 `Flow`，由 `ImStore` 的 `StateFlow`/SQLite 观察者驱动（**Store as Single Source of Truth**）；**不**在每次 `collect` 时打网络。
- **主链不经 UI `SharedFlow`**：入站消息路径严格为 `Transport → 解封 → 写 ImStore → 回连续 contiguousSyncSeq ack`，UI 直接观察 `ImStore` 的数据库 `Flow`；`events`（`SharedFlow(replay = 0, extraBufferCapacity = 64)`）仅分发瞬态非持久信号（typing、连接态、Toast 级告警），避免 UI 消费慢导致 `SharedFlow` 溢出丢消息。
- 不允许在 `ImClient` 的公开 API 里暴露 `CoroutineScope` 参数；宿主不需要知道 engine 的 scope。

### 4.7 本地存储 SPI

```kotlin
interface ImStore {
    suspend fun upsertConversations(items: List<ImConversation>)
    suspend fun conversations(): List<ImConversation>
    suspend fun conversation(id: String): ImConversation?

    suspend fun upsertMessages(items: List<ImMessage>)
    suspend fun messages(conversationId: String, beforeSeq: Long?, limit: Int): List<ImMessage>
    suspend fun messageByClientId(clientMessageId: String): ImMessage?
    suspend fun lastSyncSeq(conversationId: String): Long

    suspend fun enqueue(draft: ImDraft)
    suspend fun pendingOutbox(limit: Int): List<ImDraft>
    suspend fun markSending(clientMessageId: String)
    suspend fun markSent(clientMessageId: String, message: ImMessage)
    suspend fun markFailed(clientMessageId: String, error: ImError)

    suspend fun clear()   // 登出 / 设备撤销（同时销毁本地静态存储密钥 LSK）
}
```

- `:core-im` 自带 `InMemoryImStore`（preview / 测试 / demo，语义与 `InMemoryAuthRepository` 同级别：能用，但不是生产持久化）。
- 生产持久化 v1 由宿主实现，或等 `:im-store-sqlite`。**诚实说明**：没有持久化 store 时，冷启动会重新从服务端/中转层拉历史；功能正确但离线体验差。
- **传输密钥 `DSK` 与本地静态存储密钥 `LSK` 严格解耦（修复 v0.1 矛盾）**：
  - `DSK` 只在内存、冷启动即销毁，**绝不能**把 `DSK` 包裹的 `sealed` 当本地离线缓存（重启后会永远解不开）。
  - `:im-store-sqlite` 内部使用由 Android Keystore / iOS Keychain 持久化保护的 **AES-256-GCM 本地静态密钥 `LSK`**，在落盘前加密 `content`/附件索引、读出时解密；`ImStore` 公开接口仍收发领域模型 `ImMessage`。
  - 登出或 `DeviceRevoked` 时，先删除 Keystore/Keychain 中的 `LSK` 密钥别名（密码学擦除）再清库。若宿主自定义明文 `ImStore`，必须在 README 里写明削弱了 §1.4 的设备丢失防护。

---

## 5. 加密设计

### 5.1 "E2EE" 的三个级别，以及各自的副作用

你说的流程是：

```
端上加密 → 服务端解密 → 服务端再加密 → 另一端解密
```

这里必须先拆清楚"端到端"的**另一端是谁**，否则"要不要 E2EE"会变成一个没有答案的问题：

| 级别 | 谁能读明文 | 和 Slack/WhatsApp/飞书共存 | 复杂度 | 适用 |
|---|---|---|---|---|
| **L1 只靠 TLS** | 服务端 + 厂商 + TLS 终止点 | ✅ | 低 | 不推荐（本地缓存/日志裸奔） |
| **L2 服务端作为端点的信封加密（推荐 v1）** | 服务端（投递时瞬态解密）；Slack/WhatsApp/飞书只看到密文 | ✅ | 中 | 你现在这个方案；服务端要处理/回复，所以它必须是端点 |
| **L3 服务器盲的 E2EE（严格 E2EE）** | 只有终端用户；服务端只路由密文 | ❌ 外部通道 | 高（MLS/双棘轮） | 原生用户 ↔ 原生用户，Phase 6 独立立项 |

**你现在的方案是 L2**：Slack 只是管道，Slack 看不到明文；但你的服务端要解密后处理并回复，所以它**必然**能看到明文。L2 不是"服务端也读不到"，而是"Slack 和链路上的中间人读不到"。

#### L2 的副作用（推荐接受）

1. **服务端是明文信任锚**：被攻破/内鬼/越权查询会暴露正文。缓解：KMS/HSM、最小权限、访问审计、默认只存密文 + KMS 包裹的 CEK、投递时瞬态解密。
2. **产品文案不能写"端到端加密"**：只能说"设备与服务之间加密，服务端投递时解密"。写 E2EE 就是虚假宣传。
3. **密钥轮换相对容易**：服务端能重包 CEK，离线设备也能补；不需要客户端在线参与。
4. **可以接外部通道**：Slack/WhatsApp/飞书需要明文，L2 的服务端能解密后投递；L3 做不到。

#### L3 的副作用（如果真的要"服务端也看不到"）

1. **服务端内容能力全部关闭**：搜索、内容审核、反垃圾、AI 摘要、翻译、富推送预览、分析、客服排查都做不了（或只能做元数据级）。
2. **不能桥接 Slack/WhatsApp/飞书**：这些平台按设计要明文；L3 只能原生用户 ↔ 原生用户。你现在把 Slack 当管道可以，但只要 Slack 用户参与会话，他们就在 E2EE 边界之外。
3. **密钥管理复杂度爆炸**：多设备、群组密钥、轮换、撤销、恢复、前向保密/后向保密，必须用 **MLS（RFC 9420）或 Signal 双棘轮**；手写 ratchet 基本必然出错。工程量是月级，且要外部密码学评审。
4. **元数据仍然泄露**：服务端/Slack 仍知道谁在什么时候和谁说话、消息大小、频率；E2EE 不藏元数据。
5. **附件不能服务端扫描**：恶意软件/CSAM/合规扫描做不了；大附件只能端上解密。
6. **推送不能带正文**：iOS 通知扩展要拿持久化的密钥才能解密预览；Android 后台限制更多。v1 只能"新消息"通用通知。
7. **搜索只能端上做**：服务端全文搜索不可能（除非上可搜索加密，复杂度更高）。
8. **密钥丢失 = 历史丢失**：服务端不能恢复；换设备/重装要靠密钥备份/恢复码，用户体验差。
9. **合规/取证困难**：eDiscovery、合法拦截、滥用举报、数据删除证明都变难；部分司法辖区要求服务商有能力解密。
10. **删除是"尽力而为"**：接收方可以保留副本；不能保证远端删除。
11. **离线设备/轮换更麻烦**：服务端不能重包 CEK；发送方或 MLS epoch 必须处理离线成员，否则漏消息。
12. **客服/排障变难**：看不到正文，只能靠用户主动导出日志。
13. **互操作边界**：外部通道用户永远在边界外；跨通道群聊做不了端到端。

**结论**：如果你的目标是"Slack 看不到消息内容"，**L2 就够了**，副作用可控；如果你的目标是"连我们自己的服务端也不能读"，那 Slack 只能当纯管道、不能有外部用户参与，而且要从 MLS 开始，不要手写。建议 v1 做 L2，把 L3 留给原生用户之间的 Phase 6。

### 5.2 密钥层级

```
Root Key (offline P-256, 公钥硬编码预置在 app)
 └─ 签发 Signed Keyset（含 SIK 列表 + 单调 version），防止 MITM 替换服务端公钥

SIK (server identity, P-256, HSM/KMS)
 └─ 签握手 transcript；公钥通过 Root 签名的 Signed Keyset 下发，支持 keyId 轮换

DIK (device identity, P-256, Keystore / Secure Enclave)
 └─ 签握手 transcript；公钥在设备注册时登记；可撤销

EphC / EphS (per-session ephemeral P-256)
 └─ ECDH → Z → HKDF → 双向独立密钥：
      ├─ DSK_c2s (32B, 只在内存，端 → 服方向包裹 CEK)
      └─ DSK_s2c (32B, 只在内存，服 → 端方向包裹 CEK)

CEK (per-message random 32B)
 └─ AES-256-GCM 加密正文；传输时被 DSK_c2s / DSK_s2c 包裹，服务端落库用内存轮换 KEK 包裹

KEK (server data-encryption key, 32B, 按天/周轮换，由 KMS 生成并托管)
 └─ 服务端内存缓存，用于包裹每条消息的 CEK，避免每条消息直调 KMS API

LSK (local storage key, 32B, 持久化在 Android Keystore / iOS Keychain)
 └─ 与 DSK 完全解耦，负责本地 ImStore 密文落盘，保证冷启动离线可读

FK (per-attachment random 32B)
 └─ 分块 AES-256-GCM（IMA1 帧）加密附件；被消息 CEK 包裹放进 media-manifest
```

为什么用 **P-256** 而不是 X25519：iOS Secure Enclave 只支持 P-256（CryptoKit 的 `SecureEnclave.P256.KeyAgreement`），Android Keystore 的 EC key agreement 也是 P-256；选 X25519 会让硬件密钥在 iOS 上直接不可用。AES-256-GCM + HKDF-SHA256 两端都有原生实现。

### 5.3 设备注册与会话握手

**注册（只做一次，复用 ADR 0014 的 enrollment）**

1. 用户已通过 `:core-auth` 登录，拿到 account token（Firebase ID token）。
2. 端上生成/取出 DIK（P-256，私钥不可导出）。
3. `POST /im/v1/devices`，带 `{platform, dikPublicKey, rsaWrapPublicKey?, appVersion, pushToken?}` + `Authorization: Bearer <accountToken>`。
4. 服务端返回 `{deviceId, signedKeyset, deviceToken, deviceTokenExpiresAt}`。**客户端必须用预置离线 Root 公钥验签 `signedKeyset` 且校验 `version` 单调递增后，才可采纳其中的 SIK 公钥，绝不直接信任未签名公钥。**
5. 如果 `:core-security` 已经落地，这一步直接复用它的设备记录和 `K_sign`/`K_enc` 派生；IM 只多存一个"该设备允许 IM"的标记。**不要造第二套设备注册**。

**会话握手（每次冷启动 / token 刷新 / 24h）**

```
C→S  POST /im/v1/sessions
     Authorization: Bearer <deviceToken>          # 强校验 token.deviceId == body.deviceId
     {
       "deviceId": "...",
       "serverKeyId": "sik_...",
       "clientEphPub": "<base64 P-256>",          # RSA 回退模式为空串 ""
       "clientNonce": "<base64 16B>",
       "clientTimestamp": 1733310000123,
       "keyAgreement": "ECDH_P256" | "RSA_OAEP_SHA256",
       "dikSignature": "<base64>"
     }

     # 服务端必须先校验 |now - clientTimestamp| <= 300s，再用 Redis SET NX EX 600
     # 对 im:hs:{deviceId}:{clientNonce} 去重防重放，再验 dikSignature：
     dikSignature = Sign_DIK(
       "IM-SESSION-V2\0" || lp(hostId) || lp(deviceId) || lp(keyAgreement)
       || lp(clientEphPub) || lp(clientNonce)
       || lp(serverKeyId) || u64(clientTimestamp)
     )

S→C  200
     {
       "sessionId": "...",
       "dskId": 42,                               # u32 单调递增
       "serverKeyId": "sik_...",
       "keyAgreement": "ECDH_P256" | "RSA_OAEP_SHA256",
       "serverEphPub": "<base64>",                # ECDH 模式必填；RSA 模式为空串 ""
       "wrappedMasterSecret": "<base64>",         # RSA 模式必填（RSA-OAEP 包裹 32B 随机 Z）；ECDH 模式为空串 ""
       "serverNonce": "<base64 16B>",
       "serverTimestamp": 1733310000456,
       "expiresAt": 1733313600000,
       "serverSignature": "<base64>"
     }

     # serverSignature 必须完整覆盖协商算法、dskId、expiresAt 与密钥材料（防止降级、篡改期限与 RSA 密钥注入）
     serverSignature = Sign_SIK(
       "IM-SESSION-V2-SERVER\0" || lp(hostId) || lp(sessionId) || u32(dskId) || lp(deviceId)
       || lp(serverKeyId) || lp(keyAgreement)
       || lp(clientEphPub) || lp(serverEphPub) || lp(wrappedMasterSecret)
       || lp(clientNonce) || lp(serverNonce)
       || u64(serverTimestamp) || u64(expiresAt)
     )
```

客户端**先验 `serverSignature`（使用通过 Root 验签的 `serverKeyId` 对应 SIK 公钥），确认 `keyAgreement` 与请求一致、未降级后，再派生双方向 DSK**；验不过立刻 `ImError.Protocol`/`Crypto`，绝不降级。

**双方向 DSK 派生（修复 v0.1 共用单把 DSK 导致的 GCM Nonce 碰撞与反射攻击）：**

```
Z       = ECDH(clientEphPriv, serverEphPub)          # 或 RSA-OAEP 解出的 32B master secret
salt    = SHA-256(transcript)                        # transcript = 服务端签名覆盖的完整规范化字节
DSK_c2s = HKDF-SHA256(
            ikm  = Z,
            salt = salt,
            info = "im/dsk/c2s/v1" || lp(deviceId) || lp(sessionId) || u32(dskId),
            L    = 32
          )
DSK_s2c = HKDF-SHA256(
            ikm  = Z,
            salt = salt,
            info = "im/dsk/s2c/v1" || lp(deviceId) || lp(sessionId) || u32(dskId),
            L    = 32
          )
```

- **Nonce 生成规则**：每方向各自用随机 `4B salt`（握手后本地内存生成一次）+ `8B 内存单调递增计数器 AtomicLong` 组成 12 字节 `nonce_wrap`。因 DSK 只在内存、进程重启必重握手，单方向内存递增计数器保证 **0 碰撞** 且不需要持久化计数。
- **API 24–30 的回退**：Android Keystore 在 API 31 才有 `PURPOSE_AGREE_KEY`。API 24–30 由服务端生成 32B 随机 `Z`，用设备注册时登记的 RSA-2048-OAEP 公钥包裹为 `wrappedMasterSecret` 下发，且 `wrappedMasterSecret` 完整进入 `serverSignature` 防止 MITM 替换；客户端用 Keystore `PURPOSE_DECRYPT` 解出 `Z` 后走相同的 HKDF 派生出 `DSK_c2s` / `DSK_s2c`。**这个分叉只存在于 `ImKeyAgreement` 实现里，不污染 `IME1`。**

**DSK 生命周期：**

- 只在内存；进程死即丢，冷启动重新握手。
- 24h 或 2^20 条消息或 token 刷新时轮换；新旧 DSK 允许并存一个短窗口（服务端保留上一把用于解密在途信封）。
- 登出 / 设备撤销：`DELETE /im/v1/devices/{id}` → 服务端删 DSK；客户端先 `cancelAndJoin` 业务协程、清除内存 DSK、销毁 Keystore `LSK` 别名再清 `ImStore`。
- 不在 `SharedPreferences`/`UserDefaults` 里持久化 DSK。需要后台解密（推送扩展）时，用 Keystore/Keychain 包一层短期 key，Phase 5 再设计。

#### 5.3.1 无公网 HTTPS 时的异步控制通道握手（Firebase / Slack transport）

Firebase transport（§7.6）和 Slack transport（§7.3.1）下 app 没有 `POST /v1/sessions` 可调，设备注册与 DSK 握手走**异步控制通道**（Firebase 走 `/im_users/{uid}/handshake/{nonce}`；Slack 走专用控制频道 `#im-control`），消息是**明文签名 JSON**（只含公钥/nonce/签名，不含正文），**遵循与 §5.3 完全相同的签名覆盖范围与双方向 `DSK_c2s`/`DSK_s2c` 派生规则**：

```json
{
  "type": "im.control.v1",
  "op": "device.register" | "device.registered" | "session.request" | "session.response" | "session.expired" | "device.rotate" | "device.revoke" | "sync.pull" | "sync.page",
  "deviceId": "dev_...",
  "targetDeviceId": "dev_...",
  "nonce": "base64 16B",
  "ts": 1733310000123,
  "body": { },
  "sig": "base64"
}
```

- **历史拉取与补洞（`sync.pull` / `sync.page`）**：无公网 REST 时，重装 App 或中转站历史过期/GC 后，客户端发 DIK 签名的 `sync.pull`（`{cid, beforeSeq?, afterSyncSeq?, limit}`），服务端从权威库取密文并用当前活跃 `DSK_s2c` 实时包裹后返回 `sync.page`（或直接顺序写入 `s2c`），确保服务端权威历史可达。

- **签名与防重放**：
  - `device.*`/`session.request` 用 **DIK** 签 `op || deviceId || nonce || u64(ts) || canonical(body)`（含 `keyAgreement`）；
  - `session.response`/`device.registered`/`session.expired` 用 **SIK** 签（必须覆盖 `dskId`、`expiresAt`、`keyAgreement`、`serverEphPub`/`wrappedMasterSecret` 及对应请求的 `clientNonce`）；
  - 服务端严格校验 `|now - ts| <= 300s` 并对 `(deviceId, nonce)` 去重防重放。
- **身份绑定**：
  - **Firebase transport（推荐）**：Firebase Security Rules 保证写入 `/im_users/{uid}/handshake/...` 的主体就是经 Firebase Auth 认证的 `{uid}`，服务端直接可信绑定 `(uid, deviceId, dikPub)`，零额外 token 暴露。
  - **Slack B1 user token**：Slack 事件里的 `(team_id, user)` 为平台权威身份。
  - **Slack B2 bot token（仅个人私有 Workspace 自用）**：所有消息均显示为同一 bot；个人单用户可凭 `(teamId, controlChannelId)` 简化，多用户场景必须附带一次性短时 enrollment proof，且严禁把长期账号 token 放进 Slack 明文。
- **失败处理（控制通道上的"401"）**：
  - 服务端解不开（未知 `dskId`、重启丢失 DSK、AAD 不匹配）→ 经控制通道回 `session.expired`（SIK 签，指定 `targetDeviceId`）；
  - app 收到 `session.expired` → 重跑 `session.request` 拿新 `dskId` 与新 `DSK_c2s`/`DSK_s2c`；在途未确认消息按新 `DSK_c2s` 重封后重试；
  - 控制消息不进 `IME1`、不进 `ImStore` 消息表；单独 `control_events` 表按 `nonce` 去重。

### 5.4 信封格式 `IME1`（normative）

传输层是 JSON（Retrofit / kotlinx.serialization / Firebase / Slack 外层通用），**所有参与 AAD 的路由字段必须显式随信封原样传输**（禁止丢失或被服务端 `ts` 覆盖），加密容器是二进制放在 `sealed` 字段里 base64：

```json
{
  "v": 1,
  "dir": "c2s",
  "id": "msg_01J...",
  "cid": "conv_01J...",
  "cmid": "cli_01J...",
  "from": { "uid": "usr_...", "did": "dev_..." },
  "to_did": "dev_...",
  "origin": 0,
  "seq": 1042,
  "sync_seq": 2088,
  "client_sent_at": 1733310000123,
  "server_ts": 1733310000456,
  "kind": "text",
  "reply_to": null,
  "thread_id": null,
  "edit_target_id": null,
  "edit_version": 0,
  "attachment_manifest_hash": null,
  "sealed": "SU1FMQEBAQ...base64..."
}
```

- 服务端只需外层 JSON 即可路由、去重、排序、鉴权；`dir`（`"c2s" | "s2c"`）和 `to_did` 专门解决 Firebase / Slack 双向通道下的路由过滤与防回环；
- `id`/`seq`/`sync_seq`/`server_ts` 由服务端分配，**不在 AAD 里**；`client_sent_at`、`edit_target_id`、`edit_version`、`attachment_manifest_hash`、`origin` **在 AAD 里且必须原样保留**；
- 网关解封后必须强校验 `routing.kind` 与 `IME1.header.contentType` 一致，不匹配直接拒绝 `PAYLOAD_INVALID`。

**`sealed` 内部布局（大端）：**

| Off | Len | 字段 | 说明 |
|---|---|---|---|
| 0 | 4 | `magic` | `"IME1"` ASCII |
| 4 | 1 | `formatVersion` | v1 = 1；未知版本 `UnsupportedFormatVersion` |
| 5 | 1 | `contentCipher` | 1 = AES-256-GCM |
| 6 | 1 | `keyWrapCipher` | 1 = AES-256-GCM |
| 7 | 1 | `kdf` | 1 = HKDF-SHA256 |
| 8 | 2 | `headerLength` | 从 byte 0 到 ciphertext 起点；读方按此跳转，不按结构体大小推算 |
| 10 | 1 | `contentType` | 1=text/utf8, 2=markdown, 3=media-manifest, 4=file-manifest, 5=card-json, 6=receipt, 7=system |
| 11 | 1 | `flags` | bit0 压缩（v1 拒绝），bit1 有附件，bit2 是编辑，**bit3 `origin`（0=客户端设备发，1=服务端/外部通道代发）** |
| 12 | 4 | `dskId` | 包裹 CEK 的 DSK id（服务端按 `(deviceId, dskId)` 查；下发给目标设备时重写为目标设备的 `dskId`） |
| 16 | 1 | `nonceLength` | 12 |
| 17 | 1 | `wrappedKeyLength` | 60（12 nonce + 32 CEK + 16 tag） |
| 18 | 4 | `payloadLength` | 明文字节数 = 密文字节数（GCM） |
| 22 | 12 | `contentNonce` | 正文 AES-GCM 的 96-bit nonce |
| 34 | 60 | `wrappedKey` | `nonce_wrap(12) || enc(CEK)(32) || tag(16)` |
| 94 | N | `ciphertext` | N = payloadLength |
| 94+N | 16 | `contentTag` | 正文 GCM tag |

固定头 = 94 字节；`headerLength` v1 = 94。读方必须校验 `22 + nonceLength + wrappedKeyLength <= headerLength <= 4096`（v1 即 **`94 <= headerLength <= 4096`**，修复 v0.1 下界 `62` 越界缺陷）以及 `payloadLength <= maxEnvelopeBytes`，否则 `HeaderCorrupted`。未知 `contentCipher`/`keyWrapCipher`/`kdf` 一律 `UnsupportedAlgorithm(field, value)`，**不回落**（照抄 SBK1 的规则）。

**算法注册表：** 新增算法 id 不需要 bump `formatVersion`；改变字段语义/布局才 bump。服务端通过 `GET /v1/config`（或控制通道）下发 `minSupportedFormatVersion`，太老的客户端返回 `CLIENT_UPGRADE_REQUIRED`。

### 5.5 AAD 与 `AAD_wrap` 规范化

**不要用 JSON 做 AAD。** 键顺序、空白、数字格式、Unicode 归一化每一项都能让两端算出不同字节。正文 `AAD` 与密钥包裹 `AAD_wrap` 均采用固定顺序长度前缀二进制编码，由三端（Android / iOS / server）共同通过 fixtures 锁死：

```
# 1) 正文 AEAD 的 AAD（覆盖 IME1 算法族头 + 路由语义字段 + origin）
AAD = "IME1-AAD\0"
   || u8(formatVersion)
   || u8(contentCipher)
   || u8(kdf)
   || u8(contentType)
   || u8(flags)                              # 含 bit3 origin
   || lp(conversationId)
   || lp(clientMessageId)                    # origin=1 时填服务端确定的 externalEventId / serverMsgId
   || lp(senderUserId)
   || lp(senderDeviceId)                     # origin=1（外部/系统消息）时固定为空串 ""
   || u64(clientSentAtMillis)
   || lp(replyToMessageId ?: "")
   || lp(threadId ?: "")
   || lp(editTargetMessageId ?: "")
   || u32(editVersion)
   || lp(attachmentManifestHash ?: "")

# 2) CEK 包裹 AEAD 的 AAD_wrap（防跨设备、跨方向、跨会话、跨消息 Key Swap）
AAD_wrap = "IME1-WRAP\0"
        || u8(formatVersion)
        || u8(keyWrapCipher)
        || u32(dskId)
        || u8(direction)                     # 1 = c2s (DSK_c2s), 2 = s2c (DSK_s2c)
        || lp(targetDeviceId)                # c2s 时为发送方 deviceId；s2c 时为接收方 deviceId
        || lp(sessionId)
        || lp(conversationId)
        || lp(clientMessageId)

lp(x)     = u32_be(byteLength(x)) || utf8(x)
lp(bytes) = u32_be(bytes.size)    || bytes   # 二进制字段不做 UTF-8
```

**信任边界（必须写进协议文档）：** `messageId`/`seq`/`syncSeq`/`server_ts` 由服务端分配，不在 AAD 里，因此由 TLS + 服务端行为保证；服务端本来就能看到明文，所以这不是新增攻击面，而是把"服务端可改路由元数据"明说出来。客户端不要基于 `messageId` 做安全判断，只用于去重/排序。

**附件：** `attachmentManifestHash = SHA-256(按 attachmentId 排序的 manifest 字节)`，明文传在路由 JSON 的 `attachment_manifest_hash` 中并参与正文 AAD，解密完成后接收方核对解密出的 `media-manifest` 哈希是否与之相等，防止"换掉附件列表但正文不动"。

### 5.6 多设备 fan-out 与服务端双层信封（修复预包裹作废 & KMS 瓶颈）

> **v1 单设备，先跳过本节**：服务端只包给唯一的 active 设备。本节保留给 Phase 4 多设备（CK/每设备包裹）。不要为了“以后可能多设备”提前实现。

发送方设备：

1. 生成随机 32B `CEK`。
2. `ciphertext = AES-GCM(CEK, contentNonce, plaintext, AAD)`。
3. `wrappedKey = AES-GCM(DSK_c2s, nonce_wrap, CEK, AAD_wrap(dir=c2s))`。
4. 拼装 `IME1` 并发出 `{routing, sealed}`。

服务端：

1. 用 `(senderDeviceId, dskId)` 查 `DSK_c2s`，以 `AAD_wrap(dir=c2s)` 解出 `CEK`。
2. 用外层路由字段重建 `AAD`，校验 `routing.kind == header.contentType`，GCM 解密验证通过。
3. 计算防重放/冲突比对指纹 `payload_mac = HMAC-SHA256(server_idempotency_key, cid || kind || plaintext)`。
4. 生成 `messageId`/`seq`/`syncSeq`，用服务端**内存缓存的轮换 KEK**（由 KMS 生成与托管，按天/周轮换）包裹 `CEK` 得 `cek_wrapped_by_kek`，落库：`messages` 只存**不含设备专属头的密文负载**（`header_common + contentNonce + ciphertext + contentTag`）+ `cek_wrapped_by_kek` + `kek_id` + `payload_mac`；同时追加一条 `conversation_events(sync_seq, ...)`。
5. **实时按设备重包（不预存 `device_envelopes.wrapped_key`）**：推送给每个在线接收设备（或设备重连/拉历史时），网关在内存中用缓存的 KEK 解出 `CEK`，立刻用目标设备当前活跃的 `DSK_s2c` 包出 `wrappedKey`（新 `nonce_wrap`、`AAD_wrap(dir=s2c)`），并**同步写入该目标设备的 `dskId`（`sealed[12..16)`）** 拼出完整 `IME1` 下发（AES-GCM 包 32 字节耗时 < 1μs）。

为什么不预写 `device_envelopes.wrapped_key` 且不每条消息直调 KMS：
- `DSK` 只在内存，离线设备冷启动重握手后 `dskId` 必变，提前预写的 `wrapped_key` 全都会作废导致解密失败；
- 改用“KMS 管本地轮换 KEK + 实时 `DSK_s2c` 重包”，既把 KMS 调用量从 `O(消息数×设备数)` 降到 `O(实例数/天)`，又消灭了 `device_envelopes` 存储膨胀和旧 `dskId` 解不开的竞态 Bug。

### 5.7 附件加密（独立 `IMA1` 分块帧，修复 `chunkAAD` 死锁）

- 每个附件生成随机 `FK`（32B），`FK` 以及**明文分块/整文件 SHA-256** 一起放进消息正文的 `media-manifest`（由 `CEK` 加密），绝不把明文哈希暴露给传输层或服务端。
- 分块加密：`chunkSize = 256 KiB`，每块采用独立的轻量二进制帧 **`IMA1`**（不再硬套含 `wrappedKey` 的 94B `IME1`）：
  ```
  IMA1 帧 = "IMA1"(4) || ver(1=1) || chunkIndex(4) || totalChunks(4) || isLast(1)
            || nonce(12) || cipherLen(4) || ciphertext(N) || tag(16)
  ```
- 每块加密为 `AES-GCM(FK, nonce = 4B salt || 8B chunkIndex, plaintextChunk, chunkAAD)`，其中：
  ```
  chunkAAD = "IMA1-CHUNK\0" || u8(1) || lp(attachmentId)
          || u32(chunkIndex) || u32(totalChunks) || u8(isLast)
  ```
  （已删除 v0.1 中导致解密死锁和明文指纹泄露的 `sha256(plaintextChunk)`——AES-GCM Tag 已提供完整的 128-bit 认证。）
- 上传：`POST /v1/attachments`（或 Firebase Storage）拿 presigned URL → `PUT` `IMA1` 密文分块 → 服务端校验**密文 `ciphertext_sha256`** 与块完整性 → 消息里引用 `attachmentId`。
- 服务端向 Slack/WhatsApp/飞书投递时，用 `cek_wrapped_by_kek` 解出 `CEK` → `FK` → 解密 `IMA1` 分块并核对 manifest 明文哈希 → 按厂商要求上传（Slack `files.getUploadURLExternal`、WhatsApp media upload、飞书文件上传）。
- 下载：客户端拉取 `IMA1` 密文分块 → 本地解密并核对 manifest 中的明文哈希 → 用本地 `LSK` 加密或原子写入 `:core-files` blob 目录。

**大小限制**：由服务端按通道能力校验，客户端提前用 `ImCapabilities.maxAttachmentBytes` 拦；不要等上传到一半才报错。

### 5.8 轮换、撤销、重放

#### 5.8.1 轮换周期与机制

| 对象 | 周期 | 触发 | 无感知？ | 旧材料保留 | 失败处理 |
|---|---|---|---|---|---|
| **DSK（`c2s`/`s2c`）** | 每会话 / 24h / 2^20 条 | 冷启动、token 刷新、服务端下发 | ✅ | 上一把 ≥ 10 分钟；重连后实时用新 `DSK_s2c` 重包 | 自动 re-handshake 一次；再失败 → `SessionExpired` |
| **CEK / FK** | 每条消息 / 每个附件 | 每次发送/编辑/上传 | ✅ | 不需要 | 直接失败 |
| **KEK（服务端）** | 7–30 天 | 服务端 KMS 定时任务 | ✅ | 保留历史 `kek_id` 供读旧历史 | 回退上一 `kek_id` 并告警 |
| **LSK（端上本地）** | 随登出/设备撤销销毁 | 登出 / `DeviceRevoked` | ✅ | 不保留（立即密码学擦除） | 清库重建 |
| **DIK** | 90 天 / 设备重装 | 定时 + 启动检查 | 在线 ✅；离线则下次连上再转 | 旧公钥保留 30 天验签 | 旧 DIK 签新 DIK（proof of possession）；失败要求重新登录 |
| **SIK** | 6–12 个月 | 服务端运维（Root 签发新 Signed Keyset） | ✅ | 新旧两把并存 ≥ 2 个客户端版本周期 | `GET /v1/keys`（或控制通道）拉 Signed Keyset，Root 验签失败绝不采纳 |
| **Slack bot/webhook** | 30–90 天 | 运维 | B2 需发版/远程下线；Firebase 无需此项 | 新旧重叠 24h | B2 撤销旧 app；推荐使用 Firebase 避免静态全局 token |
| **deviceToken** | 1h | 过期前刷新 | ✅ | 旧 token 宽限 5 分钟 | 401 → 刷新 → 重试一次 |

#### 5.8.2 "无感知"的四个前提

1. **`keyId` 贯穿**：每个握手/信封都带 `keyId`/`dskId`/`kek_id`；按 id 查，不按"当前 key"猜。客户端用预置离线 Root 公钥验签 `Signed Keyset` 后再按 `serverKeyId` 选 SIK 公钥。
2. **重叠窗口**：新旧密钥并存；加密用新、解密接受旧；窗口 ≥ 最大离线时间（建议 30 天，或按产品的离线策略）。
3. **实时重包而非预包/重加密**：服务端用内存缓存的 KEK 解出 CEK，下发时用设备当前活跃 `DSK_s2c` 实时包 60 字节 `wrappedKey` + 更新 `dskId`，正文不动；附件同理。
4. **幂等重握手**：同一 `deviceId` 的 re-handshake 不产生重复会话；旧 `sessionId` 可在宽限期内继续解在途信封；`dskId` 单调递增。

#### 5.8.3 轮换时的消息流

- **DSK**：客户端握手拿新 `dskId` 与新 `DSK_c2s`/`DSK_s2c`；旧 DSK 保留 ≥10 分钟用于解在途；服务端补发未投递消息时自动用新 `DSK_s2c` 实时重包。**用户无感知。**
- **DIK**：客户端生成新 DIK → `POST /devices/{id}/rotate`（或控制通道 `device.rotate`），body `{newDikPub, signedByOldDik, signedByNewDik}`；服务端验双签后挂新公钥，旧公钥保留 30 天。
- **SIK**：服务端由离线 Root 私钥签发新版本 `Signed Keyset`；客户端预取并校验 `Root 签名 + version 单调递增` 后缓存；两个客户端版本周期后下线旧 SIK。
- **传输凭证**：Firebase transport 使用 per-user Firebase ID Token，由 `:auth-firebase` 自动 1h 无感刷新，零人工轮换负担；Slack B3 webhook 需双 URL 并行 24h 切换；Slack B2 仅限个人自用。

#### 5.8.4 撤销与重放

| 事件 | 动作 |
|---|---|
| 登出 | `ImStore.clear()`；服务端删 session；不删历史密文（换设备后可重新拉） |
| 设备丢失 | `DELETE /devices/{id}` 撤销 DIK；删该设备 DSK 和 `device_cursors` |
| 重放旧信封 | 服务端按 `(deviceId, clientMessageId)` 幂等；客户端按 `messageId` + `seq` 去重；`seq <= lastSeq` 的非编辑/删除事件丢弃 |
| 降级攻击 | 未知 `formatVersion`/算法 id 直接失败；`minSupportedFormatVersion` 服务端强制 |
| 时钟偏移 | 握手 transcript 带 timestamp；服务端 ±5 分钟窗口；客户端用 `X-Server-Time` 校准，不用 `System.currentTimeMillis()` 直接判新鲜度 |

#### 5.8.5 L3（服务器盲 E2EE）下的轮换为什么难

L2 的"无感知轮换"靠的是**服务端能重包 CEK**。L3 里服务端拿不到 CEK，轮换只能靠：

- MLS 的 epoch 轮换 + Welcome 消息（新成员/离线成员）；
- 或双棘轮的下一条消息携带新公钥（离线设备可能错过）；
- 离线超过 epoch 保留期的设备需要走"重新初始化"流程。

这就是为什么 L2 的轮换可以做得很顺，L3 的轮换是协议级工程。**不要把 L2 的轮换代码直接套到 L3 上。**

### 5.9 密码学边界与不要手写的东西

- **可以手写**：`IME1` 容器、AAD 规范化、HKDF 调用、AES-GCM 调用、nonce 管理、分块帧。这些是"把标准原语按固定格式拼起来"，`backupkit`/`logkit` 已经证明这套可测、可跨端锁。
- **不要手写**：任何 ratchet / 双棘轮 / MLS。如果 Phase 6 要做 E2EE，选一个经过审计的 MLS 实现，或者直接用 Signal 协议库；自己写必然在前向保密/后向保密/乱序处理上出错。
- **不要自己实现 P-256 曲线运算**。用 Keystore/Secure Enclave/CryptoKit/JCA。
- **不要在 `public inline` 函数里引用密码学异常类型**（ADR 0009 的教训：inline 函数体进消费方字节码，异常类型会变成 ABI）。
- **公开签名只出现 `ByteArray`/自有类型**：`SecretKey`、`Cipher`、`GCMParameterSpec`、`KeyStore` 都是 `implementation` 内部；`javap` 快照看不见 Kotlin `internal`，所以对"故意公开"的类（如 `Ime1Format`）补一个 `kotlin-reflect` 可见性测试（照抄 `safemodekit` 的做法）。

### 5.10 跨端 golden vectors

`core-im-crypto/fixtures/` 放：

| 文件 | 内容 |
|---|---|
| `ime1-text.json` | 固定 DIK/DSK/CEK/nonce/明文/AAD → 期望 `sealed` 十六进制 |
| `ime1-empty-text.json` | 空字符串/纯 emoji/超长 UTF-8 的边界 |
| `ime1-tamper-aad.json` | 篡改 `conversationId`/`senderDeviceId` → 必须解密失败 |
| `ime1-truncated.json` | 截断 header/ciphertext/tag → 必须 `Truncated` |
| `ime1-unknown-alg.json` | 未知 `contentCipher`/`kdf` → 必须 `UnsupportedAlgorithm` |
| `hkdf-dsk.json` | 固定 `Z`/salt/info → 期望 DSK（RFC 5869 测试向量风格） |
| `transcript-session-v2.json` | V2 会话握手 transcript：`hostId` + 全部协商字段（Base64 线上字符串）→ 期望字节 |
| `transcript-request-v2.json` | V2 非会话请求 transcript：`hostId`/method/path/`sha256(body)`/ts/seq/nonce → 期望字节 |
| `media-chunk.json` | 固定 FK/分块/帧 → 期望密文与帧边界 |

Android 的 `:core-im-crypto` 测试、iOS 的 `AppKitIMCryptoTests`、服务端的协议测试**都读同一份**。任何一端改了写出逻辑而没重新生成 fixtures，另外两端的测试立刻红——这就是机制，不是约定。fixtures 里只用测试密钥，`.gitleaks.toml` 按 ADR 0018 的 `^…$` 锚定到具体文件，**不要**加路径级 allowlist。

---

## 6. 后端 API 方案

> **v1 不实现本章**：Slack transport 用 Slack Web API，Firebase transport 用 RTDB，都不调用这里的 `/v1/conversations`/`/v1/sync`。本章是 **relay transport（Phase 4）** 的契约，保留以便有域名/隧道后切换。
>
> **适用边界**：本章是 **relay transport**（客户端直连我们的后端）的 API 契约。如果你现在用 **Firebase transport（§7.6）** 或 **Slack transport（§7.3.1）**（没有公网域名），客户端不调用这些 REST/WS 接口，而是走 Firebase RTDB/Firestore 或 Slack 通道的异步收发；所有 transport 共用 `IME1`/`IMA1` 信封、双方向 `DSK` 握手、幂等键与错误码——**换 transport 不换协议**。
>
> `ImTransportIngress` 在 Firebase 场景下是 `FirebaseRtdbIngress` / `FirestoreIngress`，在 Slack 场景下是 `SlackPollingIngress` / `SlackSocketModeIngress`，在 relay 场景下是 `RelayWebSocketIngress`。

### 6.0 服务端放哪

推荐：**独立仓库 / 独立部署的 `im-gateway` 服务**，本仓库只发布客户端 SDK。理由：

- 本仓库的发布面是 Android AAR + Swift 源码包，塞一个后端服务进去会让 `sdkModules`、`bootstrap.sh`、CI 全部变复杂。
- 后端的部署节奏、密钥管理、数据库迁移和 SDK 发版节奏完全不同。
- 通道适配器需要厂商 SDK/HTTP 客户端，和"零三方依赖"的端上定位冲突。

如果后端必须 Kotlin/JVM 并想复用 `IME1` 实现：把 `core-im-crypto` 里的 `format/` 源码按 `:logkit` ↔ `:logkit-decrypt` 的 `srcDir` 模式共享给一个纯 JVM 的 `:im-protocol` 模块，发布 JAR；不要把这个模块加进 Android 的 `sdkModules` 语义里，单独管理。

### 6.1 认证与设备

| Method | Path | 说明 |
|---|---|---|
| `POST` | `/im/v1/devices` | 注册设备（account token + DIK 公钥）→ `deviceId`/`deviceToken`/SIK 公钥 |
| `POST` | `/im/v1/devices/refresh` | 用 account token 换新的 `deviceToken` |
| `DELETE` | `/im/v1/devices/{deviceId}` | 撤销设备 |
| `POST` | `/im/v1/sessions` | DSK 握手（§5.3） |
| `DELETE` | `/im/v1/sessions/{sessionId}` | 主动结束会话 |
| `GET` | `/im/v1/keys` | 服务端 SIK 公钥列表（含 `keyId`/`notAfter`），用于轮换 |

`deviceToken`：短期（1h）+ 可刷新；只用于 IM API/WS，不替代 account token。服务端把 `deviceToken` 绑定到 `deviceId` + DIK，token 泄露但无私钥无法解密。

### 6.2 通道绑定

| Method | Path | 说明 |
|---|---|---|
| `GET` | `/im/v1/channels` | 已绑定通道列表 + 能力矩阵 + 健康状态 |
| `POST` | `/im/v1/channels/slack/install` | 返回 Slack OAuth 授权 URL（服务端带 `state`） |
| `GET` | `/im/v1/channels/slack/oauth/callback` | 服务端回调，换 `oauth.v2.access`，存 `team_id`/bot token |
| `DELETE` | `/im/v1/channels/{channelId}` | 解绑（删凭证、停 webhook 处理） |
| `GET` | `/im/v1/channels/{channelId}/health` | 最近一次 API 调用/限流/熔断状态 |

凭证只存服务端 vault（KMS 信封加密），API 返回里**永远不出现 token**，连掩码都不返回。

### 6.3 会话与消息

| Method | Path | 说明 |
|---|---|---|
| `GET` | `/im/v1/conversations?channelId=&cursor=&limit=` | 会话列表 |
| `POST` | `/im/v1/conversations` | 建 DM/群，或绑定一个已有通道会话 |
| `GET` | `/im/v1/conversations/{id}` | 会话详情 + 能力矩阵 |
| `POST` | `/im/v1/conversations/{id}/members` | 加成员 |
| `DELETE` | `/im/v1/conversations/{id}/members/{userId}` | 移成员 |
| `POST` | `/im/v1/conversations/{id}/read` | `{upToSeq}` 已读 |
| `GET` | `/im/v1/conversations/{id}/messages?beforeSeq=&afterSeq=&limit=` | 历史/补洞 |
| `POST` | `/im/v1/conversations/{id}/messages` | 发消息（信封） |
| `GET` | `/im/v1/messages/{id}` | 单条 |
| `PATCH` | `/im/v1/messages/{id}` | 编辑（新信封 + `editVersion`） |
| `DELETE` | `/im/v1/messages/{id}` | 撤回/删除 |
| `POST` | `/im/v1/messages/{id}/reactions` | `{emoji}` |
| `DELETE` | `/im/v1/messages/{id}/reactions/{emoji}` | 取消反应 |

**发送请求（必须带齐所有参与 AAD 的字段）：**

```json
POST /im/v1/conversations/conv_01J/messages
Idempotency-Key: dev_01J:cli_01J

{
  "clientMessageId": "cli_01J...",
  "clientSentAtMillis": 1733310000123,
  "kind": "text",
  "replyTo": null,
  "threadId": null,
  "editTargetMessageId": null,
  "editVersion": 0,
  "attachmentManifestHash": null,
  "sealed": "SU1FMQ..."
}
```

**响应：**

```json
{
  "message": {
    "id": "msg_01J...",
    "clientMessageId": "cli_01J...",
    "conversationId": "conv_01J...",
    "seq": 1042,
    "syncSeq": 2088,
    "sentAt": 1733310000123,
    "delivery": "pending_channel"
  }
}
```

**服务端强鉴权边界（每个会话/消息/附件接口必查）：** 必须校验 `deviceToken` 对应的 `deviceId` 未撤销且归属于 `userId`，且该 `userId` 在 `conversation_members` 中仍有效（`left_at IS NULL`）；被移出群聊后，不得再通过已知 `conversationId`/`messageId`/`attachmentId` 拉取新消息或下载附件。

`delivery` 是**通道投递**状态，不是客户端状态：`pending_channel` → `sent` / `failed`。客户端收到 `pending_channel` 时消息是 `Sent`（服务端已收下），通道失败通过 `events` 的 `MessageUpdated`/`channel_status` 回来。**不要让客户端在 `pending_channel` 时重发**——那是重复消息的来源。

`Idempotency-Key` 和 body 里的 `clientMessageId` 二选一即可，推荐都用（header 给网关，body 给业务幂等）。

### 6.4 附件

| Method | Path | 说明 |
|---|---|---|
| `POST` | `/im/v1/attachments` | `{name, mimeType, sizeBytes, ciphertextSha256, chunks}` → `{attachmentId, uploadUrls[], expiresAt}` |
| `PUT` | `{uploadUrl}` | presigned，直传 `IMA1` 密文分块；不带 app Authorization |
| `GET` | `/im/v1/attachments/{id}` | `{downloadUrls[], expiresAt, ciphertextSha256}`（强校验调用者是所属会话有效成员） |
| `DELETE` | `/im/v1/attachments/{id}` | 删除未引用附件 |

presigned URL 的 TTL 15 分钟；分块上传支持断点续传（记录已上传的 `chunkIndex`）。服务端只校验**密文 `ciphertextSha256`** 和分块完整性（不碰明文哈希），缺块直接 `PAYLOAD_INVALID`。明文哈希封装在消息正文的 `media-manifest` 密文里由接收端验真。

### 6.5 实时流

`WSS /im/v1/stream`，握手带 `Authorization: Bearer <deviceToken>`；复用 `:core-net` 的 `WebSocketFactory`（派生专用 client，`callTimeout(0)`/`readTimeout(0)`，**绝不**直接用 `HttpClientFactory.okHttpClient()`——ADR 0012）。

帧格式（JSON，单帧 ≤ 64 KiB；更大的内容走 REST）：

```json
// S→C
{"t":"hello","sessionId":"...","serverTime":1733310000123,"heartbeatSec":25}
{"t":"envelope","v":1,"dir":"s2c","id":"msg_...","cid":"conv_...","cmid":"cli_...","from":{...},"origin":0,"seq":1042,"sync_seq":2088,"client_sent_at":...,"server_ts":...,"kind":"text","edit_version":0,"sealed":"..."}
{"t":"ack","cmid":"cli_...","id":"msg_...","seq":1042,"sync_seq":2088,"delivery":"pending_channel"}
{"t":"receipt","cid":"conv_...","uid":"usr_...","upToSeq":1042,"status":"read"}
{"t":"typing","cid":"conv_...","uid":"usr_...","typing":true}
{"t":"channel_status","channelId":"ch_...","status":"rate_limited","retryAfterMs":3000}
{"t":"resync_required","cid":"conv_...","fromSyncSeq":1980,"reason":"gap_too_large"}
{"t":"pong","ts":...}

// C→S
{"t":"subscribe","conversations":[{"id":"conv_...","lastSyncSeq":2087}]}
{"t":"ack","cid":"conv_...","contiguousSyncSeq":2088}
{"t":"typing","cid":"conv_...","typing":true}
{"t":"ping","ts":...}
```

- 客户端在 `hello` 后发 `subscribe`（带各会话 `lastSyncSeq`），服务端从 `lastSyncSeq+1` 开始按 `conversation_events` 补发（含新增/编辑/撤回/反应），每条消息在网关内存用目标设备当前 `DSK_s2c` 实时包裹 `wrappedKey`；补发量超过阈值（比如 500 条/会话）就发 `resync_required`，让客户端走 REST 分页。
- 客户端**持久化到 `ImStore` 成功且连续无缺口后**，才发 `ack{contiguousSyncSeq}`；绝不对缺口之后乱序到达的 `syncSeq` 发 `ack`（否则服务端推进水位导致缺口永久丢失）。
- 心跳 25s；`WebSocketFactory` 的 `pingInterval` 可以并存，但应用层 `ping/pong` 用于端到端 RTT 和代理穿透。
- 背压：`:core-net` 的 `WebSocketOverflowPolicy` 用 `SUSPEND_READER` 会阻塞 pong/close，**不要**在 IM 里用；用有界缓冲 + 丢弃时触发 `resync`。IM 的消息不能丢，主链直接落 `ImStore`，不经过给 UI 用的 `SharedFlow`。

### 6.6 同步与游标

- `GET /im/v1/sync?cursor=` 返回 bootstrap：channels、conversations、每会话 `lastSeq` / `lastSyncSeq`、未读数、过期的能力矩阵。
- `cursor` 是 opaque base64（`{serverVersion, updatedAt, id}`），客户端不得解析。
- 每个会话独立 `lastSyncSeq`；不要用一个全局游标代替，否则一个大会话会把所有会话拖住。
- 新设备首次同步只拉"最近 N 条/会话"（默认 50），历史按需分页（服务端按当前 `DSK_s2c` 实时包裹 CEK 返回）。

### 6.7 幂等、顺序、重试

**幂等：**

- 发送：`(deviceId, clientMessageId)` 唯一。重复请求解封后计算 `payload_mac = HMAC-SHA256(server_idempotency_key, cid || kind || plaintext)` 与原记录比对——**严禁直接比对 `sealed` 密文**（重试时重生成随机 `CEK`/轮换 `DSK` 会导致密文必然不同）。`payload_mac` 一致返回**同一条** `messageId`/`seq`，HTTP 200；不一致才 `409 CONFLICT`。
- webhook：`(provider, event_id)` 唯一；Slack 的 `event_id`、飞书的 `event_id`、WhatsApp 的 `wamid` 都可以做键。重复事件直接 200，不再投递。
- 通道投递：`channel_deliveries` 表 `(messageId, channelId, externalConversationId)` 唯一；状态 `PENDING/SENT/FAILED`。调用厂商 API 前先插 `PENDING`，成功后改 `SENT`；重试时先查 `SENT`。
- **Slack 幂等修正（修复 v0.1 事实错误）**：Slack Web API 的 `chat.postMessage` **静默忽略 `client_msg_id` 参数，不做服务端去重**。正确做法：发送时写入 Slack **Message Metadata**（`metadata: { event_type: "im_sdk_msg", event_payload: { cmid: clientMessageId } }`）；超时重试前先调 `conversations.history(oldest=attemptStartTs, limit=10)` 查该 `cmid` 是否已落频道，确认未发出再重投。飞书可用原生 `uuid` 字段；WhatsApp 靠 `channel_deliveries` 兜底。

**顺序：**

- 服务端 `seq` 是会话内单调递增（允许缺口），用于同步和去重；显示顺序用 `sentAt`/`externalTs`，因为 Slack 的历史回填可能晚到。
- 同一会话的通道投递走**单消费者队列**（按 `conversationId` 分区），保证 Slack 里看到的顺序和 `seq` 一致；不同会话并行。
- 客户端 outbox 同一会话串行发送（避免用户连点造成多条并行），不同会话可并行。

**重试：**

- 客户端只重试**可重试**错误（`Network`/`RateLimited`/5xx），指数退避 + 抖动，上限 60s，最多 N 次（默认 5）；`4xx` 非幂等错误直接 `Failed`。
- 服务端通道投递重试由适配器负责：Slack 429 读 `Retry-After`；5xx 指数退避；`channel_not_found`/`not_in_channel` 这类永久错误直接 `FAILED` 并推 `channel_status`。
- 服务端重试**不能**重发客户端已经确认的消息；只重试 `channel_deliveries` 里 `PENDING/FAILED(retryable)` 的行。

### 6.8 错误模型与限流

统一错误体：

```json
{
  "error": {
    "code": "RATE_LIMITED",
    "message": "slow down",
    "retryable": true,
    "retryAfterMs": 1200,
    "details": { "scope": "channel", "channelId": "ch_slack_..." }
  }
}
```

| HTTP | `code` | 客户端映射 |
|---|---|---|
| 401 | `UNAUTHENTICATED` / `DEVICE_REVOKED` | `ImError.NotAuthenticated` / `DeviceRevoked` |
| 401 | `SESSION_EXPIRED` | `ImError.SessionExpired`（先尝试一次 re-handshake） |
| 403 | `FORBIDDEN` | `ImError.Protocol("FORBIDDEN")` |
| 404 | `NOT_FOUND` | `ImError.NotFound` |
| 409 | `CONFLICT` | `ImError.Conflict(serverMessageId)` |
| 413 | `CONTENT_TOO_LARGE` | `ImError.ContentTooLarge` |
| 422 | `UNSUPPORTED_CONTENT` | `ImError.UnsupportedContent` |
| 429 | `RATE_LIMITED` | `ImError.RateLimited(retryAfterMs)` |
| 503 | `CHANNEL_UNAVAILABLE` | `ImError.ChannelUnavailable` |
| 426 | `CLIENT_UPGRADE_REQUIRED` | `ImError.Protocol`（提示升级） |
| 500 | `SERVER_ERROR` | `ImError.Unknown`（可重试） |

限流维度：`deviceId`、`userId`、`channelId`、`conversationId`。返回 `Retry-After` + `X-RateLimit-*`；客户端按 `RateLimited` 退避，不自己猜。

### 6.9 Webhook ingress

| 通道 | 路径 | 验签与防重放 |
|---|---|---|
| Slack | `POST /webhooks/slack/events` | `X-Slack-Signature` = `v0=` + HMAC-SHA256(signing_secret, `v0:{timestamp}:{raw_body}`)；`|now - ts| <= 300s`；常量时间比较；**先落持久化队列/DB 事务成功，再在 3 秒内回 200**（Slack 超时红线为 3s，绝不先回 200 再入队） |
| Slack URL 验证 | 同上 | 回 `challenge` |
| WhatsApp | `GET /webhooks/whatsapp` | `hub.mode`/`hub.verify_token`/`hub.challenge` |
| WhatsApp | `POST /webhooks/whatsapp` | `X-Hub-Signature-256` = `sha256=` + HMAC-SHA256(app_secret, raw_body)；结合 `wamid` 去重 + 消息 `timestamp` 窗口防重放；`statuses` 状态机单调推进 |
| 飞书 | `POST /webhooks/feishu/events` | 校验 `X-Lark-Request-Timestamp`（`|now - ts| <= 300s` 防重放）+ `X-Lark-Signature` = hex(SHA256(timestamp + nonce + encrypt_key + raw_body))；先验签再 AES-256-CBC 解密 `encrypt`；`url_verification` 用 `verification_token`（无域名时优先用飞书官方长连接 WebSocket 模式） |

**顺序规则（三通道通用）：** 读原始 body → 时间窗防重放 → 验签 → 解密（如需要）→ `(provider, event_id)` 去重 → **持久化写入 `webhook_events` + 任务队列提交成功** → 在 3s 内回 200 → 后台 worker 异步分发。**先验签再解密**，否则解密错误会变成鉴权前 oracle（飞书文档明确要求）。

### 6.10 数据模型（Postgres 草图）

```sql
devices(id, user_id, platform, dik_public_key, rsa_wrap_public_key, push_token, status, created_at, revoked_at)
device_sessions(id, device_id, dsk_id, dsk_c2s_wrapped_by_kek, dsk_s2c_wrapped_by_kek, kek_id,
                key_agreement, created_at, expires_at, revoked_at)
server_keks(id, kek_wrapped_by_kms, status, created_at, rotated_at)
channels(id, provider, external_id, display_name, credentials_wrapped, capabilities_json, status, created_at)
conversations(id, channel_id, external_conversation_id, kind, title, created_at, updated_at)
conversation_members(conversation_id, user_id, role, joined_at, left_at)
messages(id, conversation_id, client_message_id, sender_user_id, sender_device_id, origin,
         seq, kind, sealed_body, cek_wrapped_by_kek, kek_id, payload_mac,
         client_sent_at, server_ts, edited_at, deleted_at,
         reply_to, thread_id, edit_target_id, edit_version, attachment_manifest_hash)
conversation_events(conversation_id, sync_seq, event_type, message_id, payload_json, created_at)
device_cursors(device_id, conversation_id, last_acked_sync_seq, updated_at)
channel_deliveries(message_id, channel_id, external_conversation_id, external_message_id,
                   status, attempt_count, last_error, next_attempt_at, created_at, updated_at)
attachments(id, message_id, name, mime_type, size_bytes, ciphertext_sha256, storage_key, status)
webhook_events(provider, external_event_id, received_at, processed_at, payload_hash)
outbox(id, aggregate_type, aggregate_id, event_type, payload, status, next_attempt_at)
```

索引/约束重点：`messages(conversation_id, seq)` 唯一；`messages(sender_device_id, client_message_id)` 唯一；`conversation_events(conversation_id, sync_seq)` 唯一；`device_cursors(device_id, conversation_id)` 唯一；`channel_deliveries(message_id, channel_id)` 唯一；`webhook_events(provider, external_event_id)` 唯一。

> 注：相比 v0.1，已用 `server_keks`（双层信封）+ `conversation_events(sync_seq)` + `device_cursors` 替换掉了每设备预存 `device_envelopes.wrapped_key` 与每条消息直调 KMS 的设计。

保留：消息/附件按合规要求 TTL；`webhook_events` 保留 30 天；`outbox` 成功即删。

### 6.11 部署与容量

- 无状态网关 × N + Postgres（主从/分区）+ Redis（会话、幂等短锁、限流）+ S3（附件密文）+ 队列（SQS/Kafka，按 `conversationId` 分区）。
- WebSocket 网关单独一组（长连接吃文件描述符），按连接数扩；`deviceToken` 续期不影响已建立连接。
- 容量估算的输入：DAU、每用户设备数、消息/天、峰值倍数、平均消息大小、附件占比。**在 Phase 0 就要拿到这四个数**，否则 fan-out 存储和队列选型是拍脑袋。
- 可观测性：发送成功率（按通道）、端到端延迟 p50/p95/p99、webhook 延迟、429 率、解密失败率、`resync` 率、outbox 积压。

---

## 7. 通道适配层

### 7.1 SPI

两套 SPI，不要混：

- **`ImTransport`（客户端）+ `ImTransportIngress`（服务端）**：搬运 `ImEnvelope`，不碰明文。Slack 作为**管道**时用这套（`SlackTransport` + `SlackSocketModeIngress`/`SlackPollingIngress`）。
- **`ImChannelAdapter`（服务端）**：把归一化消息投给外部 IM 平台 / 从 webhook 收。Slack 作为**外部平台**时用这套。

下面是 `ImChannelAdapter`（channel 侧）：

```kotlin
interface ImChannelAdapter {
    val provider: ImChannelProvider          // SLACK / WHATSAPP / FEISHU
    val capabilities: ImCapabilities

    // 入站
    suspend fun verifyWebhook(request: RawWebhookRequest): WebhookVerification
    suspend fun parseEvents(request: RawWebhookRequest): List<InboundEvent>

    // 出站
    suspend fun postMessage(target: ChannelTarget, message: OutboundMessage): ChannelMessageRef
    suspend fun updateMessage(ref: ChannelMessageRef, message: OutboundMessage): ChannelMessageRef
    suspend fun deleteMessage(ref: ChannelMessageRef)
    suspend fun addReaction(ref: ChannelMessageRef, emoji: String)
    suspend fun removeReaction(ref: ChannelMessageRef, emoji: String)

    // 历史/健康
    suspend fun fetchHistory(target: ChannelTarget, cursor: String?, limit: Int): Page<InboundEvent>
    suspend fun health(): ChannelHealth
}
```

设计要点：

- **`InboundEvent`/`OutboundMessage` 是服务端的归一化模型**，和客户端 `ImMessage` 同构但**不是同一个类**（服务端不依赖 Android SDK；靠 `IME1` 规范 + fixtures 对齐）。
- **适配器不认识我们的用户/会话 id**；它只认 `ChannelTarget`（`externalId` + `externalConversationId` + `externalThreadId`）。身份映射在网关层。
- **适配器不碰加密**。它只收发明文；`IME1` 封/解在网关的 crypto 层。这样通道适配器可以独立测试，也不会把密钥材料带进厂商 SDK 的调用栈。
- **每个适配器自带限流器**（令牌桶 + 按 workspace/phone/tenant 分键）和**熔断器**；网关只负责重试调度。
- **幂等键**：`OutboundMessage.clientMessageId` 传给适配器；能映射到厂商幂等字段的就映射（飞书 `uuid`；Slack 写 `metadata.event_payload.cmid` + 历史回查），不能的由网关的 `channel_deliveries` 兜底。

### 7.2 归一化映射规则

| 归一化 | 规则 |
|---|---|
| `conversationId` | **AAD 里用 canonical id**：Slack transport 是 `slack:<teamId>:<channelId>[:<threadTs>]`，两端同算；网关内部可以再映射一个 opaque id，但不进 AAD |
| `externalConversationId` | Slack `channel` id / WhatsApp `wa_id` / 飞书 `chat_id` |
| `externalThreadId` | Slack `thread_ts` / 飞书 `thread_id` / WhatsApp `null` |
| `sender` | 优先映射到我们的 `userId`；没有映射就建"影子用户"（`isExternal=true`，显示名/头像来自厂商） |
| `sentAt` | Slack `ts` 转毫秒；WhatsApp `timestamp` 秒转毫秒；飞书 `create_time` 毫秒 |
| `seq` | 网关按会话分配，不直接用厂商 ts（回填会乱） |
| `content` | 按厂商类型映射到 `Text/Markdown/Media/File/Location/Card/Unsupported`；不认识的进 `Unsupported`，不丢 |
| `status` | 厂商的 delivered/read 状态映射到 `Delivered/Read`；没有就停在 `Sent` |
| `editedAt` | Slack `message_changed` 的 `edited.ts`；飞书 `update_time`；WhatsApp 不支持 |
| `deletedAt` | Slack `message_deleted`；飞书 `recalled`；WhatsApp 仅自己的消息可撤回 |

> **为什么 `conversationId` 不能是任意网关 id**：`IME1` 的 AAD 覆盖它，app 在发消息时必须先算出和服务端**完全相同**的字节。relay transport 下 `conversationId` 是服务端下发的，app 直接用；Slack transport 下 app 没有服务端下发，只能用 `(teamId, channelId, threadTs)` 走一个**规范化的确定性函数**。内部映射表可以另存 `internalConversationId`，但 AAD 永远用 canonical。

### 7.3 Slack

#### 7.3.1 Slack 作为 transport（个人私有 Workspace 自用实现）

> ⚠️ **适用范围红线（安全审计必读）**：
> - **B2（`xoxb-` 进 APK）仅限单人/极少数内部设备的私有 Workspace 自用（jarvis 模式），严禁对外发版给普通用户**（APK 里的 `xoxb-` 可被反编译/Frida 抓 Header 提取并接管整个 Workspace）。
> - 如需无域名且满足对外生产安全红线，请直接使用 **§7.6 Firebase RTDB / Firestore transport**。

**目标**：沿用 jarvis 的 Slack app bot token（`xoxb-`），app 直接读写个人私有 Slack 频道；服务端用轮询/Socket Mode 读同一个频道；两端只交换 `IME1` 密文。

**拓扑（B2：个人自用，app 与服务端共用个人私有 `xoxb-`）：**

```
Slack app（internal，装在个人私有 workspace）── xoxb- ──▶ app Keystore（仅自用，不外发）
  │
  ├─ chat.postMessage(text=compact_envelope_json(dir="c2s", sealed), metadata={cmid}) ──▶ Slack 频道
  │                                                                                        │
  │                                                 服务端轮询（默认）/ Socket Mode（xapp-）
  │                                                                                        ▼
  │                                                                                  网关：解封 → 处理 → 重封
  │                                                                                        │
  │                                                 服务端 chat.postMessage(dir="s2c", to_did, sealed)
  │                                                                                        ▼
  └─ conversations.history 轮询（≥5–15s）◀───────────────────────────────────────────── Slack 频道
     （或 FCM/APNs/S3 下行）
```

**三种合法凭证模式（已移除 v0.1 中不存在的“B4 短期代理 `xoxb-`”）：**

| 模式 | token 来源 | 能读 | 能写 | 适用 |
|---|---|---|---|---|
| **B2 Bot token（个人私有自用）** | 个人私有 workspace 安装 internal Slack app 拿 `xoxb-` | ✅ bot 所在频道 | ✅ | **仅个人 1–2 台设备自用**；无需 OAuth/公网回调；**严禁对外分发** |
| **B1 User OAuth（可选增强）** | Slack OAuth v2 user token（`xoxe.xoxp-`，开 token rotation） | ✅ `conversations.history` | ✅ `chat.postMessage` | 用户均有 Slack 账号；需 Cloudflare Worker 持 `client_secret` 换 token；走 1-on-1 Bot DM 隔离 |
| **B3 Incoming webhook（只写 fallback）** | 服务端创建，单频道只写 URL | ❌ | ✅ | 只要写、不要读；下行必须另走推送/S3 |

```kotlin
interface SlackCredentialProvider {
    suspend fun credentials(): SlackCredentials   // 过期前自动 refresh / 换新
    suspend fun invalidate()                      // token_revoked / 设备撤销
}

sealed interface SlackCredentials {
    data class UserToken(
        val accessToken: String,
        val refreshToken: String?,      // 优先留在服务端/Worker；端上仅无后端时用
        val teamId: String,
        val userId: String,
        val scopes: Set<String>,
        val expiresAtMillis: Long?,
    ) : SlackCredentials

    data class BotToken(
        val accessToken: String,
        val teamId: String,
        val botUserId: String,
        val scopes: Set<String>,
    ) : SlackCredentials

    data class IncomingWebhook(val url: String, val channelId: String) : SlackCredentials
}

interface SlackOAuth {
    suspend fun authorizeUrl(state: String, scopes: Set<String>): String
    suspend fun awaitResult(state: String): AppResult<SlackCredentials.UserToken>
}
```

> `SlackCredentials` 的 `toString()` 必须脱敏（只显示 `teamId`/`userId`/`token` 的前 4 位）；任何日志、崩溃上报、telemetry 都不许带完整 token。

**B2 接入步骤（个人私有 Workspace 自用）：**

1. 在 `api.slack.com/apps` 建一个 **internal Slack app**，装到个人私有 workspace，拿 bot token `xoxb-`（仅装在自己设备，绝不随公开 APK 分发）。
2. **最小化 Bot Token Scopes**：`chat:write`, `channels:history`, `groups:history`, `im:history`, `channels:read`, `groups:read`, `im:read`, `files:read`, `files:write`, `team:read`（仅按需开通，不开多余权限）。
3. **会话容器**：v1 用 bot 与自己的 DM（`conversations.open` 拿 `D...`）或**服务端预建**的专用私有频道（`/invite @your-app`）。app 启动调 `auth.test` 拿 `team_id`，用于 canonical `conversationId`。
4. **服务端入站**：默认 `conversations.history` 轮询（仅需 `xoxb-`）；可选打开 Socket Mode（生成 `xapp-` 放服务端 vault，出站 WSS）。
5. **app 侧发消息（修复 v0.1 路由缺失与截断 Bug）**：`SlackTransport` 用 `xoxb-` 调 `chat.postMessage`，`text` 发**紧凑外层信封 JSON**（含 `v/dir:"c2s"/did/cmid/client_sent_at/kind/edit_version/sealed`，总长必须 **≤ 3,500 字符**，避免 Slack 超过 4,000 字符自动截断拆条；超长改走文件上传/S3），`unfurl_links:false`，并在 `metadata` 写入 `{ event_type: "im_sdk_msg", event_payload: { cmid, dir: "c2s", did } }`。**严禁在 `text` 或 `blocks` 中放明文正文或作者名**。
6. **服务端侧处理与回写**：轮询/Socket Mode 读同一频道 → 仅消费 `dir == "c2s"` 的消息 → 去重 → 按 `did + dskId` 找 `DSK_c2s` 解封、验 AAD → 业务处理 → 用新 `CEK` + `DSK_s2c` 重封 → 回写 `chat.postMessage`（`dir: "s2c"`, `to_did: targetDeviceId`）。
7. **防回环（修复 v0.1 共用 `xoxb-` 互聋 Bug）**：**B2 模式下 app 与服务端共用同一 `xoxb-`，两者在 Slack 侧的 `bot_id` 与 `user` 完全相同，绝对不能按 `bot_id == self` 过滤（否则双方 100% 互相丢弃消息）！** 必须严格按外层信封/metadata 中的 **`dir`** 与 **`did`/`to_did`** 过滤：服务端只消费 `dir == "c2s"`，app 只消费 `dir == "s2c" && to_did == self`。
8. **免费版 90 天历史**：服务端必须自己持久化密文；app 的长期历史靠服务端或本地 `LSK` 加密 `ImStore`，不依赖 Slack 全量回填。

**服务端入站有两种实现，默认轮询；详细契约见 §7.3.3。** app 侧永远只用 `conversations.history` 轮询（或推送），**不要**把 `xapp-` 放进 APK 用 Socket Mode。

**B1（User OAuth）与 B3（只写 Webhook）：**

- **B1（可选）**：每个用户有 Slack 账号时可用，需 Cloudflare Worker 持 `client_secret` 完成 `oauth.v2.access` 换 token（`client_secret` 绝不进 APK），且强制每人独立 1-on-1 Bot DM 隔离数据与限流。
- **B3（fallback）**：单频道只写 Incoming Webhook，下行需另配 FCM/APNs + S3；仅适合原型。

**jarvis 代码 → SDK 模块对照（实现时直接照抄语义，不共享代码）：**

| jarvis 里的东西 | SDK 里的落点 | 备注 |
|---|---|---|
| `SLACK_BOT_TOKEN`（`xoxb-`） | `SlackCredentials.BotToken` / `SlackCredentialProvider` | 仅限个人私有自用，禁止对外发版 |
| `slack_cli.slack_api()` | `SlackApi`（内部） | 保留 `_GET_METHODS`、`_BENIGN_ERRORS`、429 `Retry-After`、5xx 退避、`max_retries=3` |
| `slack_cli.post_message()` | `SlackTransport.send()` | `text=compactJson(dir,did,cmid,client_sent_at,sealed)`（≤3,500 字符）、`metadata={cmid}`、`unfurl_links:false` |
| `slack_cli.uid_for_email()` | `SlackDirectory.uidForEmail()` | 进程内缓存只缓存命中；`users_not_found` 不缓存 |
| `slack_cli.open_dm()` | `SlackDirectory.openDm()` | `D...` 才能传 `channel_id`；`U...` 只能直接 `postMessage` |
| `slack_cli.upload_file()` | `SlackAttachment.upload()` | 三步：`files.getUploadURLExternal` → PUT → `files.completeUploadExternal` |
| `_channel_locks` / `_lock_for()` | `SlackRateLimiter` | 按 channel 串行；`chat.postMessage` 约 1 条/秒/频道 |
| `warn_if_chinese()` | `ImLogger` + 脱敏 | 日志不落正文与 token |
| `GRAYGATE_SLACK_CHANNEL` 等 | `ChannelTarget.externalConversationId` | 每个会话一个专用频道或 thread |
| jarvis **没有**的入站 | `SlackIngress`（轮询/Socket Mode） | `event_id`/`ts` 去重；Transport 模式按 `dir`/`did` 过滤防回环；Channel 模式按 `bot_id` 过滤 |

**消息格式与长度上限（修复 v0.1 截断坑）：**

- `text = compact JSON`（`{"v":1,"dir":"c2s","did":"dev_...","cmid":"cli_...","client_sent_at":...,"kind":"text","edit_version":0,"sealed":"..."}`），外层明文携带重建 AAD 所需的全部路由字段与方向位。
- 幂等不靠 Slack 会忽略的 `client_msg_id`，改由 `metadata.event_payload.cmid` 写入 + 超时重试前 `conversations.history` 回查去重。
- **单条安全长度 ≤ 3,500 字符**（Slack `chat.postMessage` 超过 ~4,000 字符可能被截断拆条，直接切碎 base64 密文）；扣除 JSON 包装和 base64 33% 膨胀，单条纯文本明文安全上限约 **2.4 KB**；更大内容走 `IMA1` 文件上传或 S3 presigned URL。
- **严禁**在 Slack 文本或 `blocks` 里放正文/作者名/附件名。

**读消息与限流边界（修复 v0.1 轮询打爆配额坑）：**

- B1/B2：`conversations.history?channel=...&oldest=<lastTs>&inclusive=false&include_all_metadata=true&limit=100` 轮询（**必须传 `include_all_metadata=true`**，否则 Slack 默认不返回 `metadata`），**默认间隔 ≥ 5s，无新消息指数退避至 15–30s**（切勿 2s 高频轮询！2025 年起 Slack 对非 Marketplace 新建/个人 App 的 `conversations.history` 限流收紧至低至 1 req/min，多设备高频轮询会立刻触发全 Workspace 429）。
- **个人 `xoxb-` 工程防呆硬闸（ADR 0018）**：B2 的 `xoxb-` 仅允许从 `.gitignore` 忽略的 `local.properties` 注入 debug/personal 构建变体，**CI release 构建任务必须硬校验禁止包含非空 `xoxb-`**。
- 去重：`ts` 保留字符串原样，按 `(channel, ts)` 去重；收到 `dir != "s2c"` 或 `to_did != self` 直接跳过。
- **需要毫秒级无轮询且不撞 Slack 限流**：直接切到 **§7.6 Firebase RTDB / Firestore transport**。

**错误映射：**

| Slack 错误 | 处理 |
|---|---|
| `429` + `Retry-After` | 客户端/服务端严格按 `Retry-After` 退避；同一频道串行 |
| `channel_not_found` / `not_in_channel` | 永久失败；标记频道失效，走控制消息重建 |
| `invalid_auth` / `token_revoked` | 刷新/重授权；B1 走 refresh，B2 需更新配置 |
| `msg_too_long` | 按 ≤ 3,500 字符预检；大消息走文件附件/S3 |
| `ratelimited` | 同上 429 |
| `not_authed` | `SlackCredentialProvider` 重新取 token；一次重试 |

#### 7.3.2 Slack 作为 channel（外部平台，可选）

**接入形态（推荐）：**

- 一个 Slack App，多 workspace 安装（OAuth `oauth.v2.access`），bot token（`xoxb-`）+ Events API（有域名）或 Socket Mode（无域名个人/内部）。
- Scopes：`chat:write`, `channels:history`, `groups:history`, `im:history`, `mpim:history`, `channels:read`, `groups:read`, `im:read`, `mpim:read`, `users:read`, `files:read`, `files:write`, `reactions:write`, `team:read`。分发到其他 workspace 需要 Slack 审核/Marketplace，提前排期。

**入站事件：**

| Slack event | 映射 |
|---|---|
| `message`（subtype 为空/`thread_broadcast`） | 新消息 `Text`/`Markdown`；`thread_ts` → `threadId` |
| `message` subtype `bot_message` | Channel 模式下按 `metadata.source == "im-gateway"` 或自身 `bot_id` 忽略自己发出的消息防回环；其他 bot 可映射为 `isExternal` |
| `message_changed` | 编辑：内层 `message` 是新内容，`previous_message` 是旧内容；`edited.ts` → `editedAt` |
| `message_deleted` | 删除：`deleted_ts` → 找到原消息，标 `deletedAt` |
| `message` subtype `file_share` / `files` | 附件 `Media`/`File` |
| `reaction_added` / `reaction_removed` | 反应 |
| `app_mention` | 可作为高优先级通知；消息本身仍走 `message` 事件（避免重复） |
| `channel_join`/`channel_leave`/`channel_topic`/`channel_purpose` | `System` 消息或元数据更新 |
| `member_joined_channel` | 成员同步（可选） |

**出站 API：**

| 动作 | Slack API | 注意 |
|---|---|---|
| 发消息 | `chat.postMessage` | `channel`, `text`, `blocks?`, `thread_ts?`, `metadata:{event_type:"im_sdk_msg",event_payload:{cmid}}`, `unfurl_links:false` |
| 编辑 | `chat.update` | 只能编辑自己 bot 发的消息；用户消息的编辑由 `message_changed` 事件同步 |
| 删除 | `chat.delete` | 只能删自己 bot 发的消息 |
| 历史 | `conversations.history` / `conversations.replies` | 分页 `cursor`；`oldest`/`latest` |
| 会话列表 | `conversations.list` | `types=public_channel,private_channel,mpim,im`, `exclude_archived=true` |
| 用户 | `users.info` / `users.list` | 缓存 TTL 1h；`is_ext_shared`/`team_id` 处理 Slack Connect |
| 文件 | `files.getUploadURLExternal` + `files.completeUploadExternal` | `files.upload` 已弃用；两步流程，注意 `file_id` 回填 |
| 反应 | `reactions.add` / `reactions.remove` | `name` 用 Slack emoji 名（不含冒号） |

**限流：** `chat.postMessage` 是 tier 3/4（per-channel ~1/s，workspace 级别更严格）；429 读 `Retry-After`；按 `team_id` + `channel` 分键令牌桶；同一 channel 串行投递保序。

**关键坑：**

1. **`chat.postMessage` 不是天然幂等，且 Web API 忽略 `client_msg_id`**。必须先落 `channel_deliveries(PENDING)` + 写入 `metadata.event_payload.cmid`，超时重试前先调 `conversations.history` 回查该 `cmid` 确认未落频道再重投。
2. **防回环要区分模式**：Channel 模式下可用 `metadata.source == "im-gateway"` / `bot_id` 忽略自己发出消息；Transport B2 模式下 app 与服务端共用同一 `xoxb-`，必须按 `dir: "c2s"|"s2c"` 过滤，绝不按 `bot_id` 一刀切。
3. **`message_changed` 事件里 `message` 是完整新消息**，`previous_message` 是旧消息；不要只看 `subtype` 就丢。
4. **Slack 的 `ts` 是字符串**（`"1733310000.123456"`），不要 `Double` 解析后丢精度；用 `BigDecimal` 或保留字符串。
5. **bot 发消息的发送者显示为 bot**。如果要显示真实用户，Channel 模式下可在文本/Block 里带作者名（Transport 密文模式下严禁放明文作者名）。
6. **Slack Connect 的外部用户** `team_id` 不同，`users.info` 可能受权限限制；身份映射要有"未知外部用户"兜底。
7. **文件上传两步流程**：先拿 upload URL，PUT 文件，再 `completeUploadExternal`；中途失败要能续传/重试，不要重复创建文件。

#### 7.3.3 服务端入站：Socket Mode（默认）与轮询（补洞/回退）

两套实现同一个接口，**默认 Socket Mode**（2025 年起 Slack 对非 Marketplace 新建个人 App 收紧 `conversations.history` 限流至低至 1 req/min，默认轮询延迟高达 60 秒；Socket Mode 纯出站 WSS、无需公网域名且不受该限流影响）；轮询保留为断线补洞与失败回退。两者输出同一个 `SlackEnvelope`，上层 `ImClient` 不感知。

```kotlin
interface SlackIngress {
    val mode: SlackIngressMode
    val events: Flow<SlackEnvelope>
    suspend fun start()
    suspend fun stop()
    suspend fun health(): SlackIngressHealth
}

enum class SlackIngressMode { SOCKET_MODE, POLLING }

data class SlackEnvelope(
    val providerEventId: String,   // Slack event_id；轮询合成 "poll:<channel>:<ts>"
    val teamId: String,
    val channelId: String,
    val ts: String,                // Slack ts，保留字符串
    val threadTs: String?,
    val subtype: String?,
    val payload: JsonObject,       // 原始 Slack 事件/消息
    val source: SlackIngressMode,
)
```

**配置（服务端）：**

```yaml
slack:
  ingress:
    mode: socket_mode              # socket_mode（默认）| polling
    socket_mode:
      enabled: true                # 默认开启，纯出站 WSS，无需公网域名
      app_token_ref: SLACK_APP_TOKEN   # xapp-，只在服务端 vault
      max_connections: 1
      ack_timeout_ms: 3000
      fallback_to_polling: true
    polling:
      interval_ms: 15000           # 断线补洞/回退间隔（带 jitter，避开非 Marketplace 限流）
      limit: 100
      max_backoff_ms: 60000
      channels: []                 # 空 = bot 所在的所有频道
    dedupe_ttl_seconds: 900
```

**7.3.3.1 轮询（断线补洞 / 回退兜底）**

- 每个频道一个 cursor：`lastTs`（字符串）。
- `conversations.history(channel, oldest=lastTs, inclusive=false, include_all_metadata=true, limit=100)`（**必须传 `include_all_metadata=true`**，否则 Slack 默认不返回 `metadata`）；`response_metadata.next_cursor` 继续翻页，直到空。
- 排序用 `ts`（`BigDecimal` 或按 `.` 分段比较），**不要** `Double`。
- 首次 bootstrap：`oldest=0`（或频道创建时间），只拉最近 N 天；更早历史靠服务端自己的持久化。
- **编辑与删除的已知缺口（修复 v0.1 逻辑误判）**：`conversations.history` 的 `oldest=lastTs` 是按**消息原始创建时间 `ts`** 过滤的，**不是**按 `edited.ts` 过滤的！因此已滚过 `lastTs` 的旧消息被编辑或删除时，单靠 `oldest=lastTs` 增量轮询**完全检测不到**。v1 轮询模式下明确“仅保证新消息投递，编辑/删除以服务端侧操作或 Socket Mode 为准”；若确实需要轮询抓编辑，必须增加低频滑动回扫窗口（例如每分钟回扫最近 100 条比对 `edited.ts`）。
- **限流**：`conversations.history` 对非 Marketplace 个人 App 限流极严；按频道串行 + 全局令牌桶；429 严格读 `Retry-After`；5xx 指数退避。
- **多实例**：每个频道只能有一个 poller（DB advisory lock / Redis lease），否则重复拉取；按 `ts` 去重兜底。
- **指标**：`slack_poll_lag_ms`、`slack_poll_pages`、`slack_poll_429`、`slack_poll_gap`。

**7.3.3.2 Socket Mode（opt-in）**

- `apps.connections.open`（`xapp-`）→ `wss://`；连接后收 `hello`。
- envelope 类型：`events_api`（消息/编辑/删除/反应/文件/提及）、`interactive`（按钮）、`slash_commands`（可选）。
- **先落盘再 3s ack（修复 v0.1 丢消息顺序错误）**：收到 `events_api` → **先将原始 envelope + `event_id` 写入持久化队列（Redis Stream / DB WAL，耗时 < 20ms）确认落盘成功** → 立即在 3s 内按 `envelope_id` 发 `ack` → 后台 worker 异步解封/处理。**绝不能先 ack 后写队列**（否则 ack 后崩溃消息永久丢失）；同时 ack 路径绝不做耗时 crypto/外部网络调用。
- **at-least-once**：ack 超时重投；多连接可能重复；按 `event_id`/`cmid` 去重，handler 幂等。
- **ack 后不重投**：处理失败靠自己的 outbox 重试；队列必须持久。
- `disconnect`：`refresh_requested` 时先开新连接再关旧连接；`warning` 时准备重连；指数退避。
- 最多 10 连接；事件分发不可预测；多实例用 Redis 去重或单 leader 持连接。
- **回退**：连续 N 次连接失败 / `invalid_auth` / `not_authed` → 若 `fallback_to_polling=true`，切到轮询并告警；Socket Mode 恢复后不自动切回（人工确认或下一个维护窗口）。
- **指标**：`slack_socket_reconnects`、`slack_ack_latency_ms`、`slack_duplicate_events`、`slack_socket_disconnects`。

**7.3.3.3 共同规则**

- 两者都输出 `SlackEnvelope`；`SlackEnvelopeMapper` 统一映射到 `InboundEvent`/`ImEnvelope`（见 §7.2）。
- 去重键：`(teamId, channelId, ts)` + `providerEventId`；`clientMessageId` 二次幂等。
- 补洞：Socket Mode 断线/漏事件时，用轮询 `oldest=lastTs` 补；轮询模式下 `lastTs` 连续，不需要额外补。
- 顺序：`ts` 排序；`seq`/`syncSeq` 由网关分配；不要用到达顺序。
- **回环过滤**：Transport B2 模式下按外层 `dir == "c2s"` 过滤（不按 `bot_id`）；Channel 模式下按 `metadata.source == "im-gateway"` / `bot_id` 过滤。
- 免费版 90 天：两者都只把 Slack 当管道；服务端持久化是权威。

**测试：**

- 轮询：cursor 翻页、429/5xx、已知编辑/删除缺口边界、反应 diff、文件。
- Socket Mode：`hello`、先写持久队列再 3s ack、重复 `event_id`、`disconnect`/`refresh_requested`、10 连接、回退轮询。
- 契约：同一份 Slack 事件 fixture 经两种 ingress 输出同一个 `SlackEnvelope`（golden fixture）。

### 7.4 WhatsApp Cloud API（Phase 4）

- 接入：Meta Business App + phone number id + permanent token；**强制要求服务端公网 HTTPS Webhook**（无域名时可用 Cloud Run / Fly.io / Cloudflare Tunnel）；不支持端上直连。
- 入站：`messages[]`（text/image/audio/video/document/location/contacts/interactive/reaction）、`statuses[]`（sent/delivered/read/failed）。`wamid` 做幂等键，结合消息 `timestamp` 防重放；**`statuses` 回调会乱序，状态机必须单调前进（`Read` 不被后到的 `Delivered` 覆盖）**。
- 出站：`POST /{phone-number-id}/messages`；24 小时客服窗口外只能用**模板消息**（`requiresTemplateOutsideWindow=true`）；媒体先 `POST /{phone-number-id}/media` 上传拿 `media_id`，再发消息引用。
- 限制：文本 4096 字符；图片/视频/音频 16MB 量级；**不支持通过 API 编辑或撤回已发消息**；不支持线程；反应有限；已读回执有。
- 媒体下载：`GET /{media-id}` 拿临时 URL，再带 token 下载；URL 会过期，不要缓存。
- 身份：`wa_id` 是手机号；显示名来自 `contacts[].profile.name`；我们侧建影子用户。

### 7.5 飞书（Android 客户端已落地，服务端适配器仍是 Phase 4）

> **已落地（Android）**：`:im-transport-feishu`（`FeishuTransport` + `FeishuControlChannel` + `FeishuOpenApi`）。
> 服务端侧（长连接 / Webhook 事件订阅、`im/v1/messages` 轮询、重封回写）按本节契约独立实现，不在本仓库。

- 接入：自建应用（`app_id`/`app_secret`）换 `tenant_access_token`（2h TTL，提前刷新）；事件订阅优先推荐 **官方长连接（WebSocket）模式**（服务端纯出站，无需公网域名，生产可用）；亦支持公网 Webhook。
- 入站：`im.message.receive_v1`、`im.message.recalled_v1`、`im.message.reaction.created_v1`、`im.chat.member.user.added_v1` 等。`event_id` 去重。
- Webhook 加密事件：先校验 `X-Lark-Request-Timestamp`（`|now - ts| <= 300s` 防重放）与 `X-Lark-Signature = hex(SHA256(timestamp + nonce + encrypt_key + raw_body))`，**先验签再 AES-256-CBC 解密 `encrypt`**（key = SHA256(encrypt_key)，IV 取解码后前 16 字节，PKCS7）；`url_verification` 用 `verification_token`。
- 出站：`POST /open-apis/im/v1/messages?receive_id_type=chat_id`，body `{receive_id, msg_type, content, uuid}`；`uuid` 做幂等。编辑 `PATCH /im/v1/messages/{message_id}`，撤回 `DELETE`。
- 能力：富文本/卡片、线程/话题（视版本）、反应、已读（部分场景）；速率按 tenant/app 限制。
- 坑：`tenant_access_token` 过期、卡片 JSON 版本、`encrypt_key` 为空时签名退化为可伪造的固定哈希（服务端必须拒绝空 key）。

### 7.6 Firebase（Realtime Database / Cloud Firestore）作为无域名中转信道（推荐 ⭐）

**目标**：在不购买自有公网域名的前提下，同时满足**个人使用**与**未来对外生产**的安全、实时、零全局密钥进 APK 要求。复用本仓库已落地的 `:auth-firebase`（ADR 0012），把 Firebase 当作纯粹的 **加密信封中转站**（Firebase 云端只能看到 `IME1` 密文与最小路由字段）。

#### 7.6.1 端到端中转拓扑

```text
[App (Android / iOS) — :im-transport-firebase]
  │ 1. 用户通过 Firebase Auth 登录，持有个人 Firebase ID Token（1h 自动刷新）
  │ 2. 用 IME1 + DSK_c2s 加密消息
  │ 3. 写入上行队列（RTDB 顶层拆树）：/c2s/{uid}/{cmid} = { v, dir:"c2s", did, cmid, cid, ..., sealed }
  ▼
[Firebase 云端（Google 官方公网 HTTPS / WSS 域名，无需自有域名）]
  │ 云端 Security Rules 强制执行按 uid 隔离：
  │   - 用户 A 只能 create 自己的 /c2s/{uid_A}、read 自己的 /s2c/{uid_A}
  │   - 用户 A 绝对无法读/写/删/刷爆用户 B 的路径，也无法伪造 s2c 回复
  ▼
[你的内网 / 本地服务器（纯出站长连接，无需公网 IP 或域名）]
  │ 4. 通过 Firebase Admin SDK（Service Account 密钥仅在服务端）只监听 /c2s（绝不监听含 s2c 的父节点）
  │ 5. 毫秒级收到新消息 → 本地 DB 幂等落库 → 解密 IME1 → 业务处理
  │ 6. 用新 CEK + 目标设备 DSK_s2c 加密新消息 → 写入 /s2c/{uid}/{deviceId}/{paddedSyncSeq}
  │ 7. 确认 /s2c 写入成功后，再删除 /c2s/{uid}/{cmid}（崩溃自动重放，零丢消息）
  ▼
[App (Android / iOS)]
  │ 8. 长连接增量监听 /s2c/{uid}/{deviceId}（orderByKey().startAfter(lastAckedPaddedSeq)，零重复拉取！）
  │ 9. 解密 IME1 → 写入本地 LSK 加密 ImStore → 通知 UI 展示 → 推进 /cursors/{uid}/{deviceId}
```

#### 7.6.2 Realtime Database（RTDB）vs Cloud Firestore 选型对比

| 维度 | **Realtime Database（RTDB，纯中转站首选）** | **Cloud Firestore（兼顾查询与分页）** |
|---|---|---|
| 数据模型 | 单棵 JSON 树，极轻量 | Collection / Document，支持复合索引与分页 |
| 延迟与连接 | 单条 WSS 长连接，几十毫秒级，原生 `onDisconnect()` 在线态 | 百毫秒级实时监听，离线缓存能力强 |
| **计费模型（关键）** | **按流量 + 存储计费（不按读写次数！）**；免费 10GB/月下载 ≈ **300 万条 3KB 密文**（服务端+客户端各读一次则约 150 万条），不是"千万级" | **按文档读写次数计费**（免费 5 万读/日、2 万写/日，高频队列易触发账单） |
| 服务端监听方式 | 监听 `/im/c2s`（或按分片 `/im/c2s_shard_{0..N}` 监听） | `collectionGroup("c2s")` 一条查询直接监听全量用户的上行集合 |
| 推荐定位 | **服务端已有 Postgres/本地存储，Firebase 只做高速密文中转队列（读走即删）** | 希望早期零自建历史表、直接利用 Firestore 做简单历史拉取与分页 |

- **默认推荐**：若服务端只把 Firebase 当“发→读→回”中转站，优先选 **Realtime Database**（延迟最低、无读写次数计费刺客）；若希望代码最简单（`collectionGroup` 一行监听全用户）且初期日消息量 < 1 万条，**Cloud Firestore** 极快上手。两者在 `:im-transport-firebase` 内部仅隔一层极薄的 `FirebaseRelayDriver` 适配器，可随时切换。

#### 7.6.3 路径设计与异步握手闭环

- **canonical `conversationId`**：`fb:<userId>:main`（v1 单用户 1:1 确定性格式，如 `fb:owner:main`，两端同算，直接进 `IME1` AAD；多会话/群聊时由服务端在 `device.registered` / `conversation.created` 下发 `fb:<convId>`）。
  - **不要**把会随重装变化的 `deviceId` 或按队列区分的 per-device `uid` 放进 `conversationId`（重装会断链，且发送方/接收方 `uid` 不同会导致 AAD 对不上）。
- **路径布局（RTDB 顶层按方向拆树，彻底避免 BE 监听全库拉爆；Firestore 保留每用户子集合 + `collectionGroup`）**：
  - **RTDB（推荐纯中转队列，顶层拆树）**：
    - 握手请求：`/handshake_req/{uid}/{nonce}`（App 写 `im.control.v1`；BE 仅监听 `/handshake_req`，回写完即删）
    - 握手响应：`/handshake_res/{uid}/{nonce}`（BE 写 SIK 签名的响应，App 监听自己的节点）
    - 上行消息：`/c2s/{uid}/{cmid}`（App 写 `IME1` 信封；**BE 只监听 `/c2s`，绝不监听含 `s2c` 的父节点**，且必须按“本地 DB 幂等落库 → 处理 → 回复写入 `/s2c` 成功 → 最后删除 `/c2s/{uid}/{cmid}`”顺序执行，重启零丢消息）
    - 下行消息：`/s2c/{uid}/{deviceId}/{paddedSyncSeq}`（key 用 **12 位补零单调 `syncSeq`**，如 `"000000000042"`；**App 端必须用 `orderByKey().startAfter(lastAckedPaddedSeq)` 增量监听**，冷启动/断网重连零重复拉取）
    - 游标：`/cursors/{uid}/{deviceId}`（App 落盘后写单调递增的 `lastAckedSyncSeq`）
  - **Firestore（备选，集合文档模型）**：`/im_users/{uid}/handshake_req|handshake_res|c2s/{id}`、`/im_users/{uid}/s2c/{deviceId}/items/{paddedSyncSeq}`、`/im_users/{uid}/cursors/{deviceId}`（BE 用 `collectionGroup("c2s")` 与 `collectionGroup("handshake_req")` 监听，不扫描 `s2c`）。
  - **重复写幂等处理**：`!data.exists()` 的规则会让超时重试返回 `PERMISSION_DENIED`。客户端必须把 **`PERMISSION_DENIED` on an already-existing `cmid`** 当成"中转站已接受"，转入等 `s2c` ack 状态，**不要**标 `Failed` 或换新 `cmid` 重发。
  - **大附件（> 64 KiB）**：直传 **Firebase Storage** `/im_blobs/{uid}/{attachmentId}/{chunkIndex}`（密文 `IMA1` 分块，由 Storage Rules 锁死 `request.auth.uid == uid`）。

#### 7.6.4 生产级 Security Rules（直接可用）

**Firestore Rules：**

```javascript
rules_version = '2';
service cloud.firestore {
  match /databases/{database}/documents {
    match /im_users/{uid}/handshake_req/{nonce} {
      allow create: if request.auth != null && request.auth.uid == uid
                    && request.resource.data.size() <= 16;
      allow read, update, delete: if false;
    }
    match /im_users/{uid}/handshake_res/{nonce} {
      allow read: if request.auth != null && request.auth.uid == uid;
      allow write: if false;
    }
    match /im_users/{uid}/c2s/{cmid} {
      allow create: if request.auth != null && request.auth.uid == uid
                    && request.resource.data.sealed is string
                    && request.resource.data.sealed.size() <= 65536;
      allow read, update, delete: if false;
    }
    match /im_users/{uid}/s2c/{deviceId}/items/{msgId} {
      allow read: if request.auth != null && request.auth.uid == uid;
      allow write: if false;
    }
    match /im_users/{uid}/cursors/{deviceId} {
      allow read: if request.auth != null && request.auth.uid == uid;
      allow create: if request.auth != null && request.auth.uid == uid
                    && request.resource.data.lastAckedSyncSeq is int;
      allow update: if request.auth != null && request.auth.uid == uid
                    && request.resource.data.lastAckedSyncSeq >= resource.data.lastAckedSyncSeq;
    }
  }
}
```

**Realtime Database Rules（对齐顶层按方向拆树）：**

```json
{
  "rules": {
    "handshake_req": {
      "$uid": {
        "$nonce": {
          ".write": "auth != null && auth.uid === $uid && !data.exists()",
          ".read": false
        }
      }
    },
    "handshake_res": {
      "$uid": {
        ".read": "auth != null && auth.uid === $uid",
        ".write": false
      }
    },
    "c2s": {
      "$uid": {
        "$cmid": {
          ".write": "auth != null && auth.uid === $uid && !data.exists() && newData.child('sealed').isString() && newData.child('sealed').val().length <= 65536",
          ".read": false
        }
      }
    },
    "s2c": {
      "$uid": {
        ".read": "auth != null && auth.uid === $uid",
        ".write": false
      }
    },
    "cursors": {
      "$uid": {
        "$deviceId": {
          ".read": "auth != null && auth.uid === $uid",
          ".write": "auth != null && auth.uid === $uid && newData.isNumber() && (!data.exists() || newData.val() >= data.val())"
        }
      }
    }
  }
}
```

#### 7.6.5 工程约束与边界

- **遵循 ADR 0011（vendor-backed 模块边界）**：`:im-transport-firebase` 将 `firebase-database` / `firebase-firestore` 全部放在 `implementation`，**绝不**在公开 API 中暴露任何 `com.google.firebase.*` 类型；`FirebaseDatabase.getInstance()` 延迟查找而非塞进构造器。
- **防堆积清理**：服务端每消费完一条 `c2s` 记录并落盘后立即删除云端 `c2s` 节点；已确认 `ack` 且超过保留窗口（如 7 天）的 `s2c` 节点由服务端后台定时 GC，防止 Firebase 存储无限增长。
- **服务端防多实例重复消费**：多实例部署时对 `c2s/{uid}/{cmid}` 先走本地 DB `INSERT ... ON CONFLICT DO NOTHING`（唯一键 `(deviceId, cmid)`）抢锁，保证严格一次处理。
- **网络地域边界（重要）**：Firebase **官方不支持中国大陆**，Auth/RTDB/Firestore 都依赖 Google 端点，通常不可达；用代理能通也不等于可生产/合规。**国内零付费不要选 Firebase**：走 Slack transport（如果 Slack 可访问）或自建 relay + 免费隧道（见 §2.4、`im-server-interaction.md` §9）。海外/有稳定国际网络时 Firebase Spark 免费额度足够单设备小量；若后续要国内版，新增 `:im-transport-mqtt`（如 EMQX Cloud）或 `:im-transport-relay` 实现同一 `ImTransport` 接口即可，上层零改动。
- **iOS 侧没有 Firebase SDK 依赖**：`Package.swift` 当前 `dependencies: []`（ADR 0017 的零三方依赖取向）。`AppKitIMTransportFirebase` 只有两条路：
  1. **纯 REST/SSE**：Firebase Auth REST 换 ID Token + RTDB REST streaming（`Accept: text/event-stream`）+ `PUT`/`DELETE`，零 SDK；但 Firestore 的实时监听是 gRPC `Listen`，REST 不支持，所以 iOS 若走纯 REST 只能选 **RTDB**。
  2. **明确登记覆盖缺口**：iOS v1 不提供 Firebase transport，只提供 `AppKitIMTransportRelay`/`AppKitIMTransportSlack`；在 `docs/ios-architecture.md` 的"覆盖缺口"里写清楚原因。
  **不要**为了对齐 Android 悄悄往 `Package.swift` 加 Firebase iOS SDK——那会破坏 ADR 0017 的零三方依赖规则，需要单独 ADR。
- **Firebase 队列在服务端宕机时会增长**：RTDB 没有 TTL，Firestore 有 TTL 策略。服务端必须配 `c2s` 的最大堆积告警 + 定时 GC（超过 N 小时未处理的 `c2s` 标记 `orphan` 并告警），否则一次长宕机可能把免费额度吃穿。`s2c` 同理：按 `cursors/{deviceId}` 的保留窗口 GC。
- **离线缓存的单一真相**：Firebase SDK 自带离线队列（RTDB `keepSynced`/本地写入、Firestore 离线缓存），`:core-im` 又有 outbox。两者不能同时重试同一条消息：**v1 只让 `:core-im` 的 outbox 负责重试**，Firebase SDK 的离线写入只作为传输层缓冲，`cmid` 相同，靠 `c2s/{cmid}` 幂等收敛。
- **Firebase Auth 是前置条件**：`:im-transport-firebase` 需要 per-user Firebase ID Token；如果 app 只有 Slack OAuth、没有 Firebase Auth，走 Firebase transport 必须补一次 **Firebase custom token 交换**（服务端用 Slack 身份换 Firebase custom token），否则 Security Rules 的 `request.auth.uid` 为空，读写全被拒。**不要**为了省这一步把规则放宽成 `auth != null`。
- **`:im-transport-firebase` 不直接依赖 `firebase-auth`**：它接受宿主注入的 `ImTokenProvider`（返回 Firebase ID Token），由 `:auth-firebase` 的 `AuthTokenProvider` 适配；这样既满足 ADR 0011（不暴露 vendor 类型），也避免 transport 和 auth 模块互相耦合。
- **Rules 必须跑 Emulator 测试**：`rules_version = '2'` 的 Firestore Rules 和 RTDB Rules 都是代码，必须用 **Firebase Emulator Suite + `@firebase/rules-unit-testing`** 在 CI 跑：跨 `uid` 读写拒绝、`sealed > 64KiB` 拒绝、重复 `cmid` 行为、`cursors` 单调性。**不要**只靠人读 YAML 判断规则正确——`newData.child('sealed').val().length` 这类表达式在 RTDB rules 里是否合法，只有 emulator 能告诉你。
- **`cursors` 防倒退**：客户端可以写 `cursors/{deviceId}`，理论上能把游标推到未来、让服务端 GC 掉未读的 `s2c`。规则里加 `newData.val() >= data.val()`（或服务端校验 `cursor <= max(s2c.syncSeq)`），否则是一个自伤型 DoS。
- **`c2s` 删除后的去重保留**：服务端消费完删除 `c2s/{cmid}` 后，`!data.exists()` 会允许同 `cmid` 再写一次。服务端必须把 `(uid, cmid)` 的去重记录保留 **≥ 7 天**（或与 `s2c` 保留窗口一致），否则"删了再重试"会被当成新消息再处理一遍。
- **Firestore `collectionGroup("c2s")` 的规模边界**：一条 `collectionGroup` 监听全量用户最省代码，但用户多时单监听器有 fan-out/延迟上限，且每个文档读取都计费。**RTDB 用 `/im/c2s_shard_{0..N}` 分片；Firestore 按 `uid` 哈希分片，或在服务端按用户分片监听**。不要假设"一条查询监听全世界"能撑到十万用户。
- **地域只能建库时选**：RTDB/Firestore 的 location 创建后**不可改**。按主要用户选（如 `asia-southeast1`、`us-central1`），并在 ADR 里记录；不要等上线后才发现数据驻留不合规。
- **Admin SDK Service Account 是全局密钥**：只在服务端 KMS/Secret Manager，绝不进仓库/CI 日志；定期轮换并审计。它是"零全局密钥进 APK"的另一半——APK 里没有，服务端必须有。
- **成本/配额护栏**：RTDB 免费 10GB/月下载、1GB 存储；Firestore 免费 50k 读/日、20k 写/日。必须配 **预算告警 + 每 `uid` 速率限制 + `c2s` 最大堆积告警 + 附件大小上限**；否则一次刷接口或一次服务端长宕机就能把免费额度吃穿。
- **APK 体积**：`firebase-database` / `firebase-firestore` 二选一（不要两个都进），全部 `implementation`；如果 APK 体积敏感，优先 `:im-transport-relay` 或 `:im-transport-slack`。`:im-transport-firebase` 的 README 要写清"只引 `:core-im` 不会带 Firebase"。

**Firebase 错误 → `ImError`：**

| Firebase 错误 | `ImError` | 可重试 |
|---|---|---|
| `PERMISSION_DENIED`（首次写） | `NotAuthenticated` / `Protocol` | 重新登录/换 token 后一次 |
| `PERMISSION_DENIED`（`cmid` 已存在） | 视为已接受，进入等 ack | — |
| `UNAVAILABLE` / `NETWORK_ERROR` | `Network` | 是 |
| `DEADLINE_EXCEEDED` | `Timeout`（映射到 `Network` 或独立） | 是 |
| `RESOURCE_EXHAUSTED` | `RateLimited` | 是（退避） |
| `FAILED_PRECONDITION`（索引缺失） | `Protocol` | 否（运维补索引） |
| `INVALID_ARGUMENT` | `Protocol` | 否 |
| `UNAUTHENTICATED` | `NotAuthenticated` | 否（先登录） |

### 7.7 能力差异表

见 §4.3。新增通道时，先填这张表，再写适配器；**客户端不为任何通道加 `if (provider == SLACK)`**。

---

## 8. 端到端流程

### 8.0 先看你是哪条路径

| 路径 | 客户端 | 服务端 | 消息最终落到哪 |
|---|---|---|---|
| **Firebase 作为 transport（无域名推荐 ⭐）** | `FirebaseTransport`（RTDB/Firestore 长连接） | Admin SDK 出站监听 + 解封 + 重封写回 `s2c` | 回到 app；Firebase 只见密文 |
| **Slack 作为 transport（个人私有自用）** | `SlackTransport`（个人 `xoxb-` / B1 OAuth） | 轮询/Socket Mode 读 + 解封 + 重封回写 | 回到 app；Slack 只是管道 |
| **Slack/WhatsApp/飞书作为 channel** | `FirebaseTransport` / `RelayTransport` | `ImChannelAdapter` 把明文投给外部平台用户 | 外部平台里的真人 |
| **Relay（有域名/托管后）** | `RelayTransport` | 网关 WSS + 可选 channel 适配器 | 原生用户 / 外部通道 |

下面 §8.1/§8.2 的步骤对三条路径都成立，区别只在"网关出站"那一步是 `SlackTransport.publish`（管道）还是 `SlackAdapter.postMessage`（通道）。

### 8.1 发消息（客户端 → Slack）

```
User → :feature-im 输入
  → ImClient.send(draft)
    → 生成 clientMessageId（ULID），写入 ImStore outbox（Sending）
    → ImSealer.seal(plaintext, aad, CEK, DSK) → sealed
      → POST /v1/conversations/{id}/messages {clientMessageId, sealed}
        → 网关验 deviceToken/DSK，解 CEK，验 AAD，分配 messageId/seq
        → 落 messages(sealed_body, cek_wrapped_by_kek) + conversation_events(sync_seq)
        → 入 channel_deliveries(PENDING)，返回 200 {messageId, seq, syncSeq, pending_channel}
    → ImStore.markSent(message)（状态 Sent）
    → UI 显示"已发送"，但 channel 状态是 pending

网关异步：
  → SlackAdapter.postMessage(plaintext, channel, metadata={cmid: clientMessageId})
  → 成功：channel_deliveries(SENT, externalMessageId=ts)
        → WS 推 {"t":"receipt"/"message_updated", delivery:"sent"}
        → 其他在线设备收到 envelope（用其当前活跃 DSK_s2c 实时包裹 CEK）
  → 失败：channel_deliveries(FAILED, retryable)
        → WS 推 channel_status / message_updated(delivery:"failed")
        → 客户端显示"已发送但通道失败"，提供"重试"（重试走服务端，不重发客户端消息）
```

**关键点：** `send` 成功只代表"服务端收下了"，不代表"Slack 收到了"。UI 必须区分这两层状态，否则用户会以为对方已经看到。

### 8.2 收消息（Slack → 客户端）

```
Slack → POST /webhooks/slack/events
  → 验签 → 去重(event_id) → 先落持久化队列再 3s 内回 200 → 解析 message
  → 映射身份/会话（影子用户如需要）→ 生成 messageId/seq/syncSeq
  → 生成 CEK，seal 一次（origin=1，contentType/kind 按事件）
  → 落 messages(sealed_body, cek_wrapped_by_kek) + conversation_events(sync_seq)
  → 对每个在线设备用其当前 DSK_s2c 实时包裹 CEK 并推 WS；离线设备等重连按 syncSeq 实时包裹补发
  → 客户端验 AAD → 解 CEK → 解正文 → 用 LSK 加密写 ImStore
  → 发 ack{contiguousSyncSeq}
```

### 8.3 失败/重试

| 失败点 | 谁重试 | 怎么重试 |
|---|---|---|
| 客户端网络断了 | 客户端 | outbox 指数退避，带同一 `clientMessageId` |
| 服务端收到但响应丢了 | 客户端 | 同上；服务端解封比对 `payload_mac` 幂等返回原 `messageId` |
| 服务端落库失败 | 服务端 | 事务回滚，客户端收到 5xx，可重试 |
| Slack API 429/5xx | 服务端 | `channel_deliveries` 重试，读 `Retry-After`，超时前先查 `metadata.cmid`，同 channel 串行 |
| Slack 永久错误（`channel_not_found`） | 服务端 | 标 `FAILED`，推 `channel_status`；不重试 |
| webhook 处理失败 | 厂商会重试 | 先落库/入持久队列成功再在 3s 内回 200；worker 失败进 `outbox` 重试，幂等键防重 |
| 设备离线 | 服务端 | 记 `device_cursors(last_acked_sync_seq)`；重连后按 `syncSeq` 实时用新 `DSK_s2c` 包裹补发 |

### 8.4 多设备 / 离线 / 重连

- 每个设备独立 `device_cursors(last_acked_sync_seq)`；新设备登录从 `GET /v1/sync` 拿 bootstrap，再按需拉历史（服务端按当前 `DSK_s2c` 实时包裹 CEK）。
- 发送方设备 A 发的消息，设备 B 通过 fan-out 收到（`direction=Outgoing`，`sender.deviceId` 是 A）。
- 离线设备重连：`subscribe` 带 `lastSyncSeq`；服务端按 `conversation_events` 实时包裹补发（含编辑/撤回）；超过阈值 → `resync_required` → REST 分页。
- 同一 `messageId` 在多个设备上解密后的明文一致；`ImStore` 按 `messageId` 去重。
- 撤销设备：服务端删该设备 DSK 与 `device_cursors`；它再连上来会 `DEVICE_REVOKED`，客户端销毁 `LSK` 并清库。

### 8.5 编辑 / 删除 / 反应 / 已读

- 编辑：客户端发新 `sealed` + `editTargetMessageId` + `editVersion+1`；AAD 绑定原消息 id；服务端更新 `messages` 并追加一条新 `syncSeq` 的 `conversation_events(message_edited)`（确保离线设备上线能补到编辑）。Slack 走 `chat.update`；WhatsApp 不支持 → `UnsupportedContent`/能力矩阵禁用。
- 删除：服务端标 `deleted_at` 并追加一条新 `syncSeq` 的 `conversation_events(message_deleted)`；Slack 走 `chat.delete`；WhatsApp 不支持 API 撤回。
- 反应：走服务端 REST，适配器调厂商；反应事件同样写 `conversation_events(syncSeq)` 推送给所有设备。
- 已读：客户端 `markRead(upToSeq)`；服务端更新 `conversation_members.last_read_seq`；Slack 没有已读回执 → 只更新本地/我们的多设备，不调 Slack；WhatsApp/飞书按能力调厂商。

### 8.6 Slack transport 端到端时序（v1：个人私有自用，1:1、单设备、顶层消息）

**前提**：仅限个人私有 Workspace 自用；app 已配置个人 `xoxb-`（B2）或完成 B1 User OAuth；服务端已建专用频道 `C...` 并在配置里指向它；控制频道 `Cctl...` 单独。

**A. 启动 / 握手**

```
app                          Slack                        服务端
 |-- device.register(control) ->|                            |
 |                              |<- 轮询/Socket Mode 读到 ----|
 |                              |--- device.registered ------>|
 |<- 轮询控制频道 --------------|                            |
 |-- session.request(control) ->|                            |
 |                              |<- 轮询/Socket Mode 读到 ----|
 |                              |--- session.response ------->|
 |<- 轮询控制频道 --------------|                            |
 |  DSK 派生；开始发 IME1        |                            |
```

- 控制消息是 `im.control.v1` 明文 JSON + DIK/SIK 签名，不含正文（§5.3.1）。
- 控制频道和消息频道分开；控制消息不进 `ImStore`。

**B. app 发消息**

```
app:
  conversationId = "slack:<teamId>:<channelId>"          # v1 无 thread
  draft = ImDraft(conversationId, content, clientMessageId, clientSentAtMillis)
  sealed = Ime1.seal(plaintext, aad(conversationId, clientMessageId, clientSentAtMillis, ...), CEK, DSK_c2s)
  envelopeJson = compactJson({
    v: 1, dir: "c2s", did: deviceId, cmid: clientMessageId,
    client_sent_at: clientSentAtMillis, kind: "text", edit_version: 0,
    sealed: base64(sealed)
  })                                                     # 校验总长 <= 3500 字符
  POST https://slack.com/api/chat.postMessage
    { channel: "<channelId>", text: envelopeJson,
      metadata: { event_type: "im_sdk_msg", event_payload: { cmid: clientMessageId, dir: "c2s", did: deviceId } },
      unfurl_links: false, unfurl_media: false }
  -> ok:true, ts="1733310000.123456"
  ImStore.markSent(ts)
```

- 幂等不靠 Slack 会忽略的 `client_msg_id`：超时重试前先调 `conversations.history(oldest=attemptStartTs, limit=10)` 核对 `metadata.event_payload.cmid` 是否已落频道，确认不存在再重发。
- `Sent` 只代表 Slack 收下了，不代表服务端处理了。

**C. 服务端读 / 处理 / 回写**

```
服务端 ingress（轮询 / Socket Mode）
  -> 读到 message（text=envelopeJson）
  -> 严格按外层 dir 过滤：仅消费 dir == "c2s"（⚠️ B2 模式下 app 与服务端共用同一 xoxb-，严禁按 bot_id == self 过滤！）
  -> 解析外层路由字段 + IME1 header；conversationId = "slack:<teamId>:<channelId>"
  -> 用 (did, dskId) 查 DSK_c2s；验 AAD_wrap(dir=c2s) 解 CEK；用完整路由字段重建 AAD 解正文
  -> 业务处理（生成回复）
  -> 生成新 CEK；用目标设备活跃 DSK_s2c 实时包裹（同步写入目标 dskId 与 AAD_wrap(dir=s2c)）
  -> chat.postMessage(channel, text=compactJson({v:1, dir:"s2c", to_did:did, origin:1, ...}),
       metadata={event_type:"im_sdk_msg", event_payload:{cmid:"srv:"+hash(...), dir:"s2c", to_did:did}})
  -> 记录 channel_deliveries(SENT)
```

- 服务端回复同样通过 `metadata.event_payload.cmid`（`srv:<hash>`）+ 历史回查保证幂等。
- 服务端回复在 `IME1.flags` 标 `origin = 1`（`senderDeviceId = ""`），外层 JSON 标 `dir = "s2c"`、`to_did = targetDeviceId`。

**D. app 读回复**

```
app 轮询（间隔 >= 5s，空闲退避至 15–30s，避免触发非 Marketplace App 429 限流）：
  GET conversations.history?channel=<channelId>&oldest=<lastTs>&inclusive=false&include_all_metadata=true&limit=100
  -> 逐条解析外层 envelopeJson
  -> 仅消费 dir == "s2c" && to_did == self（忽略所有 c2s 与发给其他设备的消息）
  -> 用本地活跃 DSK_s2c 解 CEK / 验 AAD / 解正文；用 LSK 加密写 ImStore；lastTs = 最新 ts
  -> 可选：回一条 ack 控制消息（服务端据此标 Delivered）
```

- v1 所有消息在频道顶层，不 thread；`conversations.history` 足够。
- **Slack transport 下 `ImClient.history` / `resync` 走 `conversations.history`，不走 §6 的 `/v1/sync`**；`resync` 就是 `oldest=lastTs` 补洞。
- 线程 Phase 3：需要 `conversations.replies` 逐 thread 拉取。
- app 轮询间隔 5s 起步，退避到 10–30s；429 读 `Retry-After`。
- **规模边界**：多个 app 共用一个 `xoxb-` 轮询同一频道会共享 Slack 配额；v1 只适合个人/内部。上规模后 app 改轮询我们的服务端或走 FCM/APNs。

**E. 投递状态**

| 状态 | 来源 | Slack transport 下 |
|---|---|---|
| `Sent` | `chat.postMessage` `ok:true` | ✅ |
| `Delivered` | 服务端处理完回一条 ack 控制消息 | 可选；没有 ack 就停在 `Sent` |
| `Read` | Slack 无 bot 已读回执 | ❌ 不要画"已读" |
| `Failed` | `ok:false` + error / 网络 | ✅ 按 §7.3.1 错误表 |

**F. 切换到 Socket Mode 改哪一步**

- 只改 **C 的 ingress**：`SlackPollingIngress` → `SlackSocketModeIngress`；A/B/D 不变。
- **不改变** app 的 D 轮询；要让 app 不轮询，另做 **FCM/APNs 推送**（Phase 3）或 RTM（user token，legacy）。
- 断线期间用轮询补洞；两者共用 `event_id`/`ts` 去重。

**G. 多设备 / 群聊（v1 不做）**

- v1 一个账号一台设备；服务端回复只包这一台。
- Phase 3：per-conversation key（CK）或"每设备一条 Slack 消息"；群聊需要把每个成员的设备都包进去。
- 线程 Phase 3：`thread_ts` + `conversations.replies`；`conversationId` 追加 `:<threadTs>`。

### 8.7 Firebase transport 端到端时序（无域名生产路径）

**和 §8.6 的区别**：app 不直接读写 Slack；app ↔ Firebase ↔ 服务端，Slack 在服务端作为 **channel**（§7.3.2）或纯下游。

**A. 启动 / 握手**

```
app --(Firebase Auth ID Token)--> Firebase (RTDB 顶层拆树)
  -> write /handshake_req/{uid}/{nonce}   {op:"device.register", ...}
  <- read  /handshake_res/{uid}/{nonce}   {op:"device.registered", ...}
  -> write /handshake_req/{uid}/{nonce2}  {op:"session.request", ...}
  <- read  /handshake_res/{uid}/{nonce2}  {op:"session.response", ...}
  -> 派生双向 DSK_c2s / DSK_s2c
```

**B. app 发消息**

```
app:
  conversationId = "fb:<userId>:main"                     # v1 单用户 1:1 确定性格式（如 fb:owner:main）
  sealed = Ime1.seal(plaintext, aad(conversationId, clientMessageId, clientSentAtMillis, ...), CEK, DSK_c2s)
  set /c2s/{uid}/{cmid} = { v:1, dir:"c2s", did, cmid, cid, origin:0, client_sent_at, kind, edit_version:0, sealed }
  # 安全规则：auth.uid == uid, !data.exists(), sealed <= 64KiB
  -> 本地 outbox(Sending)；写入成功 -> Sent
```

- 规则 `!data.exists()` 让重试返回 `PERMISSION_DENIED`；把它当"已接受"，等 s2c ack，不要重发（§7.6.3）。

**C. 服务端读 / 处理 / 回写**

```
服务端 Admin SDK 只监听 /c2s（绝不监听含 s2c 的父节点）
  -> 收到 child_added（本地 DB 唯一键 (deviceId, cmid) 幂等去重）
  -> 解封：conversationId = "fb:<userId>:main"；用 (did,dskId) 查 DSK_c2s；验 AAD_wrap 与 AAD
  -> 落权威库 messages(sealed_body, cek_wrapped_by_kek) + conversation_events(sync_seq)
  -> 业务处理（生成回复）
  -> 生成新 CEK，用目标设备活跃 DSK_s2c 实时包裹（同步写入目标 dskId，origin=1，senderDeviceId=""）
  -> set /s2c/{uid}/{deviceId}/{paddedSyncSeq} = { v:1, dir:"s2c", origin:1, ..., sealed }
  -> 【确认 /s2c 写入成功后】再删除 /c2s/{uid}/{cmid}；失败进 outbox 重试
```

**D. app 读**

```
app 长连接增量监听 /s2c/{uid}/{deviceId}（orderByKey().startAfter(lastAckedPaddedSeq)）
  -> child_added -> 解析外层 JSON 与 IME1（用本地活跃 DSK_s2c）
  -> 解 CEK/验 AAD/解正文 -> 用 LSK 加密写 ImStore
  -> 仅在连续无缺口时更新 /cursors/{uid}/{deviceId} = contiguousSyncSeq
  -> 服务端按 cursor GC 已 ack 的历史 s2c
```

**E. 投递状态**

| 状态 | 来源 |
|---|---|
| `Sent` | `c2s/{cmid}` 写入成功（或 `PERMISSION_DENIED` 已存在） |
| `Delivered` | 服务端写回 `s2c` 且 app 读到 |
| `Read` | 可选，对方 app 回 `receipt` s2c |
| `Failed` | 写入失败/解封失败/通道失败（`s2c` 控制帧） |

**F. 和 Slack transport 的取舍**

- Firebase transport 不需要 app 持 `xoxb-`，Slack 只在服务端；多设备、实时、限流都解决。
- 代价：多一个 Firebase 项目/Auth/计费/地域/规则测试；app 不再直接读 Slack，Slack 只是下游 channel。
- 个人/内部只想"最快跑通"：Slack transport（§8.6）更简单；对外生产：Firebase transport（本节）。

---

## 9. 与现有模块的接线

### 9.1 `:core-net`

- HTTP：`HttpClientFactory.retrofit(baseUrl, client)` + `safeApiCall`；`RetryInterceptor` 只重试幂等方法，IM 的 `POST /messages` 不幂等，所以**不要**把发送请求交给 `RetryInterceptor`——用 outbox + `clientMessageId` 自己重试。
- WS：`WebSocketFactory.webSocketOkHttpClient(base)` 派生专用 client（`callTimeout(0)`/`readTimeout(0)`），`WebSocketFactory.create(...)`；`tokenProvider` 用 `WebSocketTokenProvider` 提供 `deviceToken`。
- 网络状态：`NetworkMonitor.isOnline()` 接到 `WebSocketFactory.create(onlineSignal=...)`；离线时暂停 outbox，恢复时先 `resync` 再发。

### 9.2 `:core-auth` / 登出（修复 ANR 与账号切换串号泄露）

`:im-hilt` **不**依赖 `:core-auth`（避免三向桥）。宿主在 `:app/di/` 里做三件事：绑定 transport、注册 `SessionScopedStore`、把登录态接到 `ImClient`。

> **v1 App 无用户 Auth 时**：不接 `:core-auth`，宿主直接 `ImClient.connect()`，走 `im-auth-without-app-auth.md` 的 **DIK + enrollment code**；上面的 `authRepository` 接法只在以后接入账号体系时启用。两条路径共用同一个 `ImClient`/`ImTransport`/`ImSealer`，不需要改协议。

**防 ANR + 防串号硬规则**：禁止在主线程上写 `runBlocking { store.clear() }`，更不能在在途网络请求尚未取消时清库（否则在途回包会把旧用户 A 的消息写进刚清空的库、被紧接着登录的用户 B 读到）。正确顺序由单调递增的 `sessionEpoch` + 挂起清理保证：

```kotlin
// 登出 / 切换账号的严格串行顺序（全部在 ioDispatcher 上执行，绝不阻塞主线程）：
// 1. sessionEpoch.incrementAndGet()  — 立刻使所有在途回调失效（写 store 前检查 epoch 一致）
// 2. transport.close() + sessionJob.cancelAndJoin() — 等待在途协程彻底结束
// 3. zeroizeMemoryDsk() + keyStore.deleteLocalStorageKey() — 清除内存 DSK 并密码学擦除 LSK
// 4. store.clear() — 清空本地表；新用户的 imClient.connect() 必须等待此清理 Mutex 释放

@Provides @IntoSet
fun provideImSessionStore(coordinator: ImSessionCoordinator): SessionScopedStore =
    SessionScopedStore { coordinator.drainAndClear() }   // 内部切 Dispatchers.IO，带 Mutex 串行化

// 登录态驱动（伪代码，放在 app 的 session 协调器里）
authRepository.authState
    .onEach { state ->
        when (state) {
            is AuthState.SignedIn -> {
                val idToken = authTokenProvider.currentIdToken(forceRefresh = false)
                if (idToken != null) coordinator.startSession(idToken) else coordinator.drainAndClear()
            }
            is AuthState.SignedOut -> coordinator.drainAndClear()
            AuthState.Unknown -> Unit
        }
    }
    .launchIn(appScope)
```

`:core-auth` 的 `drainSession(stores)` 会在状态翻成 `SignedOut` **之前**触发清理，配合 `sessionEpoch` 与 `Mutex`，彻底保证用户 B 读不到用户 A 的任何残留。

> **已落地**：`core-im/android/src/main/kotlin/io/sanato/appkit/core/im/ImSessionCoordinator.kt` 就是这个顺序的实现（`epoch++ → transport.close() + cancelChildren → sessions.invalidate() → store.clear()`，全程 `Mutex` 串行）。宿主在 `:app` 里把它包成 `SessionScopedStore { coordinator.drainAndClear() }`。⚠️ 传入的 `scope` 必须是 **IM 专用**作用域（`@ImScope`），不能是全局 app scope——`cancelChildren()` 是刻意粗暴的。

### 9.3 `:core-files`

附件缓存可以复用 `:core-files` 的原子写/路径安全/目录迁移；但 transport 模块依赖它会多一条跨 Tier-1 边。v1 用宿主注入的 `ImBlobStore`；如果宿主已有 `:core-files`，写一个 20 行的适配器即可（不新增 SDK 模块）。Phase 3 再评估是否让 `:im-store-sqlite` 或 transport 直接依赖 `:core-files`。

### 9.4 `:core-telemetry`

- 传输耗时：复用 `:net-telemetry-hilt`（HTTP/WS 的 `NetworkMetricsSink` 已经覆盖）。
- IM 业务事件：`im_send_attempt`/`im_send_ack`/`im_receive`/`im_decrypt_failed`/`im_resync`/`im_channel_error`，通过宿主的 `Telemetry.event(...)` 上报；`:core-im` **不**依赖 `:core-telemetry`（保持 Tier-1 干净），由 `:app` 或 `:im-hilt` 的可选回调接入。
- **不要**把消息正文/标题/用户输入放进 telemetry；只放 id 的哈希或长度。

### 9.5 推送

- 服务端发 FCM data-only / APNs `content-available`：`{type:"im", conversationId, eventId, seq}`，**无明文**。
- 客户端收到后：连 WS / 拉 `GET /messages?afterSeq=`，解密后再决定是否发本地通知。
- 富通知（带正文）需要通知扩展能拿到 DSK；DSK 不持久化，所以 v1 只做"新消息"通用通知。Phase 5 再设计"Keychain/Keystore 包裹的短期 DSK + 通知扩展解密"。
- 推送 token 注册：`POST /v1/devices` 时带；换 token 时 `PATCH /v1/devices/{id}`。

### 9.6 Hilt / 组合根

`:im-hilt` 的 `ImModule` 提供（已落地：`im-hilt/android/src/main/kotlin/io/sanato/appkit/im/hilt/ImModule.kt`；宿主必须提供 `ImTransport`/`ImClientContext`/`ImSessionProvider`/`@ImScope CoroutineScope`，详见 `im-hilt/android/README.md`）：

```kotlin
@Provides @Singleton fun imClient(...): ImClient
@Provides @Singleton fun imSealer(keyStore: ImDeviceKeyStore): ImSealer
@Provides @Singleton fun imStore(): ImStore = InMemoryImStore()
@Provides @Singleton fun imTokenProvider(...): ImTokenProvider
// 不提供 ImTransport：宿主选一个，三行 @Binds
// @Binds @Singleton fun imTransport(impl: SlackTransport): ImTransport
```

宿主覆盖 `ImStore` 时 `exclude()` 或用自己的 `@Binds`；README 写清楚"只引 `:core-im` 不会有任何网络能力，必须再加一个 `:im-transport-*` + `:im-hilt`"——和 `:core-auth`/`:auth-firebase` 的 `MissingBinding` 教训一致。`SlackTransport` 和 `RelayTransport` 的构造器都不接受 `OkHttpClient`/`Retrofit`，那些只在 `:im-hilt` 或 transport 自己的 `-hilt` 伴生里装配。

---

## 10. 安全工程

### 10.1 密钥落点

| 密钥 | 落点 | 可导出 | 轮换 |
|---|---|---|---|
| Root 公钥 | 硬编码预置在客户端（私钥离线保管） | 公钥公开 | 极少（随客户端大版本预置备用 Root） |
| DIK 私钥 | Android Keystore（StrongBox 优先）/ iOS Secure Enclave | 否 | 90 天，旧 DIK 签新 DIK（双签 proof-of-possession）；旧公钥保留 30 天 |
| SIK 私钥 | 服务端 HSM/KMS | 否 | 6–12 个月；通过 Root 签名的 `Signed Keyset` 下发，新旧并存 ≥ 2 个版本周期 |
| `DSK_c2s` / `DSK_s2c` | 仅内存（双方向独立） | — | 每会话 / 24h / 2^20 条 / token 刷新；旧 DSK 保留 ≥ 10 分钟 |
| `LSK`（端上本地） | Android Keystore / iOS Keychain | 否 | 登出 / 设备撤销立即销毁别名（密码学擦除） |
| `KEK`（服务端） | 服务端内存缓存（KMS 生成并密文存库） | 否（明文不落盘） | 7–30 天轮换，旧 `kek_id` 保留供读历史 |
| CEK / FK | 仅内存（消息级 / 附件级） | — | 每条消息 / 每个附件 |
| deviceToken / Firebase ID Token | Keystore 包裹 / Firebase Auth SDK 管理 | 否（逻辑上） | 1h 自动刷新 |
| 个人 Slack `xoxb-`（仅 B2 自用） | 个人设备 Keystore（**严禁对外分发**） | 逻辑上否 | 90 天重装 |
| 通道凭证 | 服务端 vault（KMS 信封） | 否 | OAuth 重装 / 90 天 |

**不要**：把 DIK/LSK 私钥写进 `SharedPreferences`/`UserDefaults`/文件；不要用 `android.util.Log` 打印密钥/明文；不要把 `sealed` 当 base64 字符串拼进日志。

### 10.2 日志与诊断

- `ImLogger` 接口（`info/warn/error`），默认 `None`；宿主接 `:logkit` 时只写 id/长度/错误码，不写正文。
- 解密失败只报 `ImError.Crypto(reason)` + `messageId` + `keyId`，不带密文/密钥。
- 服务端日志：`conversationId`/`messageId` 可留，正文不可留；webhook 原始 body 落库前脱敏（Slack 消息正文属于用户数据）。

### 10.3 供应链

- `:core-im-crypto` 零三方运行时依赖；`:core-im` 只依赖 `:core-common`（coroutines 是 `api`，因为 `Flow` 在公开签名里）；`:im-transport-*` 对 `:core-net` 与 Firebase SDK 均使用 **`implementation`**（公开签名不暴露 OkHttp/Retrofit/Firebase 类型，严格遵守 ADR 0009 / ADR 0011）。
- 通道适配器在服务端，不受"零三方依赖"约束；但服务端也要锁版本、跑 SCA。
- 不引入 Firebase Cloud Messaging SDK 到 `:core-im`；推送 token 由宿主提供，SDK 只接收字符串。

### 10.4 评审门禁

- 新增密码学代码必须有一次独立评审（至少两人），并跑 fixtures 双向测试。
- `apiCheck` + `api-snapshot-guard`：`ImError`/`ImCapabilities`/`ImMessage` 的公开符号只增不减；带 `api-change` 标签才能删。
- `verifyModuleGraph`：新增边必须同时改 `allowedProjectDeps`，否则 CI 红。
- `consumer-smoke`：加一个 IM 的消费方用例（只依赖 Maven 坐标，编译 + 最小 fake transport），证明 `api`/`implementation` 没写错。
- `gitleaks`：fixtures 里只用测试密钥；allowlist 锚定到具体文件内容，不加路径级通配（ADR 0018）。

### 10.5 已知残余风险

| 风险 | 缓解 | 残余 |
|---|---|---|
| 服务端被攻破 | KMS 访问审计、最小权限、密文落库 | 投递瞬间的明文、KMS 权限被滥用 |
| 厂商被攻破 | 无法缓解（通道模型） | 明文暴露 |
| 设备被 root/越狱 | Keystore/SE、Play Integrity/App Attest、服务端风控 | 已解锁设备的 hook |
| 消息元数据 | 最小化收集、访问控制 | 服务端仍知道通信图谱 |
| 本地 DB 明文 | 宿主用 Keystore 包裹 DB key / 文件级加密 | 未实现的宿主可能漏 |
| 富推送明文 | v1 不发正文；Phase 5 通知扩展解密 | 通知扩展的密钥生命周期 |

---

## 11. 测试策略

### 11.1 单元 / 属性

- `IME1` round-trip：text/emoji/空串/超长/二进制附件帧。
- AAD 篡改（每个字段单独改）→ 解密必须失败。
- 截断（header/nonce/wrappedKey/ciphertext/tag）→ 对应错误，不崩。
- 未知算法/版本 → 硬失败，不回落。
- nonce 唯一性：同一 DSK 下 wrap nonce 不重复（结构性测试 + 计数器断言）。
- HKDF 向量（RFC 5869 + 自定义 info/salt）。
- 分块附件：乱序/缺块/重复块/最后一块大小异常。
- outbox 状态机：超时重试、幂等 ack、`Failed` 不自动重发、`DeviceRevoked` 清库。

### 11.2 契约 / 集成

- MockWebServer：REST 分页/游标/429/401→re-handshake/409/幂等重放。
- Fake WS server：`hello`/`subscribe`/补发/缺口/`resync_required`/心跳/背压。
- 服务端契约测试：同一套 fixtures + 同一套请求/响应 JSON，客户端和服务端各自跑。
- 故障注入：webhook 重复、乱序、延迟、Slack 429、token 过期、时钟偏移（±5 分钟）。

### 11.3 通道 fixture

- Slack：`url_verification`、`message`、`message_changed`、`message_deleted`、`reaction_added`、`file_share`、重复 `event_id`、错误签名。
- **Slack ingress 对等测试**：同一份 Slack 事件 fixture 分别喂给 `SlackPollingIngress`（构造 `conversations.history` 响应）和 `SlackSocketModeIngress`（构造 `events_api` envelope），两边必须输出**字节级相同**的 `SlackEnvelope` / `InboundEvent`；轮询的 `providerEventId` 用 `poll:<channel>:<ts>`，Socket Mode 用 Slack `event_id`，映射到同一个 `clientMessageId`。
- **Socket Mode 状态机**：`hello`、3s 内 ack、ack 后不重投、重复 `event_id` 去重、`disconnect`/`refresh_requested` 重连、10 连接上限、连续失败回退轮询。
- **轮询状态机**：cursor 翻页、`oldest` 不含边界、429/5xx 退避、`edited.ts` 编辑、`reactions[]` diff、删除缺口（以服务端 `deleted_at` 为准）。
- WhatsApp：text、image、status、重复 `wamid`、错误 `X-Hub-Signature-256`、24h 窗口外模板。
- 飞书：`url_verification`、加密事件、`im.message.receive_v1`、`recalled`、错误签名、空 `encrypt_key` 拒绝。
- 每个 fixture 都是脱敏后的真实 payload（去掉 token/用户 id），放 `server/test/fixtures/`，不进 SDK 发布包。

### 11.4 UI

- `:feature-im` 的 Roborazzi 截图：空会话、加载、发送中、失败、编辑、删除、附件、能力禁用（Slack 无已读）。
- 基线只在 CI 录制（`screenshot-record.yml`），本地字体不同会假红。

### 11.5 CI gates

```bash
./gradlew :core-im-crypto:test :core-im:test :im-transport-firebase:test :im-transport-slack:test :im-transport-relay:test :im-hilt:test
./gradlew apiCheckAll verifyModuleGraph verifySdkModuleList verifySdkBomConstraints
./gradlew lintDebug spotlessCheck
(cd checks/consumer-smoke && ./gradlew :app:assembleDebug -PsmokeVersion=probe)
./gradlew :app:assembleRelease        # R8 + serialization keep rules
```

iOS：

```bash
./tools/build-test.sh      # swift build + swift test + graph check
```

fixtures 的跨端测试要在两边都跑；只跑一边等于没锁。

---

## 12. 交付阶段

| 阶段 | 内容 | 验收 |
|---|---|---|
| **P0 契约（1–2 周）** | 本文 v0.2 评审通过；`IME1`/`IMA1` 规范与 `AAD`/`AAD_wrap` 冻结；fixtures 第一批；`core-im`/`core-im-crypto` 模块骨架 + `verifyModuleGraph` 条目；**拍板 v1 无域名首选信道（Firebase RTDB/Firestore vs 个人 Slack B2，或双实现并行）** | 三端能各自解析同一份 fixture；`./gradlew verifyModuleGraph` 绿 |
| **P1 加密 + 引擎（2–3 周）** | `:core-im-crypto`（双方向 `DSK_c2s`/`DSK_s2c`、Root Signed Keyset、`IMA1`、`LSK`）；`:core-im` 模型（Builder 可演化）/outbox/dedupe/`syncSeq` + `InMemoryImStore`；Fake transport E2E | 加密/篡改/截断/重放/反射攻击测试全绿；引擎单测覆盖 outbox 全状态 |
| **P2 服务端 MVP + 无域名 transport（3–4 周）** | 异步控制通道握手（§5.3.1）；双层信封 KEK + 实时重包 CEK；**`:im-transport-firebase`（RTDB/Firestore + Security Rules，推荐主线）** 与/或 **`:im-transport-slack`（个人私有 B2 + `SlackPollingIngress`）**；服务端解封/处理/重封/回写 | **无公网域名**下真实设备端到端收发闭环；控制通道握手成功；跨用户 Security Rules 隔离验证通过；重复事件不重复投递；轮换期间不丢消息 |
| **P3 附件 + 富交互 + 持久化 + Socket Mode（3–4 周）** | `IMA1` 分块附件加密/上传/下载（Firebase Storage / S3）；`:im-store-sqlite`（Keystore `LSK` 静态加密）；`SlackSocketModeIngress`（先落盘再 3s ack + 回退轮询）；多设备与线程 | 100MB 附件断点续传；冷启动离线可读；Socket Mode 3s ack/重投/disconnect/回退测试全绿 |
| **P4 Relay + WhatsApp/飞书通道（2–3 周）** | `:im-transport-relay`（有域名或上 Cloud Run/Fly.io 后切换）；Slack / 飞书（优先长连接）/ WhatsApp channel 适配器 + 能力矩阵 | 换 transport 客户端业务代码不改；三通道能力矩阵驱动 UI 无 `if provider` |
| **P5 生产化（2 周）** | 推送、DIK/SIK/KEK 轮换、撤销、指标/告警、压测、灰度 | 断网/杀进程/换设备/撤销设备/账号切换防串号/轮换演练通过；p95 达标 |
| **P6 可选 L3 E2EE（独立立项）** | 原生用户 ↔ 原生用户；MLS/双棘轮；服务端盲 | 不手写 ratchet；外部密码学评审；明确"外部通道在边界外" |

**实施顺序建议**：P2 先 **Slack transport**（零付费、最快闭环、个人/内部）；P3 再 **Firebase transport**（海外/生产、实时、多设备基础）；P4 relay/WhatsApp/飞书。两条 transport 共用 `:core-im`/`IME1`/`IMA1`，先做 Slack 不会挡住 Firebase。

**每阶段都必须**：更新 `sdkModules`/`settings.gradle.kts`/`bootstrap.sh`/`sdk-bom`/`verifyModuleGraph` 五处；新增模块的 `README.md` + `CLAUDE.md` + `AGENTS.md`（仓库铁律，见根 `AGENTS.md`）；Android 与 iOS 同步（如果该阶段要求双端）。

---

## 13. 风险与取舍

| 风险 | 影响 | 取舍/缓解 |
|---|---|---|
| 服务端成为单点 + L2 明文信任锚 | 高 | KMS 托管轮换 KEK、最小权限、审计、密文落库；产品上明确"服务端可见" |
| **Slack B2（`xoxb-` 进 APK）安全边界** | 高 | **严格限定个人私有 Workspace 自用、禁止对外分发**；对外生产必须走 Firebase transport 或 Relay |
| **Slack 作为 transport 的 ToS/限流/截断** | 高 | 轮询降频至 ≥5–15s、单条 ≤3,500 字符；需要实时低延迟与生产合规请走 **Firebase RTDB/Firestore** |
| **Firebase 中国大陆官方不支持** | **高** | Firebase 官方文档明确服务可能不在中国大陆提供，Auth/RTDB/Firestore 依赖 Google 端点；**国内零付费不要选 Firebase**，走 Slack transport（如果可访问）或自建 relay + 免费隧道；海外生产可用 Spark。 |
| **Slack 中国可访问性不稳定** | **中高** | 个人 workspace 免费，但企业网络/运营商可能拦；能访问时首选，不能访问时切自建 relay + 隧道；不要把 Slack 当唯一存储（免费版 90 天历史）。 |
| **无 App Auth 的 enrollment code 泄露** | 中 | 8 位 + 10 min TTL + 单次 + 失败锁定 + 单设备上限 + 可撤销 + 审计；个人版内置 code 时限制 `max_uses` 并支持一键 revoke（`im-auth-without-app-auth.md`）。 |
| Slack bot 显示为发送者（channel 模式） | 中 | Channel 模式下文本带作者名（Transport 密文模式下严禁明文作者名）；或改 per-user OAuth |
| Slack/WhatsApp/飞书 API 变更 | 中 | 适配器隔离 + 契约测试 + 能力矩阵下发；不把厂商细节写进客户端 |
| 离线重连解不开 / KMS 账单打爆 | 中 | 已改用双层信封（内存轮换 KEK 包 CEK）+ 下发时实时 `DSK_s2c` 重包，取消预写 `device_envelopes` |
| DIK/SIK 轮换把用户锁在门外 | 中 | Root Signed Keyset + 双签 proof-of-possession；旧公钥 30 天；失败回退到重新登录 |
| 客户端 outbox 重复发送 | 高 | `clientMessageId` + 服务端 `payload_mac` 幂等 + Slack `metadata` 历史回查 |
| 本地明文 DB / 登出串号 | 高 | `:im-store-sqlite` 独立 Keystore `LSK` 加密；登出 `sessionEpoch` + `cancelAndJoin` + 销毁 `LSK` |
| 富推送需要持久化密钥 | 中 | v1 通用通知；Phase 5 通知扩展单独设计 |
| **L3 E2EE 中途插入** | 高 | L2 的信封/多设备模型可复用；L3 只能原生用户之间，MLS/双棘轮独立立项，不混进 v1 |
| 模块数从 33 涨到 40+ | 低 | 遵循既有 Tier/`-hilt` 模式；`verifyModuleGraph` 机械兜底 |

---

## 14. 需要你拍板的问题

按影响面排序，前四个会改变架构，后面的主要影响排期/产品：

1. **E2EE 级别**：L2（服务端作为端点，中转层只看到密文；推荐）还是 L3（服务端也看不到；只能原生用户之间，MLS/双棘轮）？你描述的"服务端解密再加密"是 L2。
2. **无域名首选承载（核心决策）**：
   - **F（Firebase Realtime Database 或 Firestore，推荐 ⭐）**：零域名、零全局密钥进 APK、毫秒级实时免轮询、个人和对外生产皆可用；选 **RTDB**（纯中转队列最省钱）还是 **Firestore**（`collectionGroup` 最省代码）？
   - **B2（个人私有 Slack `xoxb-`）**：作为第二套可插拔实现保留验证个人自用（严格不外发）？还是只先做 F，Slack 留作服务端 `ImChannelAdapter`？
3. **Slack 的角色**：只做个人 transport、只做服务端 channel（外部平台），还是两者都保留？
4. **个人 workspace（若保留 Slack B2）**：确认用 Slack 个人版（free plan）？如果是，**90 天历史 + 非 Marketplace 轮询限流 + ≤3,500 字符截断边界**要按 §7.3.1 处理。
5. **Slack 服务端入站**：两套都实现、默认轮询；Socket Mode（先落盘再 3s ack）作为 opt-in。多实例用单 leader 还是多连接 + Redis 去重？
6. **轮换周期**：DSK 24h/2^20 条、KEK 7–30 天、DIK 90 天、SIK 12 个月、离线重叠窗口 30 天，是否接受？
7. **后端技术栈**：Kotlin/Ktor、TypeScript/NestJS、Go？如果是 Kotlin/JVM，可抽 `:im-protocol` 纯 JVM 模块共享 `IME1`/`IMA1`；否则服务端按 fixtures 独立实现。
8. **本地持久化**：v1 是否必须离线可读？如果是，`:im-store-sqlite`（含 Keystore `LSK` 静态加密）要进 P2 而不是 P3；iOS 对应 SQLite + Keychain `LSK`。
9. **多设备**：Firebase transport 天然支持多设备（按 `deviceId` 分路径实时重包）；Slack transport 是否维持 v1 单设备？
10. **合规与地域**：消息保留多久？是否全部面向海外 GMS（契合 Firebase），还是未来需要国内无 GMS 信道（决定是否预留 `:im-transport-mqtt`）？
11. **规模**：个人使用（1–2 台设备）还是后续要开放给外部用户？决定容量和选型优先级。
12. **iOS 首发**：是否要求与 Android 同版本首发？如果是，P2 的工期要按双端算。
13. **无 App Auth 的 enrollment code**：首次让用户输入一次，还是 BuildConfig 内置一个限次 code？确认 **一个用户只允许 1 台 active 设备**（新注册可踢旧设备）？
14. **Firebase transport 的 bootstrap 入口**：Cloudflare Worker（免费 HTTPS）、Slack 控制频道 bootstrap、还是自建网关 + 隧道？`/v1/enroll` 只做 code → Firebase custom token。
15. **Firebase 使用地域**：主要用户在海外（可用 Firebase Spark）还是国内（**不要用 Firebase**）？数据是否必须不出境？如果必须境内，Slack/Firebase 都不能用，只能自建 relay。
16. **零付费优先级**：v1 默认 **Slack transport**（免费、最快闭环），Firebase 放 P3 作为海外/生产路径；还是反过来？两条都会实现，只是默认和排期顺序。

---

## 附录 A：`IME1` 与 `IMA1` 字段速查

- **`IME1`（消息信封）**：
  - magic `IME1` / `formatVersion=1` / `contentCipher=1(AES-256-GCM)` / `keyWrapCipher=1` / `kdf=1(HKDF-SHA256)`
  - `headerLength=94`（v1；读方强校验 `94 <= headerLength <= 4096`）
  - `contentType`：1 text, 2 markdown, 3 media-manifest, 4 file-manifest, 5 card-json, 6 receipt, 7 system
  - `flags`：bit0 压缩（v1 拒绝）、bit1 有附件、bit2 编辑、bit3 `origin`（0=客户端，1=服务端/外部通道代发）
  - `dskId` u32 / `nonceLength=12` / `wrappedKeyLength=60` / `payloadLength` u32
  - `contentNonce` 12B / `wrappedKey` = nonce_wrap(12)+encCEK(32)+tag(16)（由 `DSK_c2s` 或 `DSK_s2c` 包裹，认证 `AAD_wrap`）/ `ciphertext` N / `contentTag` 16B
  - AAD：`IME1-AAD\0` + 算法头 + 完整长度前缀路由字段（见 §5.5）
- **`IMA1`（附件分块帧）**：
  - `"IMA1"(4) || ver(1) || chunkIndex(4) || totalChunks(4) || isLast(1) || nonce(12) || cipherLen(4) || ciphertext(N) || tag(16)`
  - `chunkAAD = "IMA1-CHUNK\0" || u8(1) || lp(attachmentId) || u32(chunkIndex) || u32(totalChunks) || u8(isLast)`（不含明文哈希）

## 附录 B：Slack 事件 → 归一化映射

| Slack | 归一化 | 备注 |
|---|---|---|
| `message`（无 subtype） | `Text`/`Markdown` | `thread_ts` → `threadId` |
| `message` + `files` | `Media`/`File` | 文件 API 两步 |
| `message_changed` | `Edit` | 内层 `message` 是新内容 |
| `message_deleted` | `Delete` | `deleted_ts` |
| `reaction_added/removed` | `Reaction` | emoji name |
| `app_mention` | 高优先级通知 | 不重复建消息 |
| `channel_join/leave/topic/purpose` | `System`/元数据 | 可选 |
| `bot_message`（自己） | 丢弃 | 防回环 |
| `bot_message`（其他） | `Text` + `isExternal` | 可选 |

## 附录 C：错误码 → `ImError`

| 服务端 | `ImError` | 可重试 |
|---|---|---|
| `UNAUTHENTICATED` | `NotAuthenticated` | 否（先登录） |
| `DEVICE_REVOKED` | `DeviceRevoked` | 否 |
| `SESSION_EXPIRED` | `SessionExpired` | 一次 re-handshake |
| `FORBIDDEN` | `Protocol("FORBIDDEN")` | 否 |
| `NOT_FOUND` | `NotFound` | 否 |
| `CONFLICT` | `Conflict` | 否（去重/提示） |
| `RATE_LIMITED` | `RateLimited` | 是 |
| `CHANNEL_UNAVAILABLE` | `ChannelUnavailable` | 视 `retryable` |
| `UNSUPPORTED_CONTENT` | `UnsupportedContent` | 否 |
| `CONTENT_TOO_LARGE` | `ContentTooLarge` | 否 |
| `PAYLOAD_INVALID` | `Protocol` | 否 |
| `CRYPTO_INVALID` | `Crypto` | 否（重新握手一次） |
| `CLIENT_UPGRADE_REQUIRED` | `Protocol` | 否（提示升级） |
| `SERVER_ERROR` | `Unknown` | 是 |

---

## 附录 D：与仓库铁律的对照检查

| 铁律 | 本方案怎么满足 |
|---|---|
| `:core-im-crypto` 零内部/零三方依赖 | 只用 JDK/`android.security.keystore`/CryptoKit；测试用注入的 `KeyStore` seam |
| publishable 不依赖 non-publishable | 6 个新模块全部进 `sdkModules`（含 `:im-transport-firebase`；`:im-store-sqlite` 若做也进） |
| Tier-1 之间不互相依赖 | `:core-im` 只依赖 `:core-common`；`:im-transport-*` 是 Tier-3 承载 |
| vendor 类型不进公开签名 | Slack/WhatsApp/飞书在服务端；`:im-transport-firebase` 遵循 ADR 0011 不暴露 Firebase 类型 |
| `api`/`implementation` 按 ABI 判断 | `Flow`/`AppResult` 在公开签名 → coroutines/`:core-common` 用 `api`；OkHttp/Firebase 只在 `:im-transport-*` 用 `implementation` |
| 不手写压缩/加密格式？ | 手写 `IME1`/`IMA1` 是刻意的（同 SBK1/LKF1），但只拼标准原语 + fixtures 锁死 |
| 每个新模块带 README/CLAUDE/AGENTS | P0 就补齐，PR 评审检查 |
| 不在仓库放真密钥 | fixtures 全是测试向量；gitleaks 按文件内容锚定 |
| 不给已发布类型加构造参数 | `ImCapabilities`/`ImMessage`/`ImConversation`/`ImDraft` 公开 API 采用普通 `class` + `Builder`（ADR 0018） |
| 错误层级不塞进 `AppError` | `ImError` 独立 + 单向 `toAppError()`（ADR 0012） |

---

*本文是 v0.2 设计稿（已完成安全与流程二次 Review 修复并补齐 Firebase RTDB/Firestore 无域名中转方案）。评审通过后，建议拆成 3 份 ADR：0019（IM 分层与多承载边界）、0020（`IME1`/`IMA1` 信封与双方向设备会话密钥）、0021（通道适配 SPI 与 Firebase/Slack 首个实现），并把 `IME1`/`IMA1` 规范 + fixtures 作为 normative 文档单独维护。*
