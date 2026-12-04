# IM Server 交互契约（Slack / Firebase 双 transport，v1）

> **状态：设计稿，未实现。** 前置：
> [`im-sdk-architecture.md`](im-sdk-architecture.md)（`IME1`/`IMA1`/`AAD`/`DSK`、§5.3.1 控制通道、§7.3 Slack、§7.6 Firebase）、
> [`im-auth-without-app-auth.md`](im-auth-without-app-auth.md)（设备注册 / enrollment code / custom token）。
>
> v1 范围：**单用户、单设备、1:1、无群聊、无多设备 fan-out**。数据权威在**我们自己的服务器**；Slack/Firebase 只是可替换的传输中转。

---

## 0. 一页结论

| # | 决定 | 理由 |
|---|---|---|
| S1 | **消息协议只有一套**：`IME1` 信封 + `AAD`/`AAD_wrap` + `DSK_c2s`/`DSK_s2c` | Slack/Firebase/Relay 三种 transport 共用，换传输不改协议。 |
| S2 | **服务端是唯一权威存储**：密文 + 双层信封（KMS 管本地轮换 KEK，内存 KEK 包 CEK）；Slack/Firebase 只做瞬态队列 | 个人版 Slack 90 天历史、Firebase 无 TTL，都不能当唯一存储；双层信封避免每条消息直调 KMS API。 |
| S3 | **单设备**：一个 `tenant/user` 只允许 1 台 active 设备；新注册可踢旧设备 | v1 不做多设备 fan-out；少一个 CK/每设备一条消息的复杂度。 |
| S4 | **Slack 服务端入站默认 Socket Mode**；轮询降为断线补洞与回退兜底 | 2025 年起 Slack 对非 Marketplace 新建个人 App 收紧 `conversations.history` 限流（低至 1 req/min）；Socket Mode 纯出站 WSS、免域名且毫秒级实时（先写持久队列成功再 3s 内 ack）。 |
| S5 | **Firebase transport 用 RTDB（顶层拆树，纯中转队列）**；Firestore 作为 driver 备选 | RTDB 延迟低、按流量计费；顶层拆 `/c2s`、`/s2c` 避免 BE 全量监听爆流量；Firestore 适合历史/分页但按读写计费。 |
| S6 | **幂等键 `(deviceId, clientMessageId)` 贯穿端到端** | IM 最大生产事故是超时重试重复发送；Slack 写 `metadata.event_payload.cmid` + 历史回查（`chat.postMessage` 忽略 `client_msg_id`），Firebase 用 `/c2s/{uid}/{cmid}` 路径唯一。 |
| S7 | **控制通道只走明文签名 JSON，不走 `IME1`**（含 `sync.pull`/`sync.page` 历史拉取） | 握手时还没有 DSK；控制消息只含公钥/nonce/签名/同步请求，不含正文；补齐无公网 REST 时的历史补洞。 |
| S8 | **不做服务端明文落库**（默认） | 服务端投递时瞬态解密；KMS 包裹 CEK 供重试/fan-out；搜索/索引另立项。 |
| S9 | **失败可重试、永久错误不重试、ack 不等于处理成功** | 与主文档 §8.3/§8.6 一致；outbox 持久化是唯一可靠重试来源。 |
| S10 | **无域名、零付费优先 Slack transport；Firebase 用于海外/生产** | 个人版 Slack 免费且无需 Firebase 项目；Firebase Spark 免费但中国网络不稳（§9）。 |

---

## 1. 角色与拓扑

### 1.1 角色

| 角色 | 职责 | 凭证 |
|---|---|---|
| **App** | 封/解 `IME1`、outbox、本地 `ImStore`、控制通道注册 | DIK（Keystore/SE）、Slack `xoxb-`（B2）或 Firebase ID Token |
| **Transport** | 搬运密文；Slack 频道 / Firebase RTDB | 平台侧权限 |
| **Server** | 解封、业务处理、重封、权威存储、通道投递、GC | SIK、KMS、Slack bot token、Firebase Admin Service Account |
| **Channel** | Slack 用户看到的会话（v1 可选） | 服务端 bot token |

### 1.2 两条路径

```
A. Slack transport（个人私有自用，无域名）

app ── chat.postMessage(text=compactJson(dir="c2s", sealed)) ──▶ Slack 频道
                                                                   │
                                       Server: Socket Mode（默认出站 WSS）/ 轮询补洞
                                                                   ▼
                                                           解封 → 处理 → 重封
                                                                   │
                                       chat.postMessage(dir="s2c", to_did, sealed)
                                                                   ▼
app ◀── conversations.history(include_all_metadata=true) ─────── Slack 频道

B. Firebase transport（海外/代理可达，无域名，毫秒级实时）

app ── write /c2s/{uid}/{cmid} ──────────────────────────────▶ Firebase RTDB
                                                                   │
                                       Server: Admin SDK 只监听 /c2s（纯出站）
                                                                   ▼
                                                       落库 → 解封 → 处理 → 重封
                                                                   │
                                       write /s2c/{uid}/{deviceId}/{paddedSyncSeq}
                                       确认写成功后再删 /c2s/{uid}/{cmid}
                                                                   ▼
app ◀── 长连接增量监听 /s2c/{uid}/{deviceId} (orderByKey().startAfter(lastKey))
```

> **Firebase transport 下 app 不直接读写 Slack**。Slack 只在服务端作为 channel（v1 可选）；app 读的是 Firebase `s2c`。这是与 Slack transport 最大的拓扑差异。

---

## 2. 身份与注册（引用 `im-auth-without-app-auth.md`）

### 2.1 首次注册

