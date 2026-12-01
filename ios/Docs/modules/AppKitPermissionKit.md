# AppKitPermissionKit — 权限门面：先判断"系统框还会不会弹"，再决定弹框、去设置、还是什么都不做

> Android 对应：`:permissionkit`｜依赖（机检）：无（零内部依赖）｜谁依赖它：包内无（只有宿主组合根 `import`）

## 它做什么 / 不做什么

做**"这次到底该做什么"的完整回答**：

1. 一个跨类型的权限词表 `PermissionKind`（camera / microphone / photos / notifications / tracking），每类带自己的 `Info.plist` key，供宿主自检 plist 是否齐全。
2. 一个统一状态 `PermissionStatus`（7 个取值，把 Photos 的"仅选中照片"和"平台没有这个能力"都表达出来）。
3. 一个**纯逻辑**状态机 `PermissionDecision`：单权限 `decide` + 批量 `plan`，输出四种动作之一（`.request` / `.showRationaleThenRequest` / `.openSettings` / `.doNothing`）。没有框架、没有异步、没有全局状态，所以整个矩阵可以在 macOS 上跑。
4. 一个执行者 `PermissionCoordinator`（`actor`）：读状态 → 照决策执行；**同一权限的并发调用只弹一次系统框**。
5. 一个真实实现 `SystemPermissionGateway`：AVFoundation / Photos / UserNotifications / App Tracking Transparency 的映射都在这里，每一段框架 import 都在 `#if canImport(...)` 后面。

**不做 / 做不到**：

- **不画任何 UI。** 没有 rationale 弹窗、没有"去设置"引导页。模块只回答"该做什么"，文案与页面是宿主的。
- **不判断"这个功能要不要权限"。** 调用即询问；要不要问是业务的事。
- **不保证去了设置就一定授权。** `.openedSettings` 只说明设置页打开了；用户可能什么都不改就回来，宿主必须在 `scenePhase == .active` 时重新 `ensure`。
- **不管理 push 的 entitlement。** `.notifications` 只是本地通知的**提示权限**，推送能不能到是工程配置与 APNs 的事。
- **不绕开 ATT 的全局开关。** 用户在系统设置里关掉"允许 App 请求跟踪"时，`trackingAuthorizationStatus` 会一直是 `.denied`/`.restricted`，本模块只做如实上报。
- **不持久化任何状态。** 权限状态的唯一真相在系统里，缓存一份就一定会过期。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `PermissionKind` | `enum ... : String, CaseIterable, Sendable`，5 个 case | 权限种类 | rawValue 是宿主侧持久化/埋点的线格式，改名等于改协议 |
| `PermissionKind.usageDescriptionKey` | `var String?` | 该系统框要求的 plist key | **`notifications` 是 `nil`**（`UNUserNotificationCenter` 不读 usage description）；不要为它编一个 key |
| `PermissionKind.requiredUsageDescriptionKeys` | `static var [String]` | 全部 key，按声明顺序去重 | 4 个（不含 notifications） |
| `PermissionKind.missingUsageDescriptionKeys(exists:)` | `static func (String) -> Bool` → `[String]` | 宿主自检 plist | 纯函数，宿主决定"存在"的含义 |
| `PermissionKind.missingUsageDescriptionKeys(in:)` | `static func (in bundle: Bundle = .main)` → `[String]` | 同上，读 bundle | 见"最小用法"第 ② 步 |
| `PermissionStatus` | 7 个 case：`notDetermined`/`granted`/`limited`/`denied`/`deniedPermanently`/`restricted`/`unsupported` | 系统状态 | `.limited` 只来自 Photos（"选中的照片"）与通知的 provisional |
| `PermissionAction` | `request` / `showRationaleThenRequest` / `openSettings` / `doNothing` | 决策输出 | 只有前两个允许调用 `request()` |
| `PermissionOutcome` | `granted`/`limited`/`denied`/`permanentlyDenied`/`restricted`/`unsupported`/`openedSettings` | 执行之后的**事实** | 宿主应当 switch 这个，不要 switch action |
| `PermissionOutcome.init(status:)` | `init(status: PermissionStatus)` | 状态 → 结果 | `.notDetermined` → `.denied`（弹了框却没拿到授权，什么都没授予） |
| `PermissionDecision.decide(kind:status:canAskAgain:)` | `-> PermissionAction` | 单权限决策 | 表见下方"不变量"第 1 条 |
| `PermissionDecision.plan(for:statuses:statusesCanAskAgain:)` | `-> PermissionAction` | 批量决策 | 表见"不变量"第 2 条；`kinds` 的顺序就是优先级 |
| `PermissionDecision.requestableKind(in:statuses:statusesCanAskAgain:)` | `-> PermissionKind?` | 批量里"该弹哪个" | `plan` 与协调器共用它，"哪个 kind"只有一处实现 |
| `PermissionDecision.blockedKind(in:statuses:statusesCanAskAgain:)` | `-> PermissionKind?` | 批量里"哪个只能去设置" | `plan` 与协调器共用它，"为什么开设置"也只有一处实现 |
| `PermissionGateway` | `protocol ... : Sendable`，4 个 async 方法 | 与系统的唯一接缝 | `request` 在不能弹框时必须**立即返回当前状态**，不许挂住 |
| `PermissionCoordinator` | `public actor`，`init(gateway:decision:)` | 执行者 | 单飞；`request` 只在两种动作下被调用 |
| `PermissionCoordinator.ensure(_:)` | `async -> PermissionOutcome` | 确保一个权限 | 不抛错 |
| `PermissionCoordinator.ensure(_:)`（批量） | `async ([PermissionKind]) -> PermissionOutcome` | 确保一组权限 | **最多弹一次框**；空数组 → `.unsupported` |
| `PermissionCoordinator.decision(for:)` | `async -> PermissionAction` | 只看不动 | 宿主想在 `.request` 前先放自己的预热提示时用 |
| `PermissionCoordinator.openSettings()` | `async -> Bool` | 直接开设置 | 不改任何权限状态 |
| `SystemPermissionGateway` | `public final class`，`init()` | 真实实现 | 无状态，可全局一份；**测试里不要用**（见"常见坑"） |
| `SystemPermissionGateway.canAskAgain(for:)` | `static func (PermissionStatus) -> Bool` | 纯策略 | iOS 上等价于 `status == .notDetermined` |
| `SystemPermissionGateway.afterPrompt(_:)` | `static func (PermissionStatus) -> PermissionStatus` | 弹框后的状态归一 | `.denied` → `.deniedPermanently`（iOS 的"拒绝"就是终局） |

