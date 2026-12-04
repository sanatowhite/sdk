# IM SDK — 服务端接入（契约 + 实施清单）

> 面向**使用方的服务端**。本文是"要做什么、按什么顺序验收"的清单；
> **字节级契约以 [`im-server-interaction.md`](im-server-interaction.md) 为准，不要从本文抄字段。**
>
> 客户端侧：Android 见 [`im-usage-android.md`](im-usage-android.md)；iOS 见
> [`im-usage-ios.md`](im-usage-ios.md)（未实现）。设计动机见
> [`im-sdk-architecture.md`](im-sdk-architecture.md) §5–§7。

---

## 0. 一句话职责

服务端是**唯一权威**：解封 `IME1`、鉴权/幂等、分配 `seq`/`syncSeq`、落库（只存密文 + 包裹后的 CEK）、
按目标设备重封、按 `syncSeq` 增量下发。Slack / 飞书 / Firebase 只是**瞬态管道**，服务端自己持久化。

**不是**：E2EE（服务端是端点，能看明文）；不是"Slack 机器人给真人用"（v1 不做桥接）。

## 1. 最小可跑闭环（先只做这些）

```
1. POST /v1/enroll            # 一次性 code → 设备身份登记 +（Firebase 时）custom token
2. GET  /v1/config            # SIK keyset / 承载参数 / 能力上限
3. 控制通道 handshake          # device.register → session.request → session.response
4. 承载 ingress               # 读 c2s 信封 → 解封 → 幂等 → 落库 → 分配 seq
5. 承载 egress                # 新 s2c 事件 → 按目标设备 DSK 重封 CEK → 写回承载
6. sync.pull / sync.page      # 客户端按 syncSeq 补洞；只 ack 连续水位
```

端点、错误码、外层 JSON、RTDB 路径、Slack 频道规则全部在
[`im-server-interaction.md`](im-server-interaction.md) §3–§7，**照抄那份，不要重新设计**。

## 2. 协议 V2 的硬要求（这一批服务端必须跟上）

SDK 已经不再发送 V1 签名；服务端**不能**兼容性接受 V1，否则跨主机重放缺口会回来。

| 项 | 要求 |
|---|---|
| `hostId` | `upper-hex(SHA-256(SIK SPKI DER)[:8])`，本服务的稳定身份 |
| `IM-SESSION-V2\0` | `lp(hostId) + lp(deviceId) + lp(keyAgreement) + lp(clientEphPub) + lp(clientNonce) + lp(serverKeyId) + u64(ts)` |
| `IM-SESSION-V2-SERVER\0` | `lp(hostId) + lp(sessionId) + u32(dskId) + lp(deviceId) + lp(serverKeyId) + lp(keyAgreement) + lp(clientEphPub) + lp(serverEphPub) + lp(wrappedMasterSecret) + lp(clientNonce) + lp(serverNonce) + u64(serverTimestamp) + u64(expiresAt)` |
| `IM-REQ-V2\0` | `lp(hostId) + lp(deviceId) + lp(method) + lp(path) + lpBytes(sha256(body)) + u64(ts) + u64(seq) + lp(nonce)` |
| `IM-RESP-V2\0` | `lp(hostId) + lp(deviceId) + lp(nonce) + lp(method) + lp(path) + u32(status) + lpBytes(sha256(body))` |
| 编码 | `clientEphPub` / `clientNonce` / `serverEphPub` / `wrappedMasterSecret` / `serverNonce` 是**线上 Base64 字符串本身**，不要解码再编码 |
| 响应体 | `session.response` 必须带 `hostId`；`GET /v1/config` 带 `hostId` + `protocolVersion = 2` |
| 不变 | `IM-ENROLL-V1` / `IM-DEVICE-REGISTERED-V1` / `IM-KEYSET-V1` 保持原样 |
| DSK info | 仍是 `im/dsk/c2s/v1` / `im/dsk/s2c/v1`（`v1` 是标签，不是协议版本） |