| Transport | 注册路径 | 服务端动作 |
|---|---|---|
| Slack | 控制频道 `device.register`（`im.control.v1` JSON + DIK 自签 + enrollment code） | 验 code / DIK 自签 / 单设备上限 → 写 `devices` → 回 `device.registered`（SIK 签） |
| Firebase | `POST /v1/enroll`（code + DIK 自签） | 验 code → 创建/复用 `userId` → `createCustomToken(uid)` → 返回 `{customToken, uid}`；app `signInWithCustomToken` 后写 `handshake_req` |

### 2.2 后续握手

```
App:
  -> session.request {deviceId, clientEphPub, keyAgreement, nonce, ts, sig=Sign_DIK(...)}
  <- session.response {sessionId, dskId, serverEphPub, serverNonce, expiresAt, serverSignature=Sign_SIK(...)}
  -> 派生 DSK_c2s / DSK_s2c
```

- Slack：控制频道；Firebase：`/im_users/{uid}/handshake_req|res`。
- 服务端按 `(deviceId, dikPub)` 查设备；签名不匹配 → `session.expired` / `device.revoked`。
- 单设备：`session.response` 只允许一个 active `dskId`；新握手踢旧 DSK。

### 2.3 撤销

```
1. DB: devices.status = revoked; device_sessions 删除
2. 删除未投递 s2c / Slack 控制消息
3. Firebase: revokeRefreshTokens(uid)；Slack: 忽略该 deviceId
4. 通知 app（控制通道 device.revoked / s2c 控制帧）
5. app: cancel 在途 → 清 DSK → 销毁 LSK → 清 ImStore
```

---

## 3. 通用消息契约

### 3.1 外层 JSON

```json
{
  "v": 1,
  "dir": "c2s",
  "id": "msg_01J...",
  "cid": "conv_01J...",
  "cmid": "cli_01J...",
  "from": { "uid": "usr_...", "did": "dev_..." },
  "to_did": "",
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

- `dir`：`"c2s"`（app → server） / `"s2c"`（server → app）。**路由和防回环只认这个字段**，严禁在 B2 下按 `bot_id` 过滤。
- `origin`：`0` = 客户端设备发；`1` = 服务端/外部通道代发。**`origin=1` 时 AAD 中的 `senderDeviceId` 与外层 `from.did` 统一为空串 `""`**（与主文档 §5.5 严格对齐），AAD 覆盖 `origin`。
- `id`/`seq`/`sync_seq`/`server_ts` 由服务端分配，**不在 AAD**。
- 其余路由字段必须原样传输并参与 AAD（主文档 §5.4/§5.5）。

### 3.2 canonical `conversationId`

| Transport | 规则 |
|---|---|
| Slack | `slack:<teamId>:<channelId>`（v1 无 thread；线程 Phase 3 追加 `:<threadTs>`） |
| Firebase | `fb:<userId>:main`（v1 单用户 1:1 确定性格式，如 `fb:owner:main`；多会话/群聊由服务端下发 `fb:<convId>`） |
| Relay | 服务端下发 |

> **不要把 per-device 的 `uid` 或会随重装变化的 `deviceId` 放进 AAD 的 `conversationId`**：重装会断链，且发送方和接收方 `uid` 不同会导致 AAD 对不上（主文档 §7.6.3）。

### 3.3 幂等

| 层 | 键 | 行为 |
|---|---|---|
| App outbox | `clientMessageId`（ULID） | 超时重试带同一个 id |
| Server 消息 | `(deviceId, clientMessageId)` 唯一 + `payload_mac` | 重复请求解封比对 `payload_mac` 一致返回原 `messageId`/`seq` |
| Slack | `metadata.event_payload.cmid` + `conversations.history` 回查 | `chat.postMessage` Web API 忽略 `client_msg_id`；超时重试前先带 `include_all_metadata=true` 回查确认未发出再重投 |
| Firebase | `/c2s/{uid}/{cmid}` 路径唯一 | `!data.exists()` 规则让重复写失败；客户端把 `PERMISSION_DENIED` 当“已接受” |
| 通道投递 | `(messageId, channelId)` 唯一 | 调用厂商 API 前先落 `PENDING` |
| Webhook | `(provider, event_id)` 唯一 | 重复事件直接 200 |

### 3.4 顺序

- `seq`/`sync_seq` 由服务端按会话/设备分配；客户端按 `seq` 去重、按 `sync_seq` 补洞。
- Slack `ts` 是字符串，保留原样；不要 `Double`。
- Firebase `cmid` ULID 字典序 = 时间序；`s2c/{syncSeq}` 用服务端单调号。
- 显示顺序用 `client_sent_at`/`server_ts`；`seq` 只用于同步。

---

## 3.5 Slack 官方 app 参与时的桥接（Phase 4 可选，v1 不做）

> **v1 不需要本节。** 你的目标是自建 app 与 server 通过 **Slack app（bot）** 或 **Firebase** 交换消息；**Slack 官方 app 不参与**，Slack app 只是 bot transport。本节保留给以后“Slack 官方客户端的真人也参与”的 Phase 4。
>
> v1 的 Slack transport 是纯管道：app 与 server 用同一个 `xoxb-` 在专用频道/DM 交换 `IME1` 密文；Slack 官方客户端读了也只会看到 base64。**不需要明文/密文双轨**。

如果以后要让 Slack 官方 app 用户参与，这两类客户端看到的消息形态不同：

| 客户端 | 看到什么 | 能直接读 `IME1`？ |
|---|---|---|
| 我自建 app（SDK） | Firebase `s2c` / Slack 频道里的密文 | ✅（有 DSK） |
| Slack 官方 app 用户 | Slack 频道里的明文 | ❌（没有 DSK） |

所以有**两种形态，不要混**：

| 形态 | 拓扑 | Slack 官方 app 参与？ | 适用 |
|---|---|---|---|
| **P. Slack 纯管道** | app ↔ Slack ↔ server ↔ Slack ↔ app | ❌（Slack 用户只会看到 base64） | 只有你自己用、Slack 只是消息总线 |
| **B. Firebase + Slack 桥接（推荐）** | app ↔ Firebase ↔ server ↔ Slack ↔ Slack 官方 app | ✅（Slack 用户看明文，app 看密文） | **你说的“两个 app 都能发/收”** |

### 3.5.1 桥接拓扑

```
我自建 app ──IME1 密文──▶ Firebase c2s ──▶ Server
                                            │ 解封 → 归一化
                                            │ 生成 Slack 明文（bot 或 user 身份）
                                            ▼
                                      Slack 频道/线程
                                            │
                              Slack 官方 app 用户读/回（明文）
                                            ▼