## 不变量（改代码前必读 · 违反会怎样）

1. **`request()` 只在决策为 `.request` / `.showRationaleThenRequest` 时被调用。**
   `decide` 的规则表：

   | status | `canAskAgain` | action |
   |---|---|---|
   | `.notDetermined` | 两者皆可 | `.request` |
   | `.denied` | `true` | `.showRationaleThenRequest` |
   | `.denied` | `false` | `.openSettings` |
   | `.deniedPermanently` | 忽略 | `.openSettings` |
   | `.restricted` | 两者皆可 | `.doNothing` |
   | `.unsupported` | 两者皆可 | `.doNothing` |
   | `.granted` / `.limited` | 两者皆可 | `.doNothing` |

   **违反会怎样**：iOS 在"不会再弹框"的状态下调用 request 会**立刻返回旧状态**，用户看不到任何对话框，宿主却以为自己问过了——症状是"点了按钮没反应 / 一直转圈"，而且没有任何日志能解释。

2. **批量的 `openSettings` 永不胜过"还能询问"的 kind。**
   `plan` 的规则表（按传入顺序求值）：

   | 情形 | action |
   |---|---|
   | 空数组 | `.doNothing` |
   | 存在 `.notDetermined` → **第一个**这样的 kind 决定 | `.request` |
   | 否则存在 `.denied` 且可询问 → **第一个**这样的 kind 决定 | `.showRationaleThenRequest` |
   | 否则存在 `.deniedPermanently` 或不可询问的 `.denied` | `.openSettings` |
   | 其余（全是 granted / limited / restricted / unsupported） | `.doNothing` |

   **违反会怎样**：把"我从没问过的相机"和"上次拒绝过的麦克风"一起处理时，用户被送去设置翻半天，回来相机依然没授权，而真正的动作（弹相机框）从没发生。

3. **`.limited` 不许被折叠成 `.granted`。**
   **违反会怎样**：Photos 的"选中的照片"被当成全量权限，宿主遍历整库，只拿到用户挑的那 3 张，其余静默缺失——线上表现为"照片凭空少了一半"。`SystemPermissionGateway.map(PHAuthorizationStatus)` 与 `PermissionOutcome.init(status:)` 两处都必须保留它；`afterPrompt` 也必须原样透传。