**自证方法**：服务端测试必须读 `core-im-crypto/fixtures/` 的同一份 `transcript-*-v2.json`，断言
`transcript_hex` 字节一致。改了实现不重生成 fixtures，客户端测试会红——反之亦然。

## 3. 密钥与信任

| 密钥 | 生成 | 落点 | 轮换 |
|---|---|---|---|
| Root P-256 | 离线运维 | 私钥不在服务器；公钥预置进 App | 极少 |
| SIK P-256 | 首启生成 | `<home>/data/im-sik.pem`（0600） | `keyId` + 新旧并存 |
| `hostId` | 由 SIK 公钥算 | 不单独存 | 随 SIK 变化 |
| KEK AES-256 | 容器 master key → HKDF | 不落盘，按天派生 | 每天，旧 id 保留可解 |
| `DSK_c2s` / `DSK_s2c` | handshake ECDH → HKDF | **只在内存**（或 KEK 包裹后落库，见主文档取舍） | 每会话 / 24h |
| CEK | 每条消息 32B 随机 | KEK 包裹后随消息落库 | 每条 |
| idempotency key | master key → HKDF | 不落盘 | 跟随 master key |

**红线**：

1. Service Account / `app_secret` / `xoxb-` **只在服务端**；客户端拿到的只是设备自己的 token 或一次性码。
2. `signedKeyset` 必须由 Root 私钥签；**禁止 SIK 自签自证**；客户端校验 `version` 单调。
3. 服务端任何日志都不得出现明文、标题、附件名、token、密钥材料；只记 id/长度/错误码/算法 id。

## 4. 存储与不变量

表结构的草图见 [`im-server-interaction.md`](im-server-interaction.md) §6.2。三个不变量：

1. **幂等**：`(deviceId, clientMessageId)` 唯一 + `payload_mac = HMAC(key, cid || kind || plaintext)`。
   重复请求解封后比对 MAC，一致返回原 `messageId`/`seq`，不一致 409 `IDEMPOTENCY_CONFLICT`。
2. **顺序**：消息 `seq` 与事件流 `syncSeq` 分开、各自单调；编辑/撤回**追加事件**而不是改旧行
   （离线设备才能补到）。
3. **游标**：`/cursors/{uid}/{deviceId}` 只允许单调递增；只 ack **连续最高水位**，有洞不 ack。
   egress 侧按会话/设备维护自己的投递游标，独立于客户端的 ack 游标。

## 5. 承载连接器（只搬密文，不做业务）

每个连接器是一个独立单元：读承载 → 交给统一的 `Submit`/`Sync` → 把 `s2c` 写回承载。
**连接器不碰 crypto、不解析消息语义、不按 `bot_id`/`sender_type` 过滤。**

| 承载 | 入站 | 出站 | 幂等钩子 | 已知坑 |
|---|---|---|---|---|
| Slack | `conversations.history(include_all_metadata=true)` 轮询；Socket Mode（`xapp-`）是 Phase 3 正解 | `chat.postMessage` | `metadata.event_payload.cmid` + 历史回查（Slack 忽略 `client_msg_id`） | 轮询 ≥5s；免费版 90 天历史；不检测编辑 |
| 飞书 | `im/v1/messages`（`start_time` 秒级、含边界）轮询；事件订阅优先**长连接 WebSocket**（无需公网域名） | `im/v1/messages?receive_id_type=chat_id` | `uuid`（1h 窗口，≤50 字符） | `tenant_access_token` 2h；`page_size` ≤50；`message_id` 去重；Webhook 必须验 `X-Lark-Request-Timestamp` + 签名后再解密 |
| Firebase RTDB | Admin SDK 监听 `/c2s/{uid}`（顶层按方向拆树） | 写 `/s2c/{uid}/{deviceId}/{syncSeq}` | 路径 `cmid` 唯一 + `!data.exists()` 规则 | Rules 管住 `uid` 隔离；`cursors` 只能递增；地区建库时固定 |