Server ◀── Socket Mode/轮询 ─────────────── Slack
  │ 归一化 → 用目标设备 DSK_s2c 重封 IME1
  ▼
Firebase s2c ──▶ 我自建 app（解封展示）
```

- **app 不读 Slack**：只读 Firebase `s2c`；Slack 只是服务端的一个 channel。
- **Slack 用户不读 Firebase**：只在 Slack 里看明文、回明文。
- **server 是唯一的桥**：两边都归一化到同一个 canonical `messageId`/`conversationId`，再分别投递。

### 3.5.2 身份映射

| 侧 | 身份 | 映射 |
|---|---|---|
| 我自建 app | `tenantId/userId/deviceId/uid` | `bridge_links.app_user_id` |
| Slack 官方 app | `team_id` + `user_id`（`U...`） | `bridge_links.slack_user_id` |

- v1 单用户：Slack 的 `(team_id, user_id)` 直接映射到 `userId=owner`；app 的 `uid` 也映射到 `owner`。
- 如果 Slack 频道里有其他人：没有 app 账号的建**影子用户**（`isExternal=true`，显示名/头像来自 Slack）；app 侧显示“外部用户”。
- 如果 app 用户没有 Slack 身份：服务端用 bot 身份发 Slack；Slack 用户看到的是 bot，作者名放 `blocks` 的 `context`（**不要**放密文正文）。

### 3.5.3 消息 ID 与去重（防回环的核心）

```
bridge_links(
  id,
  conversation_id,          -- canonical：Slack "slack:<team>:<channel>" / Firebase "fb:<convId>"
  app_user_id,              -- owner / uid
  slack_team_id,
  slack_channel_id,
  slack_thread_ts,
  firebase_cmid,            -- app 侧 clientMessageId
  slack_ts,                 -- Slack 侧 ts
  canonical_message_id,     -- 服务端 messages.id
  created_at
)
```

- **app → Slack**：写 `firebase_cmid`，调 `chat.postMessage` 拿 `slack_ts`，落 `bridge_links`。
- **Slack → app**：读到 `slack_ts`，先查 `bridge_links`；已存在 = 这条是服务端自己刚发的，**跳过**；不存在 = Slack 用户新消息，创建 `canonical_message_id` + 加密写 `s2c`，再落 `bridge_links`。
- **服务端自己的 Slack 消息**：`metadata.origin = "server"` + `bot_id == self`，双重过滤；不要只靠 `bot_id`（B2 下 app 和服务端同 bot）。
- **app 自己的 Slack 消息**：`IME1.from.deviceId == self`，app 侧忽略；服务端按 `firebase_cmid` 去重。
- **唯一键**：`bridge_links(firebase_cmid)` 唯一、`bridge_links(slack_ts)` 唯一；`bridge_deliveries(source, source_id, target)` 唯一。

### 3.5.4 编辑 / 删除 / 反应

| 事件 | 来源 | 桥接动作 |
|---|---|---|
| 编辑 | app | 新 `IME1` + `editTargetMessageId` → 解封 → `chat.update(slack_ts)` → 更新 `bridge_links`/`messages` |
| 编辑 | Slack | `message_changed`（`event.message` 是新内容）→ 查 `slack_ts` → 加密写 `s2c(message_edited)` |
| 删除 | app | `chat.delete(slack_ts)` → 标 `deleted_at` → 写 `s2c(message_deleted)` |
| 删除 | Slack | `message_deleted`（`deleted_ts`）→ 查 `slack_ts` → 写 `s2c(message_deleted)` |
| 反应 | 双向 | Slack `reaction_added/removed` ↔ `s2c(reaction)` / `reactions.add/remove`（Phase 3） |

- 编辑/删除的 `syncSeq` **必须递增**，否则离线 app 补不到（主文档 F2）。
- Slack 只能编辑/删除自己 bot 发的消息；app 的消息如果由 bot 代发，可以改；Slack 用户的消息只能由 Slack 用户自己改。

### 3.5.5 附件（Phase 3）

```
Slack 文件 → 服务端下载 → 加密 IMA1 分块 → Firebase Storage → s2c → app 解密
app 附件 → Firebase Storage 密文 → 服务端解密 → Slack files 两步上传 → Slack 用户可读
```

v1 先不做附件；先保证文本闭环。

### 3.5.6 v1 范围（按你的目标）

| 做 | 不做（后续） |
|---|---|
| 文本、1:1、单用户、单设备 | 群聊、多设备、线程 |
| **Slack transport（纯管道）** | **Slack 官方 app 用户参与 / 明文桥接（Phase 4）** |
| **Firebase transport（不碰 Slack）** | WhatsApp/飞书 channel |
| `/v1/enroll` + 控制通道 + `/v1/config` | relay REST `/v1/messages` |
| Slack 轮询（默认）/ Socket Mode（opt-in） | E2EE（MLS/双棘轮） |
| Firebase RTDB（默认）/ Firestore（备选） | 大附件/富交互/已读回执 |

> **v1 只有两条独立 transport，不需要桥接**：Slack bot 管道 或 Firebase RTDB。桥接只在“Slack 官方 app 用户也要参与”的 Phase 4 才需要。

---

## 4. Slack transport 契约

### 4.1 会话容器

- v1：bot 与用户的 **DM**（`conversations.open` 拿 `D...`）或服务端预建的**专用频道**（`/invite @app`）。
- `conversationId = slack:<teamId>:<channelId>`；app 启动调 `auth.test` 拿 `team_id`/`user_id`/`bot_id`。
- app 不做 `conversations.create`；频道 id 由服务端配置下发。

### 4.2 控制频道

- 独立 `#im-control`，或每个会话频道下的固定 thread。
- 消息：`im.control.v1` 明文 JSON + DIK/SIK 签名（主文档 §5.3.1）。
- `op`：`device.register` / `device.registered` / `session.request` / `session.response` / `session.expired` / `device.revoked` / `sync.pull` / `sync.page`。
- 服务端 Socket Mode（默认）/ 轮询补洞读；消费后删除或标 `processed`；按 `nonce` 去重。

