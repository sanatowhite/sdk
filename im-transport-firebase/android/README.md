# :im-transport-firebase

## 这是什么 / 不是什么

用 **Firebase Realtime Database 当无域名中转站**：app ↔ RTDB ↔ 我们的服务端。上行写 `/c2s/{uid}/{cmid}`，
下行 SSE 长连接读 `/s2c/{uid}/{deviceId}`，控制帧走 `/handshake_req|res`。传输的内容永远是 `IME1` **密文**，
RTDB 只能看到密文与最小路由字段。

发布坐标 `com.github.sanatowhite.sdk:im-transport-firebase:<version>`。依赖 `:core-im`（api）与 `:core-net`（implementation，OkHttp）。

**不是**：

- **不是 Firebase SDK 依赖。** v1 用纯 **REST + SSE**（`Accept: text/event-stream`）实现，零 `com.google.firebase.*`，
  所以 iOS 侧不需要为了它往 `Package.swift` 加依赖（ADR 0017 的零三方依赖规则）。
- **不是中国大陆可用方案。** Firebase 官方不支持中国大陆，Auth/RTDB 端点通常不可达；有 VPN 的个人自用可以，
  但**不能**作为对外分发的前提。
- **不是 Firestore。** v1 只做 RTDB；Firestore 的实时监听是 gRPC，REST 做不到，留到以后。
- **不是多设备 fan-out 的上层逻辑。** 这里只是承载；`s2c/{uid}/{deviceId}` 已经把 per-device 路径留好了。

## 独立引入

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-im:1.0.0")
    implementation("com.github.sanatowhite.sdk:im-transport-firebase:1.0.0")
}
```

公开构造器只接受 `FirebaseTransportConfig` / `FirebaseIdTokenProvider` / `FirebaseRelayDriver`（自有类型），
不出现 `OkHttpClient`、`FirebaseDatabase` 或任何 `com.google.firebase.*` 类型（ADR 0009/0011）。

## 最小可用接入（可直接照抄）

```kotlin
val config = FirebaseTransportConfig.Builder(
    databaseUrl = "https://<project>-default-rtdb.asia-southeast1.firebasedatabase.app",
    uid = firebaseUid,          // 由服务端 /v1/enroll 换的 custom token 登录后得到
    deviceId = deviceId,
).build()

val tokens = FirebaseIdTokenProvider {
    // 适配 :auth-firebase 的 AuthTokenProvider；必须是非空 ID token
    AppResult.Success(firebaseAuth.currentUser!!.getIdToken(false).await().token!!)
}