4. **一次弹框之后的 `denied` 就是永久拒绝**（`afterPrompt`：`.denied` → `.deniedPermanently`）。
   **违反会怎样**：`ensure` 返回 `.denied`，宿主按"还能再问"处理，于是反复调用 `ensure`，每次都立刻返回——用户被一个死循环按钮困住，而不是看到"去设置"。

5. **`canAskAgain` 在 iOS 上只有 `.notDetermined` 为真，`SystemPermissionGateway` 不得放宽。**
   **违反会怎样**：`.showRationaleThenRequest` 会出现在"系统其实不会再弹"的状态，等于把第 1 条绕过去了。Android 有 `shouldShowRequestPermissionRationale` 能表达"可询问的拒绝"，iOS 没有——不要把 Android 的直觉搬过来（`PermissionGateway.canAskAgain` 仍是协议方法，是为了让宿主/自定义 gateway 能表达它自己的预提示状态）。

6. **同一 kind 的并发 `ensure` 只触发一次 `request`；in-flight 表在请求结束后必须清空。**
   **违反会怎样**：前半条违反 → 两个页面同时要相机时弹出两个系统框（iOS 会把第二个静默丢掉，而两个调用者都以为自己问过）；后半条（`defer` 被删）违反 → 用户在设置里改了权限，宿主再 `ensure` 永远读到上一次的旧结果。

7. **空批次的 `ensure([])` 返回 `.unsupported`，永不 `.granted`。**
   **违反会怎样**：`outcome == .granted` 是宿主的"可以干活"信号，空列表授权了零个权限，却让功能全速跑起来。

8. **批量里缺失的状态按 `.unsupported` 处理，缺失的 `canAskAgain` 按 `false` 处理。**
   这两个默认值各只有一处实现（`PermissionDecision.status(of:in:)` / `askable(_:in:)`），`plan`、`requestableKind`、`opensSettings` 都从那里读。**不要**在调用点各写一份 `?? .unsupported`：写过一次就有第二份，两份一分叉（"requestableKind 认为该弹相机，plan 却按 unsupported 返回 doNothing"）任何测试都抓不住——这是用变异测试实测出来的（把其中一份改成 `?? .notDetermined`，全绿；合并成一处后同一个变异立刻变红）。
   **违反会怎样**：把"没给状态"当成 `.notDetermined` 就会为一个调用方根本没提的权限弹框；把"没给 canAskAgain"当成 `true` 就会弹一个不会出现的框。

9. **`decide` 与 kind 无关。** `kind` 参数只为与 Android 签名对齐（以及将来的 per-kind 规则）而存在。
   **违反会怎样**：把"这个平台有没有"塞进 `decide` 会让它依赖平台状态、失去可测性，而且与 gateway 上报的 `.unsupported` 形成两套互相矛盾的判断。

10. **`SystemPermissionGateway` 是唯一碰系统框架的类型。**
    **违反会怎样**：`AVFoundation` / `Photos` / `UserNotifications` / `AppTrackingTransparency` 一旦出现在协调器或决策里，整个包在 macOS 宿主上就编不过（`swift test` 全红），而"用假 gateway 测协调器"这条路也当场断掉。

11. **plist key 一一对应且唯一，`notifications` 为 `nil`。**
    **违反会怎样**：两个 kind 共用一个 key（比如 Photos 误用 `NSCameraUsageDescription`）会让宿主以为 checklist 齐了，真机上却是 TCC 直接杀进程；为 notifications 造一个不存在的 key 会让宿主往 plist 里塞一条没人读的字符串，然后误以为"通知权限配好了"。

## 最小用法（可直接复制）

先用真实的 gateway 建一个进程级协调器，然后只通过它拿权限。**第 ② 步别省**：缺 usage description 时 iOS 不是弹框失败，而是当场终止进程。