### 4.3 上行（app → Slack → server）

```
POST https://slack.com/api/chat.postMessage
{
  "channel": "<channelId>",
  "text": "{\"v\":1,\"dir\":\"c2s\",\"did\":\"dev_...\",\"cmid\":\"cli_...\",\"origin\":0,\"client_sent_at\":1733310000123,\"kind\":\"text\",\"edit_version\":0,\"sealed\":\"SU1FMQ...\"}",
  "metadata": {
    "event_type": "im_sdk_msg",
    "event_payload": { "cmid": "<cmid>", "dir": "c2s", "did": "<deviceId>" }
  },
  "unfurl_links": false,
  "unfurl_media": false
}
```

- `text` 必须是**包含所有 AAD 必填路由字段的紧凑外层 JSON**（不能只放裸 `<base64(IME1)>`，否则收方无法重建 AAD）；总长上限 **≤ 3,500 字符**（避免 Slack >4,000 字符截断拆条，明文约 2.4KB）；更大走 S3/Firebase Storage，Slack 里只放 `{t:"fetch", url}` 控制消息。
- `chat.postMessage` Web API 忽略 `client_msg_id`；超时重试前必须先带 `include_all_metadata=true` 调 `conversations.history` 核对 `metadata.event_payload.cmid` 确认未落频道再重发。
- app 写成功 → `Sent`；超时 → 按上述回查后带同一 `cmid` 重试。

### 4.4 入站（server）

**默认 Socket Mode（纯出站 WSS，无需公网域名，不受非 Marketplace 1 req/min 历史接口限流）：**

```
POST apps.connections.open（xapp-） -> wss://
  -> hello
  -> events_api envelope
  -> 先将原始 envelope + event_id 写入持久队列（WAL / Redis Stream / DB，耗时 < 20ms）确认落盘
  -> 立即在 3s 内按 envelope_id 回 ack（绝不先 ack 再落盘！）
  -> 后台 worker 异步解封/处理
  -> disconnect(refresh_requested/warning) -> 先开新连接再关旧连接
  -> 连续失败 / invalid_auth -> fallback_to_polling
```

- 最多 10 连接；事件分发不可预测；多实例用 Redis 去重或单 leader。
- ack ≠ 业务处理成功；处理失败靠持久化 outbox 重试。

**轮询（断线补洞 / 失败回退兜底）：**

```
GET conversations.history?channel=<id>&oldest=<lastTs>&inclusive=false&include_all_metadata=true&limit=100
  -> 必须传 include_all_metadata=true，否则 Slack 不返回 metadata
  -> response_metadata.next_cursor 翻页
  -> 按 ts 排序（字符串/BigDecimal）
  -> 已知边界：oldest 按消息创建 ts 过滤，无法捕获已滚过 lastTs 的旧消息编辑或删除
```

- 间隔 ≥ 15s（带 jitter，避开 2025 年起对非 Marketplace 新建个人 App 的 `conversations.history` 严苛限流）；429 严格读 `Retry-After`。
- 多实例：每个频道一个 poller（DB advisory lock / Redis lease）。

### 4.5 出站（server → Slack）

```
POST chat.postMessage
{
  "channel": "<channelId>",
  "text": "{\"v\":1,\"dir\":\"s2c\",\"id\":\"msg_...\",\"to_did\":\"dev_...\",\"cmid\":\"srv_...\",\"origin\":1,\"seq\":1042,\"sync_seq\":2088,\"client_sent_at\":1733310000456,\"kind\":\"text\",\"edit_version\":0,\"sealed\":\"SU1FMQ...\"}",
  "metadata": {
    "event_type": "im_sdk_msg",
    "event_payload": {"cmid":"srv:...","dir":"s2c","to_did":"<deviceId>"}
  },
  "unfurl_links": false
}
```

- 回复的 `origin = 1`、AAD 中的 `senderDeviceId = ""`（与主文档 §5.5 一致）；app 只消费 `dir == "s2c" && to_did == self`。
- 服务端自己的入站会读到这条回复：**B2 下 app 与 server 共用同一 `xoxb-`，严禁按 `bot_id` 过滤**，只按外层 `dir == "c2s"` 消费（忽略所有 `dir == "s2c"`），彻底杜绝互聋与回环。
- 限流：约 1 条/秒/频道；按 `team_id`+`channel` 令牌桶；429 `Retry-After`。

### 4.6 投递状态

| 状态 | 来源 | 备注 |
|---|---|---|
| `Sent` | `chat.postMessage ok:true` | 只代表 Slack 收下 |
| `Delivered` | 服务端处理完回 ack 控制消息 | 可选 |
| `Read` | Slack bot 无已读回执 | ❌ 不要画 |
| `Failed` | `ok:false` / 网络 | 按 §4.7 错误表 |