val driver = RtdbRestDriver(config, tokens)          // 默认 REST+SSE 驱动
val transport = FirebaseTransport(config, tokens, driver)
val control = FirebaseControlChannel(config, driver)
```

## RTDB 路径（v1，与服务端契约逐字对齐）

| 路径 | 谁写 | 内容 |
|---|---|---|
| `/handshake_req/{uid}/{nonce}` | app | `im.control.v1` 明文签名帧（`device.register` / `session.request`，`nonce` 为 URL-safe Base64 无 padding） |
| `/handshake_res/{uid}/{nonce}` | server | SIK 签名的响应帧（Rules 设 `.write: false`，由服务端 TTL/GC 清理，客户端只读不删） |
| `/c2s/{uid}/{cmid}` | app | `IME1` 信封 JSON（`sealed` ≤ 65,536 字符）；**key 是 `cmid`，`!data.exists()` 下重试返回 `PERMISSION_DENIED` 视为已接受** |
| `/s2c/{uid}/{deviceId}/{paddedSyncSeq}` | server | 服务端用该设备当前 `DSK_s2c` 实时包裹后的信封（12 位补零 key，app 用 `orderBy="$key"&startAfter` 增量监听） |
| `/cursors/{uid}/{deviceId}` | app | 纯数字 `lastAckedSyncSeq`（只允许单调递增） |

- **服务端只监听 `/c2s`**，绝不监听含 `s2c` 的父节点（否则会把全库流量拉爆）。
- 消费完 `c2s` 并确认 `/s2c` 写入成功后再由服务端删除；`s2c` 由服务端按 cursor GC。
- `uid` 不参与 AAD 的 `conversationId`：v1 单用户 1:1 统一用 `fb:<userId>:main`（多会话/群聊由服务端下发 `fb:<convId>`），AAD 里不要放会随重装变化的 `deviceId`。

## Security Rules

`rtdb-rules.json` 是本模块带的可直接部署版本（与服务端契约一致）：

```json
{
  "rules": {
    "handshake_req": { "$uid": { "$nonce": { ".write": "auth != null && auth.uid === $uid && !data.exists()", ".read": false } } },
    "handshake_res": { "$uid": { ".read": "auth != null && auth.uid === $uid", ".write": false } },
    "c2s": { "$uid": { "$cmid": { ".write": "auth != null && auth.uid === $uid && !data.exists() && newData.child('sealed').isString() && newData.child('sealed').val().length <= 65536", ".read": false } } },
    "s2c": { "$uid": { ".read": "auth != null && auth.uid === $uid", ".write": false } },
    "cursors": { "$uid": { "$deviceId": {
      ".read": "auth != null && auth.uid === $uid",
      ".write": "auth != null && auth.uid === $uid && newData.isNumber() && (!data.exists() || newData.val() >= data.val())"
    } } }
  }
}
```

`cursors` 的 `newData.isNumber() && (!data.exists() || newData.val() >= data.val())` 保证游标只能单调前进、不被倒退（防止客户端反复重拉旧历史）。

**Rules 是代码，必须跑 Emulator 测试**（`@firebase/rules-unit-testing`）：跨 `uid` 读写拒绝、
`sealed > 64 KiB` 拒绝（如启用大小限制）、重复 `cmid` 行为、`cursors` 单调性。不要靠人读 JSON。

## 地理与零付费

| 项 | 结论 |
|---|---|
| 中国大陆 | ❌ Firebase 官方不支持；端点通常不可达，VPN 能通也不等于可生产 |
| 海外 | ✅ Spark 免费层：RTDB 10 GB/月下载、1 GB 存储；3 KB 消息约 300 万条 |
| 服务端 | ✅ Admin SDK 纯出站监听，Service Account 只在服务端 vault |
| 驱动位置 | 建库时选定（如 `asia-southeast1`），**之后不可改** |

国内零付费请走 `:im-transport-slack`（若 Slack 可访问）、`:im-transport-feishu`（飞书自建应用 bot，国内可直连）或自建 relay + 免费隧道。

## AI 接入指南（可直接执行）

```bash
./gradlew :im-transport-firebase:test
./gradlew :im-transport-firebase:apiCheck
```

验收：两条命令退出码 0；`firebase emulators:exec` 下的 Rules 测试全绿（Phase 3 接入 CI）。

**不要做**：

1. 不要把 `databaseUrl` 写成 `us-central1` 默认值后再期待换区——建库后不可改。
2. 不要把 `?auth=<token>` 换成 `?ns=` 或数据库 secret；只接受 ID token。
3. 不要在 app 里放 Service Account 或 `firebase-admin`。
4. 不要在 `FirebaseTransport` 里做明文/加解密——它只搬 `ImEnvelope`。
5. 不要把 `s2c` 的监听写成 `collectionGroup`/根节点全量监听。

## 公开 API

| 类型 | 用途 |
|---|---|
| `FirebaseTransport` | `ImTransport` 实现（`put` 上行 + SSE 下行 + `ack` 写 cursor） |
| `FirebaseTransportConfig` | `databaseUrl` / `uid` / `deviceId` + 路径派生 |
| `FirebaseIdTokenProvider` | 提供 Firebase ID Token 的接缝 |
| `FirebaseControlChannel` | `ImControlChannel` 实现（`handshake_req/res` + nonce 关联） |
| `FirebaseRelayDriver` / `FirebaseNode` | RTDB I/O 接缝（可直接换成 Firebase SDK 实现） |

## 已知限制 / 不要做的事

- **`!data.exists()` 幂等语义**：`c2s` 重复写返回 `PERMISSION_DENIED` 时，`FirebaseTransport.send()` 视为中转站已接受，不标 `Failed` 也不换 `cmid`。
- **SSE 增量断线重连**：`FirebaseTransport` 通过 `orderBy="$key"&startAfter="<12位补零 lastAckedSyncSeq>"` 增量监听，并在 `auth_revoked` / 网络断开后指数退避重连。
- **附件/大消息**：v1 不支持；> 64 KiB（`sealed` > 65,536 字符）的内容走 `IMA1` + Firebase Storage（Phase 3）。
- **没有 Firestore 实现**：`FirebaseRelayDriver` 留了接缝，但 gRPC 监听在 REST 下不可行。