```swift
import AppKitPermissionKit

// ① 组合根（进程内一次）：真实 gateway + 一个 coordinator。两者都无状态、可并发调用。
let permissions = PermissionCoordinator(gateway: SystemPermissionGateway())

// ② 启动时（或你宿主的单测里）自检 Info.plist：缺失的 key 会让 TCC 直接杀掉进程。
let missingKeys = PermissionKind.missingUsageDescriptionKeys(in: .main)
precondition(missingKeys.isEmpty, "missing Info.plist usage descriptions: \(missingKeys)")

// ③ 单个权限：outcome 就是给用户看的结论，action 是实现细节。
func startVoiceMemo() async {
    switch await permissions.ensure(.microphone) {
    case .granted, .limited:
        // 可以用麦克风了（.limited 对麦克风与 camera 不会出现，写在这里是为了 switch 穷尽）
        break
    case .denied, .permanentlyDenied:
        // 还能弹框时 coordinator 已经弹过了；走到这里说明只能引导去设置
        break
    case .restricted:
        // 家长控制 / MDM：提示用户"此设备不允许"，不要给去设置的按钮
        break
    case .unsupported:
        // 这个平台没这个能力（例如 macOS 上的 tracking）
        break
    case .openedSettings:
        // 设置页已打开：用户在 scenePhase == .active 回来时重新 ensure
        break
    }
}

// ④ 一组权限：最多弹一次系统框，系统框对应 plan 挑出的第一个"可询问"的 kind。
func attachCameraAndLibrary() async {
    let outcome = await permissions.ensure([.camera, .photos])
    guard outcome == .granted else {
        // .limited 意味着"仅选中照片"，宿主必须自己处理多选入口，不能当成全量
        return
    }
    // 可以开拍 + 读全库
}

// ⑤ 只想先问"你会怎么做"，把决定权留给自己的引导页。
func explainBeforeAsking() async {
    if await permissions.decision(for: .notifications) == .openSettings {
        // 先给"去设置"的说明，再调 permissions.openSettings()
    }
}
```

宿主必须随包发出（`Info.plist`，四项按实际用到的保留；示例里全给了）：

```xml
<key>NSCameraUsageDescription</key>
<string>Camera access is required to record video evidence with your voice notes.</string>
<key>NSMicrophoneUsageDescription</key>
<string>Microphone access is required to record voice notes.</string>
<key>NSPhotoLibraryUsageDescription</key>
<string>Photo library access is required to attach images to your notes.</string>
<key>NSUserTrackingUsageDescription</key>
<string>Allow tracking so we can measure which features are actually used.</string>
```

只测决策（完全不碰系统，`PermissionDecisionTests` 就是这么写的）：

```swift
let decision = PermissionDecision()
precondition(decision.decide(kind: .camera, status: .notDetermined, canAskAgain: false) == .request)
precondition(decision.decide(kind: .camera, status: .deniedPermanently, canAskAgain: true) == .openSettings)
precondition(
    decision.plan(
        for: [.camera, .microphone],
        statuses: [.camera: .deniedPermanently, .microphone: .notDetermined],
        statusesCanAskAgain: [:]
    ) == .request
)

// 协调器用假 gateway 测（真实系统框只能在模拟器/真机上验）。
let coordinator = PermissionCoordinator(gateway: MyFakeGateway())
```

## 常见坑 / 不要做

- **不要自己调 `AVCaptureDevice.requestAccess` / `PHPhotoLibrary.requestAuthorization` / `requestAuthorization(options:)` / `ATTrackingManager.requestTrackingAuthorization`。** 那正是本模块要消灭的写法：这些调用在"不会再弹框"的状态下立即返回，宿主拿到的旧状态会让功能永久卡住。一律走 `coordinator.ensure(...)`。
- **不要在同一个瞬间调两次单权限 `ensure` 去"同时要"相机和麦克风。** iOS 不允许叠框，第二个框会被系统丢弃。用批量 `ensure([.camera, .microphone])`——它只弹一个，剩下的等用户下次操作时再问。
- **不要把 `.limited` 当成全量权限去遍历 `PHAsset.fetchAssets`。** 要做到全量，得用 `PHPhotoLibrary.shared().presentLimitedLibraryPicker(from:)` 让用户补选；本模块不代劳（它不该出现 UI）。
- **不要在启动时就 `ensure(.tracking)`。** ATT 框只会出现一次，出现在用户还不知道 app 干什么的启动瞬间，等于把这一次用掉换来一个"拒绝"。先由业务解释清楚，再调 `ensure`。
- **不要忘了 `NSUserTrackingUsageDescription`。** 缺它且调用 ATT 请求 → 进程被终止（不是弹框失败）。
- **不要在 `openSettings()` 之后假设已授权。** 它只返回"设置页打开成功"；真正的状态要等用户回来重新 `ensure`。
- **不要把 `PermissionOutcome` 存起来当缓存。** 系统里的权限状态是唯一真相，用户随时可以在设置里改。
- **不要在测试里用 `SystemPermissionGateway`。** 在 macOS 测试宿主（无 bundle 的 CLI 进程）上 `UNUserNotificationCenter.current()` 会直接崩，`ATTrackingManager` 还不存在；而且真弹框的测试没人能回答。用假 gateway（见 `PermissionCoordinatorTests` 的 `FakePermissionGateway`）。
- **不要在后台/不可见时弹框。** `ATTrackingManager.requestTrackingAuthorization` 要求 app 处于前台活跃状态，否则返回 `.notDetermined` 而框没有出现；应把 `ensure` 放在用户明确操作之后。
- **不要把 `PermissionAction` 暴露到 UI 层当状态。** 它是"下一步做什么"，不是"现在怎么样"；UI 该消费 `PermissionOutcome` 或自己的业务状态。