### 4.7 错误映射

| Slack 错误 | `ImError` | 可重试 |
|---|---|---|
| `429` + `Retry-After` | `RateLimited` | 是 |
| `channel_not_found` / `not_in_channel` | `ChannelUnavailable` | 否（标记频道失效） |
| `invalid_auth` / `token_revoked` | `NotAuthenticated` | 服务端换 token 后一次 |
| `msg_too_long` | `ContentTooLarge` | 否（预检/走 S3） |
| `ratelimited` | `RateLimited` | 是 |
| `5xx` / 网络 | `Network` | 是（指数退避） |

---

## 5. Firebase transport 契约

### 5.1 数据路径（RTDB 顶层按方向拆树，防全库监听爆流量）

| 用途 | RTDB（顶层拆树，推荐） | Firestore（`collectionGroup` 备选） |
|---|---|---|
| 握手请求 / `sync.pull` | `/handshake_req/{uid}/{nonce}` | `/im_users/{uid}/handshake_req/{nonce}` |
| 握手响应 / `sync.page` | `/handshake_res/{uid}/{nonce}` | `/im_users/{uid}/handshake_res/{nonce}` |
| 上行 | `/c2s/{uid}/{cmid}` | `/im_users/{uid}/c2s/{cmid}` |
| 下行 | `/s2c/{uid}/{deviceId}/{paddedSyncSeq}`（12 位补零 key） | `/im_users/{uid}/s2c/{deviceId}/items/{paddedSyncSeq}` |
| 游标 | `/cursors/{uid}/{deviceId}` | `/im_users/{uid}/cursors/{deviceId}` |
| 附件 | Firebase Storage `/im_blobs/{uid}/{attachmentId}/{chunkIndex}` | 同 |

### 5.2 Security Rules 要点

- 用户只能 create 自己的 `handshake_req` / `c2s`；只能 read 自己的 `handshake_res` / `s2c` / `cursors`。
- `c2s` 写入：`auth.uid == uid`、`!data.exists()`、`sealed` 是字符串且 ≤ 64KiB。
- `s2c` 只读；服务端 Admin SDK 写。
- `cursors` 加单调性：`!data.exists() || newData.val() >= data.val()`（防止客户端把游标倒退或乱写）。
- 规则必须用 Firebase Emulator + `@firebase/rules-unit-testing` 在 CI 跑。
- 完整规则见主文档 §7.6.4；**不要**只靠人读 YAML。

### 5.3 App 流程

```
首次：
  FirebaseAuth.signInWithEmailAndPassword(...)  // 个人版无域名推荐（0 入口）
  （或 signInWithCustomToken(customToken)）      // 有 Tunnel 暴露 /v1/enroll 时
  -> write /handshake_req/{uid}/{nonce} {op:"device.register", ...}
  -> read  /handshake_res/{uid}/{nonce} {op:"device.registered", ...}
  -> write /handshake_req/{uid}/{nonce} {op:"session.request", ...}
  -> read  /handshake_res/{uid}/{nonce} {op:"session.response", ...} -> 派生 DSK_c2s / DSK_s2c

发送：
  set /c2s/{uid}/{cmid} = {v:1, dir:"c2s", did, cmid, cid, origin:0, client_sent_at, kind, edit_version:0, sealed}
  -> 成功 / PERMISSION_DENIED（同 cmid 已存在） => Sent

接收（严格增量监听，冷启动不重拉全量历史）：
  ref('/s2c/{uid}/{deviceId}').orderByKey().startAfter(lastAckedPaddedSeq).onChildAdded
  -> 解 IME1（用本地活跃 DSK_s2c）
  -> 用 LSK 加密写 ImStore
  -> 仅在连续无缺口时更新 /cursors/{uid}/{deviceId} = contiguousSyncSeq
```

- Firebase SDK 的离线队列只做传输缓冲；**重试由 `:core-im` outbox 负责**，`cmid` 相同。
- Firestore 实时是 gRPC；iOS 纯 REST 只能选 RTDB（主文档 §7.6.5）。

### 5.4 Server 流程

```
Admin SDK（RTDB 顶层按方向监听，绝不监听含 s2c 的父节点）：
  ref('/c2s').on('child_added', ...)             // 或按分片 /c2s_shard_{0..N}
  -> 本地 DB 唯一键 (deviceId, cmid) 幂等去重
  -> 解 IME1：conversationId = "fb:<userId>:main"；用 (did,dskId) 查 DSK_c2s；验 AAD_wrap 与 AAD
  -> 落权威库 messages(sealed_body, cek_wrapped_by_kek) + conversation_events(sync_seq)
  -> 业务处理（生成回复）
  -> 生成新 CEK；用目标设备活跃 DSK_s2c 实时包裹（同步写入目标 dskId）
  -> set /s2c/{uid}/{deviceId}/{paddedSyncSeq} = envelopeJson
  -> 【确认 /s2c 写入成功后】再删除 /c2s/{uid}/{cmid}（任意时刻崩溃重连均自动重放，零丢消息！）
  -> 失败进 outbox 重试；永久错误标 dead letter
```

- `(uid, cmid)` 去重记录保留 ≥ 7 天（删了 `c2s` 后同 `cmid` 还能再写）。
- 服务端宕机时 `c2s` 会堆积；配最大堆积告警 + 定时 GC（超过 N 小时标 orphan）。
- `s2c` 按 `cursors/{deviceId}` 的 ack 水位 GC。

### 5.5 错误映射