连接器与 hub 的边界：**统一入口**（同一套 `Submit`/`Sync` 语义），不是每个承载一套业务逻辑。

## 6. 最小服务器检查清单

- [ ] `POST /v1/enroll`：code 一次性、过期、失败锁定（`SET NX EX`）；`(deviceId, dikPub)` 冲突 409；
      单设备上限（新注册踢旧设备）。
      参考 [`im-auth-without-app-auth.md`](im-auth-without-app-auth.md)。
- [ ] `GET /v1/config`：`signedKeyset`（Root 签）+ `hostId` + `protocolVersion` + 能力上限。
- [ ] session 握手：时间窗 ±5min、`(deviceId, clientNonce)` `SET NX EX 600` 去重、DIK 验签、
      `dskId` 单调 + 旧 DSK 10 分钟宽限、响应由 SIK 签 **V2 transcript**。
- [ ] Submit：方向/`origin` 校验、`IME1` 头校验、AAD 重建、payload MAC、幂等、`seq` 分配。
- [ ] Egress：按目标设备 `DSK_s2c` 重封 CEK（`wrappedKey` 每次重算，不重放旧包裹）。
- [ ] Sync：`sync.pull` / `sync.page`、游标、洞、GC；客户端只 ack 连续水位。
- [ ] 编辑/撤回：追加 `message_edited` / `message_deleted` 事件，`seq` 不变、`syncSeq` 递增。
- [ ] 吊销：`device.revoke` / admin revoke → 清 DSK、拒绝新签名、清游标。
- [ ] 观测：`im_send_attempt`/`im_send_ack`/`im_receive`/`im_decrypt_failed`/`im_resync`/`im_channel_error`；
      **不带正文**。

## 7. 一致性测试（不跑这些等于没接）

```bash
# fixtures 服务端必须有对应的协议测试，逐字节读同一份文件
ls core-im-crypto/fixtures/
#   ime1-text.json / ime1-empty-text.json / ime1-truncated.json / ime1-unknown-alg.json
#   ime1-edit.json / ime1-server-origin.json / ime1-tamper-aad.json / hkdf-dsk.json
#   transcript-session-v2.json / transcript-request-v2.json

go test ./...            # 或你所用语言的等价命令
```

必须覆盖：

1. **V2 transcript 字节一致**（session + request）。
2. **`origin=1`**：`from.did` 为空串，AAD 覆盖 `origin`。
3. **AAD 篡改**（换 `conversationId` 等）→ 解密失败，不返回可读内容。
4. **截断 / 未知算法** → 明确错误码，不回落。
5. **重复 `(deviceId, clientMessageId)`** → 同 `messageId`/`seq`；内容不同 → 409。
6. **`syncSeq` 洞**：缺一条时不下发后一条的 ack 推进；补齐后一次推进。
7. **吊销后**：旧签名拒绝（`DEVICE_REVOKED`），新握手拒绝。
8. **429 / `Retry-After`**：Slack 秒、飞书秒、Firebase 无该头但要有退避。

## 8. 部署与零付费

- **国内**：飞书自建应用（长连接优先，无需域名）或自建 relay + 隧道；Firebase **官方不支持中国大陆**。
- **海外**：Firebase RTDB / Firestore 是首选（毫秒级、无域名）。
- Slack 只适合个人私有 workspace；`xoxb-` 进 APK 的形态**不能对外发版**。
- 参考 [`im-sdk-architecture.md`](im-sdk-architecture.md) §9（三个 transport 的部署与零付费形态）。

## 9. 接入顺序建议

1. 先按 §1 起「enroll + config + 一个承载 ingress + 一个 egress + sync」，用 MockWebServer/本地假承载跑通。
2. 再用 fixtures 把 V2 transcript 与 `IME1` 的字节锁死。
3. 最后接真实 Slack/飞书租户，按 §7 的一致性测试逐条过；跑通后再让 iOS 开始（见
   [`im-usage-ios.md`](im-usage-ios.md) §5）。