## 测试

```bash
cd ios
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test 2>&1 | grep -E "Test Suite '(PermissionDecisionTests|PermissionPlanTests|PermissionKindTests|PermissionCoordinatorTests|SystemPermissionGatewayPolicyTests)'" -A1
# ⚠️ 不要用 --filter：本机工具链上它匹配不到任何用例（"Executed 0 tests" 且退出 0）。
```

成功判据：五个 suite 全部 `passed`，且 `Executed N tests, with 0 failures`。当前 55 个用例：

| Suite | 数量 | 守着什么 |
|---|---|---|
| `PermissionDecisionTests` | 5 | `decide` 全矩阵（5 kind × 7 status × 2 canAskAgain = 70 行）、`.restricted`/`.unsupported` 永不 `.request`、可询问拒绝走 rationale、`deniedPermanently` 忽略陈旧的 `canAskAgain`、`decide` 与 kind 无关 |
| `PermissionPlanTests` | 18 | `plan` 优先级表逐行（空表 / 全 granted / 一个 notDetermined / 永久拒绝+可询问 / 只有永久拒绝 / 可询问拒绝 / 不可询问拒绝 / 只有 restricted / unsupported 混合 / restricted 不阻塞别人 / 顺序决定谁先问 / 缺失状态被跳过 / openSettings 不胜过可询问 kind）+ `requestableKind` 的"跳过无状态 kind / 按顺序取第一个可询问 kind / 无 askable 标记的拒绝不可询问" + `blockedKind` 命名"哪个 kind 让你去设置" |
| `PermissionKindTests` | 7 | 五个 kind 的 plist key（4 个具名 + notifications 为 nil）、key 互不相同、`requiredUsageDescriptionKeys`、`missingUsageDescriptionKeys` 精确报缺、rawValue 稳定 |
| `PermissionCoordinatorTests` | 17 | **永久拒绝/已授权/不支持/受限时 `request` 调用次数为 0**、弹框一次且结果进 outcome、拒绝→永久拒绝、`.limited` 全链路保留、批量只弹一个、批量无框可弹时开设置、设置打不开时如实返回状态、批量聚合取最弱、空批次、8 并发单飞、单飞不粘住（顺序两次 = 两次尝试） |
| `SystemPermissionGatewayPolicyTests` | 8 | 真实 gateway 的两个纯函数（`canAskAgain(for:)`、`afterPrompt(_:)`）+ `PermissionOutcome.init(status:)` 全映射 + 批量聚合规则 |

**这些测试是被证明过的，不是被相信的。** 每条不变量都做过变异测试：把实现改坏一处 → 对应 suite 变红 → 还原。19 个变异全部变红（`restricted → .request`、`deniedPermanently → .request`、可询问拒绝跳过 rationale、openSettings 压过可询问 kind、缺失状态当成 `.notDetermined`、缺失 canAskAgain 当成 `true`、批量不再开设置、协调器无条件 request、批量叠两个框、删掉单飞、in-flight 不清空、`.limited` 折叠成 `.granted`、`.notDetermined` 报 `.granted`、聚合把 limited 排在 granted 之上、`canAskAgain(for:)` 放宽到 denied、弹框后 denied 不升级、两个 kind 共用同一个 plist key、notifications 编一个 key、`.doNothing` 分支无条件 `.granted`）。
其中一条**最初没被抓住**：缺失状态的默认值当时写在两个地方（`requestableKind` 与 `plan`），只改一处时全绿——现在两处默认值各只有一个实现（`status(of:in:)` / `askable(_:in:)`），同一个变异立刻变红。