| Firebase 错误 | `ImError` | 可重试 |
|---|---|---|
| `PERMISSION_DENIED`（首次写） | `NotAuthenticated` / `Protocol` | 换 token 后一次 |
| `PERMISSION_DENIED`（`cmid` 已存在） | 视为已接受 | — |
| `UNAVAILABLE` / `NETWORK_ERROR` | `Network` | 是 |
| `DEADLINE_EXCEEDED` | `Timeout` | 是 |
| `RESOURCE_EXHAUSTED` | `RateLimited` | 是（退避） |
| `FAILED_PRECONDITION`（索引缺失） | `Protocol` | 否（运维补索引） |
| `UNAUTHENTICATED` | `NotAuthenticated` | 否（先登录） |

---

## 6. Server 状态机与存储

### 6.1 消息生命周期

```
Draft ──seal/write──▶ Accepted ──ingress──▶ Processing ──▶ Processed
                                                   │
                                                   ├─▶ Channel PENDING ──▶ SENT
                                                   └─▶ Channel FAILED(retryable/fatal)
App 侧：Sending → Sent → Delivered（可选）/ Failed
```

- `Accepted`：传输层已收下（Slack `ok:true` / Firebase `c2s` 写入成功 / relay 200）。
- `Processing`：服务端解封/业务处理中。
- `Processed`：已落 `messages` + `s2c`。
- `Delivered`：目标设备读到 `s2c` 并 ack。
- `Read`：v1 不承诺（Slack 无 bot 已读；Firebase 可选 receipt）。

### 6.2 表（Postgres / 个人版 SQLite 同构草图）

```sql
tenants(id, name, created_at)
users(id, tenant_id, external_id, created_at)
devices(id, user_id, platform, dik_public_key, rsa_wrap_public_key, uid_firebase, status, created_at, revoked_at)
device_sessions(id, device_id, dsk_id, dsk_c2s_wrapped_by_kek, dsk_s2c_wrapped_by_kek, kek_id,
                key_agreement, created_at, expires_at, revoked_at)
server_keks(id, kek_wrapped_by_kms, status, created_at, rotated_at)
enrollment_codes(code_hash, tenant_id, user_id, max_uses, used_count, expires_at, revoked_at, created_at)
conversations(id, tenant_id, transport, external_id, kind, title, created_at, updated_at)
messages(id, conversation_id, client_message_id, sender_user_id, sender_device_id, origin,
         seq, kind, sealed_body, cek_wrapped_by_kek, kek_id, payload_mac,
         client_sent_at, server_ts, edited_at, deleted_at,
         reply_to, thread_id, edit_target_id, edit_version, attachment_manifest_hash)
conversation_events(conversation_id, sync_seq, event_type, message_id, payload_json, created_at)
device_cursors(device_id, conversation_id, last_acked_sync_seq, updated_at)
channel_deliveries(id, message_id, transport, external_id, external_message_id, status,
                   attempt_count, last_error, next_attempt_at, created_at, updated_at)
control_events(id, transport, external_event_id, nonce, device_id, op, payload_hash,
               received_at, processed_at)
attachments(id, message_id, name, mime_type, size_bytes, ciphertext_sha256, storage_key, status)
outbox(id, aggregate_type, aggregate_id, event_type, payload, status, next_attempt_at, created_at)
```

**唯一键/索引**：

- `messages(conversation_id, seq)` 唯一；`messages(sender_device_id, client_message_id)` 唯一。
- `conversation_events(conversation_id, sync_seq)` 唯一；`device_cursors(device_id, conversation_id)` 唯一。
- `channel_deliveries(message_id, transport, external_id)` 唯一。
- `control_events(transport, external_event_id)` 唯一。
- `enrollment_codes(code_hash)` 唯一。
- `messages(payload_mac)` 索引（幂等回查）。

### 6.3 重试与死信

| 场景 | 重试者 | 策略 |
|---|---|---|
| App 网络断 | App outbox | 指数退避 + 抖动，上限 60s，最多 5 次 |
| 传输层已收但响应丢 | App | 同一 `cmid` 重试；服务端幂等 |
| 服务端解封失败 | 服务端 | 不重试（判 `CRYPTO_INVALID`），告警 |
| 通道 429/5xx | 服务端 | 读 `Retry-After`，指数退避 |
| 通道永久错误 | 服务端 | 标 `FAILED`，推 `channel_status`，不重试 |
| Slack 轮询漏事件 | 服务端 | `oldest=lastTs` 补洞 |
| Socket Mode 断线 | 服务端 | 重连 + 轮询补洞 |
| Firebase 写入失败 | App | `PERMISSION_DENIED` 已存在当接受；其余按 §5.5 |

**死信**：重试超过 N 次（默认 10）或永久错误 → `outbox.status=dead`，进 `dead_letters`，人工/后台重放。

---

## 7. Server API（bootstrap + 管理）

> **先明确边界：v1 没有 `/v1/messages`。**
>
> - **Slack transport** 的消息 API = **Slack Web API**（`chat.postMessage` / `conversations.history`）+ 控制频道。
> - **Firebase transport** 的消息 API = **RTDB 路径**（`/im_users/{uid}/c2s|s2c`）+ Security Rules。
> - 下面的 REST 只用于 **bootstrap / 配置 / 管理**，不参与消息收发。
> - 如果你确实想要“app 调我的 REST 发消息”，那是 **Relay transport（Phase 4）**，需要公网域名/隧道，不是 v1。

### 7.1 `POST /v1/enroll`

**用途**：Firebase transport 首次注册，code → Firebase custom token。只调一次。

请求：

```json
{
  "deviceId": "dev_01J...",
  "dikPub": "base64 P-256 SPKI",
  "enrollmentCode": "K7QF-2M9X",
  "platform": "android",
  "appVersion": "1.0.0",
  "nonce": "base64 16B",
  "ts": 1733310000123,
  "sig": "base64 Sign_DIK('IM-ENROLL-V1\\0' || lp(deviceId) || lp(dikPub) || lp(enrollmentCode) || lp(nonce) || u64(ts))"
}
```

响应 200：

```json
{
  "customToken": "eyJ...",
  "uid": "t_home__u_owner__d_dev_01J...",
  "expiresAt": 1733310300000
}
```

错误：

| HTTP | code | 说明 |
|---|---|---|
| 400 | `INVALID_ARGUMENT` | 字段缺失/格式错 |
| 401 | `INVALID_CODE` | code 错/过期/已用 |
| 403 | `DEVICE_LIMIT` | 单设备上限；带 `replace_existing` 或先 revoke |
| 409 | `DEVICE_CONFLICT` | deviceId 已绑定其他 user |
| 429 | `RATE_LIMITED` | 5 次失败锁定 15 min |
| 500 | `SERVER_ERROR` | 可重试 |

- `customToken` TTL 5 min；一次性。
- 服务端不存 custom token；只存 `(uid, deviceId, dikPub)`。
- **不要把 Service Account 放进 Worker/客户端**；Worker 只转发/校验。

### 7.2 `GET /v1/config`（或经控制通道下发）

响应：

```json
{
  "transport": "firebase",
  "signedKeyset": {
    "version": 7,
    "issuedAt": 1733310000000,
    "expiresAt": 1764846000000,
    "keys": [
      { "keyId": "sik_7", "publicKey": "base64 P-256 SPKI", "notAfter": 1764846000000 },
      { "keyId": "sik_6", "publicKey": "base64 P-256 SPKI", "notAfter": 1741086000000 }
    ],
    "rootSignature": "base64 Sign_ROOT(...)"
  },
  "firebase": { "projectId": "...", "rtdbUrl": "...", "region": "..." },
  "slack": { "teamId": "...", "channelId": "...", "controlChannelId": "..." },
  "minClientVersion": "1.0.0",
  "configSignature": "base64 Sign_SIK(...)"
}
```

- **禁止用新 SIK 自签自证**：`signedKeyset` 必须由客户端预置的离线 **Root 公钥**验签且验证 `version` 单调递增后才可采纳；`configSignature` 由已验证通过的 SIK 验签其余配置字段。
- 可缓存；`signedKeyset.version` 变化时重新拉。

### 7.3 管理 API

| Method | Path | 说明 |
|---|---|---|
| `POST` | `/v1/admin/enrollment-codes` | 生成 code：`{tenantId, userId, maxUses, ttlSeconds}` → `{code, expiresAt}` |
| `DELETE` | `/v1/admin/enrollment-codes/{id}` | 撤销 |
| `POST` | `/v1/devices/revoke` | `{deviceId}` → 撤销设备、删 DSK、revoke Firebase refresh tokens |
| `GET` | `/v1/health` | 服务端/transport 健康 |

- 管理 API 必须 `Authorization: Bearer <adminToken>`；不要暴露到公网。
- v1 可以只用 CLI/本地脚本，不必做管理 UI。

### 7.4 不属于 v1 的 API

| API | 为什么不做 | 什么时候做 |
|---|---|---|
| `POST /v1/conversations/{id}/messages` | 消息走 Slack/Firebase，不需要自建 REST | Relay transport（Phase 4） |
| `GET /v1/sync` | 无公网 REST；v1 改由控制通道 `sync.pull` → `sync.page` 从权威库拉取历史与补洞 | Relay transport（Phase 4） |
| `POST /webhooks/slack/events` | 没有公网域名；用 Socket Mode/轮询 | 有域名后可选 |
| `/v1/channels/*` | 没有 WhatsApp/飞书；Slack 是 transport/channel 二选一 | Phase 4 |

---

## 8. 安全

### 8.1 密钥落点

| 密钥 | 落点 | 可导出 | 轮换 |
|---|---|---|---|
| DIK 私钥 | Android Keystore / iOS Secure Enclave | 否 | 90 天双签 |
| SIK 私钥 | 服务端 HSM/KMS | 否 | 6–12 个月，新旧公钥并存 |
| DSK | 仅内存（服务端 + app） | — | 每会话/24h/2^20 条 |
| CEK/FK | 仅内存/消息级 | — | 每条消息/附件 |
| Firebase Service Account | 服务端 KMS/Secret Manager | 否 | 定期；审计 |
| Slack `xoxb-` | 服务端 vault；B2 仅个人私有设备 debug/personal flavor 注入 | 逻辑上否 | 90 天重装（release 构建硬闸禁止非空 `xoxb-`） |
| enrollment code | 服务端哈希存储 | — | 10 min/单次 |

### 8.2 信任边界

- 服务端在投递时**瞬态解密**；默认不落明文。
- Slack/Firebase 只看到 `IME1` 密文 + 最小路由字段；Slack 用户看到明文的前提是服务端作为 channel 投递。
- 端上持 `xoxb-` 的 B2 模式**仅限个人私有 workspace**；对外分发必须 Firebase/Relay。
- 元数据（谁在何时和谁说话）对传输层可见；E2EE 不解决这一点。

### 8.3 审计

- enrollment/revoke、transport 凭证变更、设备注册失败、解密失败、通道永久失败。
- 不记录正文、完整 token、完整密文。

---

## 9. 部署与零付费

### 9.1 三种零付费形态

| 形态 | 成本 | 中国可用性 | 适用 |
|---|---|---|---|
| **Slack transport（个人 workspace）** | 免费 | Slack 可访问性一般；不稳定 | 个人/内部，最快跑通 |
| **Firebase transport（Spark）** | 免费额度 | ❌ 官方不支持中国大陆；Google 服务通常不可达 | 海外/有稳定国际网络；个人小量 |
| **自建 relay + Cloudflare Tunnel** | 免费/低价 | Cloudflare 在中国不稳定 | 数据必须留在自有服务器；愿意维护隧道 |