**覆盖缺口（不许用假测试填）**：
1. **`SystemPermissionGateway` 的框架映射没有任何自动化测试。** `AVCaptureDevice.authorizationStatus` / `PHPhotoLibrary.requestAuthorization` / `UNUserNotificationCenter` / `ATTrackingManager` 都需要真设备与真人回答，macOS 宿主上既没有相机也没有 ATT。能测的只有 `canAskAgain(for:)` / `afterPrompt(_:)` 两个纯函数（上面第 5 个 suite），其余靠下面的模拟器配方。
2. **`openSettings()` 的两条分支**（iOS 的 `UIApplication.openSettingsURLString`、macOS 的 Privacy 面板 URL）没有断言，只在宿主 demo 里人工验证过一次跳转。
3. **`UNUserNotificationCenter` 的 `.provisional` / `.ephemeral` → `.limited` 映射**没测：要真机 + 预配的 provisional 授权。
4. **并发单飞在真机上**没有测（只测了假 gateway）：真系统框无法并发注入。

**模拟器/真机配方（覆盖缺口 1–3）**：

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun simctl boot "iPhone 17"          # 若还没启动
xcodebuild test -scheme "SanatoAppKit-Package" \
  -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath /tmp/iosbuild

# 每轮之间把权限重置回 .notDetermined，否则第二次跑永远读到"拒绝"
xcrun simctl privacy booted reset all com.example.app.debug
```

人工核对清单（每项都要先 `reset all`）：相机允许 / 拒绝 / 再进页面（应进 `.openedSettings` 而不是再弹）；Photos 选"仅选中照片"（`ensure` 必须回 `.limited`，不许 `.granted`）；通知允许 / 不接受；tracking 允许 / 要求 App 不跟踪；在设置里改成"允许"后回前台重新 `ensure` 变 `.granted`。

## 与 Android 的差异

| # | Android `:permissionkit` | iOS `AppKitPermissionKit` | 为什么必须不同 |
|---|---|---|---|
| 1 | `shouldShowRequestPermissionRationale` 能表达"可询问的拒绝"，`.showRationaleThenRequest` 是常态 | 没有这个 API；`canAskAgain` 只有 `.notDetermined` 为真，`.showRationaleThenRequest` 在真实 gateway 上几乎不可达 | iOS 一旦答过就不再弹框，唯一的"再问"路径是设置。这个 action 保留是为了让自定义 gateway（自己记录"已解释未询问"）能用 |
| 2 | 拒绝后系统仍可二次询问（新会话/新触发） | 拒绝即终局：`afterPrompt(.denied) == .deniedPermanently` | TCC 按"每次安装"记录，不会因为再次调用而复现对话框 |
| 3 | 权限清单在 `AndroidManifest.xml` 里声明 | 无清单声明，改用 `Info.plist` 的 usage description（缺了**直接杀进程**） | iOS 的"声明"就是那段文案；`PermissionKind.usageDescriptionKey` 是对应物，`notifications` 没有 |
| 4 | 没有"部分授予"概念（API 33 的 `READ_MEDIA_VISUAL_USER_SELECTED` 有近似语义） | Photos 的 `.limited` 是一等状态，必须原样保留 | "仅选中照片"是 iOS 最重要的权限态之一，折叠进 `.granted` 会静默少数据 |
| 5 | 无 tracking 权限；广告归因靠系统设置 | `tracking` = ATT，`AppTrackingTransparency`（iOS 专属） | 框架不存在，所以 macOS 上该 kind 恒为 `.unsupported` |
| 6 | `PermissionKind` 对应 `Manifest.permission.*` 字符串 | 对应"能力"而不是框架调用；框架映射只在 `SystemPermissionGateway` | API 会换（Photos → PHPicker），能力不会 |
| 7 | 打开应用设置页用 `Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)` | `UIApplication.openSettingsURLString`（macOS 退化为 Privacy 面板 URL） | 平台 API 不同；返回值都是"打开成功"而不是"已授权" |
| 8 | 并发弹框在 Android 上会被系统排队 | iOS 会把第二个框静默丢弃，所以 `PermissionCoordinator` 必须是 `actor` + 单飞 | 不单飞就是"点了没反应"，且没有日志 |