**结论（按你的约束）**：

- **不想付费 + 个人/单设备 + 国内**：优先 **Slack transport**（如果 Slack 能访问）；否则 **自建 relay + 免费隧道**。
- **Firebase 不是国内可靠方案**：Firebase 官方文档明确“服务可能不在中国大陆提供”，RTDB/Firestore/Auth 都依赖 Google 端点；用代理能通也不适合生产/合规。**数据留在自有服务器**这一点 Firebase 能满足（只做瞬态密文中转，消费即删），但“网络可达”不满足。
- 如果主要用户在海外：**Firebase Spark** 免费额度足够单设备小量；RTDB 10GB/月下载 ≈ 300 万条 3KB（服务端+客户端各读一次约 150 万条）。

**有 VPN 的情况（你的选择）**：VPN 解决的是“网络可达”，不是“生产合规/SLA”。

- **个人产品**：Slack 和 Firebase 都能用；VPN 只装在你自己的设备上，够用。
- **以后分发给别人**：别人的设备也要能访问 Slack/Firebase；VPN 不是可接受的产品前提，那时切 **自建 relay** 或只面向有稳定国际网络的用户。
- **数据权威仍在自有服务器**：Slack/Firebase 只做瞬态中转，消费即删；`messages`/附件/审计都在你的 Postgres/S3。

### 9.2 服务端部署

- Slack：纯出站轮询/Socket Mode，不需要公网 IP/域名。
- Firebase：纯出站 Admin SDK 监听，不需要公网 IP/域名；Service Account 在 KMS。
- 两者都不需要买域名；需要一台能出网的小机器（本地/云免费层）。

### 9.3 数据驻留

- 权威数据在自有 Postgres；Slack/Firebase 只做瞬态队列，消费后删除/GC。
- 附件在自有 S3/本地存储；Firebase Storage 只做传输中转（如果选 Firebase）。
- 如果合规要求“数据不出境”，Slack/Firebase 都不能用；只能自建 relay（境内服务器 + 隧道/公网 IP）。
- **个人产品可以跳过这一条**：你已确认不走合规/数据驻留要求；保留“服务端是权威存储、Slack/Firebase 只做瞬态中转”即可。以后要分发给别人/上架，再回来评估。

---

## 10. 可观测性

| 指标 | 说明 |
|---|---|
| `im_enroll_total{result}` | 注册成功/失败/冲突 |
| `im_handshake_latency_ms` | 控制通道握手耗时 |
| `im_ingress_lag_ms{transport}` | Slack 轮询/ Socket Mode、Firebase 监听延迟 |
| `im_decrypt_failed_total` | 解密失败（按 reason） |
| `im_duplicate_events_total` | 去重命中 |
| `im_channel_send_total{transport,result}` | 通道投递成功率 |
| `im_channel_429_total` | 限流 |
| `im_outbox_depth` / `im_dead_letter_total` | 积压/死信 |
| `im_s2c_queue_depth{device}` | 未 ack 下行 |
| `im_cursor_lag_seq{device}` | 设备落后 |
| `im_slack_socket_reconnects` / `im_slack_poll_429` | Slack 特有 |
| `im_firebase_listener_errors` / `im_firebase_permission_denied` | Firebase 特有 |

告警：`outbox_depth > N`、`decrypt_failed` 突增、`channel_429` 突增、`s2c_queue_depth` 超阈值、`Firebase quota`/`Slack auth` 失败。

---

## 11. 测试

### 11.1 通用

- `IME1` round-trip / AAD 篡改 / 截断 / 未知算法。
- 幂等：同 `cmid` 重放不产生第二条消息。
- 撤销：旧设备再连 → `device.revoked`，清 DSK/LSK/ImStore。
- 单设备上限：第二次注册 → conflict / replace。

### 11.2 Slack

- 控制频道：code 正确/错误/过期/重用；DIK 自签失败。
- 上行：`chat.postMessage` `ok:true` / `ok:false` / 429 / 超时重试。
- 轮询：cursor 翻页、`oldest` 边界、编辑 `edited.ts`、反应 diff、文件、删除缺口。
- Socket Mode：`hello`、3s ack、重复 `event_id`、`disconnect`/`refresh_requested`、回退轮询。
- 防回环：服务端不处理自己的 `s2c`；app 忽略 `from.did == self`。

### 11.3 Firebase

- Rules：跨 uid 读写拒绝、`sealed > 64KiB` 拒绝、重复 `cmid`、`cursors` 单调性（Emulator）。
- 注册：custom token 签发/登录/过期/撤销。
- 监听：`child_added` 重复、断线重连、离线补发、`s2c` GC。
- 幂等：`PERMISSION_DENIED` 已存在 → Sent；服务端 `(uid, cmid)` 去重。
- iOS：REST/SSE 或明确覆盖缺口。

---

## 12. 需要你确认

1. **v1 是否只做单设备 + 1:1 + 无群聊**？如果是，`conversationId`/fan-out 可以大幅简化。
2. **Slack transport 是否作为 v1 默认**？个人版 Slack 免费，但中国可访问性一般。
3. **Firebase 主要用户在海外还是国内**？国内不建议 Firebase（官方不支持，网络不稳）。
4. **是否接受“首次输入一次 enrollment code”**？不想输入可以内置限次 code。
5. **Firebase 的 bootstrap 入口**：Cloudflare Worker、Slack 控制频道、还是自建隧道？
6. **数据驻留**：是否要求“数据不出境”？如果是，Slack/Firebase 都不能用，只能自建 relay。
