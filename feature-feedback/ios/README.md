# FeatureFeedback — 反馈页 + 邮件外壳（`mailto:` 默认 / 系统撰写器可选）+ 可注入的日志附件

> Android 对应：`:feature-feedback`｜依赖（机检）：`AppKitCommon`、`AppKitTelemetry`、`AppKitUI`｜谁依赖它：宿主（页面层，包内没有消费者）

一句话：**它只负责"把用户的话拼成一封信，交给一个 `FeedbackMailComposer`"**。真正的发送机制是宿主选的，日志从哪来也是宿主给的（包内**没有** `AppKitLogKit` 依赖）。

## 它做什么 / 不做什么

**做**：

- `FeedbackScreen`：`TextEditor` + 字数计数 + "附加诊断信息"开关 + 可选"查看附件"按钮 + 无邮件客户端警告 + 发送按钮。
- `FeedbackDraft`：草稿值（trim、4 字符下限、4000 字符上限、`payload` 截断）。
- `FeedbackMailBuilder` + `DeviceInfoProvider`：主题与正文（用户的话 + 四行环境快照）。
- `FeedbackMailComposer` 协议 + 两个实现：`MailtoMailComposer`（默认，`mailto:` URL）与 `SystemMailComposer`（`MFMailComposeViewController`，仅 `canImport(MessageUI) && canImport(UIKit)`）。
- `FeedbackLogAttachmentProvider` 协议 + `NoLogAttachmentProvider` 默认实现：日志附件的注入点。
- `FeedbackMailSender`：把"草稿 + 附件 + composer"接成一次发送，并保证没勾诊断时**一次都不读**日志。

**不做**：

- 不依赖 `AppKitLogKit`（也不能依赖：页面层只拿给它的能力）。日志桥由宿主写，见"最小用法"。
- 没有截图附件（Android 的 `FeedbackScreenshotHost` 没有对应物）。
- 没有内置的"问题追踪系统"后端；`FeedbackMailComposer` 是唯一的出口，宿主可以自己实现成 HTTP POST / Intercom / 任何东西。
- 不发任何网络请求，也没有 FileProvider（`FeedbackAttachment.contents` 是 `Data`，不进磁盘）。
- 不做"已发送"确认：`.presented` 只说明撰写器出现了。

## 公开 API 速查

### 值类型（`FeedbackMail.swift`、`FeedbackScreen.swift`）

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `FeedbackAttachment.init` | `(filename:mimeType:contents:Data)` | 一个附件 | 内容是 `Data` 不是 URL（撰写器要字节，`mailto:` 根本带不了） |
| `FeedbackMail.init` | `(recipient:subject:body:attachments: = [])` | 一封待发的信 | 值类型，可断言 |
| `FeedbackComposeOutcome` | `enum: presented / openedExternally / unavailable(String)` | 交接结果 | `openedExternally` **意味着附件丢了**，且算成功 |
| `FeedbackComposeOutcome.isSuccess` | `var Bool` | 前两种为 `true` | 不要把 `.unavailable` 当成功 |
| `FeedbackComposeOutcome.userMessage` | `var String?` | 事后要给用户看的话 | 成功两条为 `nil`（客户端已经在屏幕上了） |
| `FeedbackDraft.maxMessageLength` | `static let = 4_000` | 上限 | 计数与 `payload` 共用它 |
| `FeedbackDraft.init` | `(message: = "", includeDiagnostics: = false)` | 草稿 | **默认不勾诊断信息**（opt-in，2026-12 从 opt-out 改成 opt-in），见"常见坑" |
| `FeedbackDraft.trimmedMessage` | `var String` | 去首尾空白 | 计数用这个 |
| `FeedbackDraft.isSubmittable` | `var Bool` | 能否发 | `4...4000` 个字符（trim 之后） |
| `FeedbackDraft.payload` | `var String` | 实际发出去的话 | 截到 4000，与计数器一致 |

### 协议与实现

| 成员 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `FeedbackMailComposer` | `protocol: AnyObject`；`var canCompose: Bool { get }`、`compose(_:) async -> FeedbackComposeOutcome` | 撰写/发送接缝 | `canCompose` 必须**廉价同步** |
| `FeedbackLogAttachmentProvider` | `protocol: AnyObject`；`logAttachments() async -> [FeedbackAttachment]` | 日志来源 | 返回 `[]` 是合法的"现在没有日志" |
| `NoLogAttachmentProvider` | `final class`，`.shared` / `init()` | 默认：没有附件 | 没配日志的宿主照样有可用的反馈按钮 |
| `MailtoMailComposer.init` | `(open: @escaping (URL) async -> Bool = MailtoMailComposer.systemOpen)` | `mailto:` 实现 | `canCompose` 恒为 `true` |
| `MailtoMailComposer.url(for:)` | `static func -> URL?` | 拼 `mailto:` | 收件人在 path、subject/body 是 query item（`&`/换行会被正确编码） |
| `MailtoMailComposer.systemOpen(_:)` | `static func (URL) async -> Bool` | `UIApplication.open` / `NSWorkspace.open` | UIKit 路径显式跳 `@MainActor` |
| `SystemMailComposer.init` | `(recipient:presenter: () -> UIViewController?)` | 系统撰写器 | **宿主必须持有实例**（delegate 是 weak） |
| `FeedbackMailSender.init` | `(composer:attachmentProvider: = NoLogAttachmentProvider.shared, recipient:)` | 一次发送 | `recipient` 是兜底收件人 |
| `FeedbackMailSender.canCompose` | `var Bool` | 转发 composer 的 `canCompose` | 用来提前禁用发送按钮 |
| `FeedbackMailSender.send(draft:buildInfo:)` | `func async -> FeedbackComposeOutcome` | 组装并交接 | 未勾诊断时**不调** `logAttachments()` |

### 组装与页面

| 成员 | 签名 | 用途 |
|---|---|---|
| `FeedbackMailBuilder.mail` | `static (draft:buildInfo:recipient:attachments: = [], device: = 当前设备, os: = 当前系统) -> FeedbackMail` | 一封完整的信 |
| `FeedbackMailBuilder.subject` | `static (buildInfo:) -> String` | `Feedback — <App> <版本> (<SHA>)` |
| `FeedbackMailBuilder.body` | `static (draft:buildInfo:device:os:) -> String` | 用户的话 + 空行 + 环境快照 |
| `DeviceInfoProvider.snapshot` | `static (buildInfo:device:os:) -> String` | 四行：`App:` / `Git SHA:` / `Device:` / `OS:` |
| `DeviceInfoProvider.currentDeviceDescription` | `static var String` | `UIDevice.model` / `"Mac"` / `"unknown"` |
| `DeviceInfoProvider.currentOSDescription` | `static var String` | `ProcessInfo.operatingSystemVersionString` |
| `FeedbackScreen.init` | `(draft: = FeedbackDraft(), isSubmitting: = false, errorMessage: String? = nil, canComposeMail: = true, attachmentCount: = 0, telemetry: any Telemetry = NoOpTelemetry.shared, onDraftChange: = { _ in }, onAttachLogs: (() -> Void)? = nil, onSubmit: @escaping (FeedbackDraft) -> Void)` | 反馈页 |

## 状态与导航

**屏幕无状态**：`FeedbackScreen` 只渲染传进来的 `draft`、`isSubmitting`、`errorMessage`、`canComposeMail`、`attachmentCount`；所有编辑都通过 `onDraftChange` 回吐一个新 `FeedbackDraft`。

- **没有导航概念**：这一屏没有 `onNavigateBack`，也不管自己怎么被呈现。宿主自己放进 `NavigationStack` / sheet。
- **附件不是一个屏幕**：`onAttachLogs` 是可选闭包，`nil` 时连按钮都不出现；按钮文案由 `attachmentCount` 决定（`0` → "No logs attached yet"，`n` → "Review n attached file(s)"）。附件内容不进这一屏——它只被计数。
- **提交只有一个出口**：`onSubmit(draft)`。发不发、怎么发（`FeedbackMailSender` 还是自家后端）完全是宿主的决定。

## 不变量（改代码前必读）

1. **`mailto:` 会丢附件，而且必须如实报 `.openedExternally`。** `MailtoMailComposer` 只能带 recipient/subject/body。声称附上了日志是撒谎，写成 `.unavailable` 又是把"其实发出去了"报成失败。两个方向都错，所以 `openedExternally` 是第三种状态，`isSuccess == true`、`userMessage == nil`。
2. **默认 composer 是 `mailto:`，不是 `MFMailComposeViewController`。** 理由：`canSendMail()` 在没配邮件账户时返回 `false`，而以 Gmail 网页版当邮箱的用户很多——MessageUI-only 的接法在这些设备上是一个点了没反应的按钮。`mailto:` 是唯一"总有机会成功"的机制。**不要**把默认值改回 MessageUI。
3. **未勾选诊断信息时，附件要在两层都丢掉。** 第一层在 `FeedbackMailBuilder.mail`（构造期按 `draft.includeDiagnostics` 清空），第二层在 `FeedbackMailSender.send`（压根不调 `logAttachments()`）。只守一层会怎样：宿主自己 `FeedbackMailBuilder.mail(... attachments: 一堆)` 就把用户没同意的日志发走了；只守构造期则会白读一遍日志（读+压缩是用户没要求的延迟）。
4. **`SystemMailComposer` 必须由宿主持有。** `MFMailComposeViewController.mailComposeDelegate` 是 weak，只在调用栈上活着的 composer 会在 `compose` 返回时被释放，sheet 再也关不掉（经典的"反馈页冻住"）。这一条没有编译期保护。
5. **`.presented` ≠ 已发送。** `SystemMailComposer.compose` 在 `present(...)` 之后立刻返回 `.presented`；用户后面取消还是点发送，`FeedbackMailSender` 不知道也不该等。
6. **`FeedbackScreen` 的"没有邮件客户端"警告只在 `canComposeMail: false` 时出现**，而 `MailtoMailComposer.canCompose` 恒为 `true`。用默认 composer 就永远不会看到这条警告——这是对的（`mailto:` 无从预判），但**别以为它替你检查了邮件账户**。
7. **诊断信息默认不勾**（`FeedbackDraft(includeDiagnostics: false)`）。这里以前是 `true`（opt-out），改动的理由和 Android 侧 `:feature-feedback` 一致：附件里是日志（可能含用户当时正在看的第三方内容），附带是用户的选择，不是我们默认多传一份。宿主想恢复 opt-out 必须自己显式传 `includeDiagnostics: true`，并且承担"用户没看到开关就发送"的责任。
8. **附件内容是 `Data`，不是 URL。** 换成 URL 会同时破坏三件事：`mailto:` 无法编码、文件可能在"附加"和"发送"之间消失、以及把宿主磁盘路径泄漏给撰写器。
9. **`DeviceInfoProvider` 的环境快照是四个跨平台对齐的行**（`App:` / `Git SHA:` / `Device:` / `OS:`）。改字段名等于让两个平台的支持邮件不可比，Android 的 `feature-feedback` 也是这四行。
10. **`FeedbackAttachment` / `FeedbackMail` / `FeedbackComposeOutcome` 都是 `Sendable` 值类型，`composer` / provider 是 `AnyObject` 协议。** 想在 actor 里用 composer 就先确认它不是 `@MainActor` 隔离的（`SystemMailComposer` 内部会跳主线程做 `present`）。

## 最小用法（可直接复制）

```swift
import AppKitCommon
import AppKitLogKit
import FeatureFeedback
import SwiftUI

/// 日志附件：宿主三行把 `AppKitLogKit` 接成 `FeedbackLogAttachmentProvider`。
/// 包内没有这条边（`FeatureFeedback` 不依赖 `AppKitLogKit`），所以桥必须住在宿主。
final class LogArchiveAttachments: FeedbackLogAttachmentProvider {
    private let logKit: LogKit

    init(logKit: LogKit = LogKit.shared) {
        self.logKit = logKit
    }

    func logAttachments() async -> [FeedbackAttachment] {
        _ = logKit.flushBlocking(timeout: 1)          // 别在 UI 线程上调，见 AppKitLogKit
        return logKit.archiveURLs().compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return FeedbackAttachment(
                filename: url.lastPathComponent,
                mimeType: "application/octet-stream",
                contents: data
            )
        }
    }
}

struct FeedbackHostView: View {
    private let buildInfo = AppBuildInfo.current()
    private let sender = FeedbackMailSender(
        composer: MailtoMailComposer(),
        attachmentProvider: LogArchiveAttachments(),
        recipient: "support@example.com"
    )

    @State private var draft = FeedbackDraft()
    @State private var errorMessage: String?

    var body: some View {
        FeedbackScreen(
            draft: draft,
            errorMessage: errorMessage,
            canComposeMail: sender.canCompose,
            onDraftChange: { draft = $0 },
            onSubmit: { submitted in Task { await send(submitted) } }
        )
    }

    private func send(_ submitted: FeedbackDraft) async {
        let outcome = await sender.send(draft: submitted, buildInfo: buildInfo)
        errorMessage = outcome.userMessage           // 只有 .unavailable 才有话可说
    }
}
```

想要真能带附件的系统撰写器（iOS + MessageUI）：

```swift
#if canImport(MessageUI) && canImport(UIKit)
import FeatureFeedback
import MessageUI
import UIKit

/// `SystemMailComposer` 只在真正能编到 `MessageUI` 的目标里存在，
/// 所以「选哪个 composer」这件事也必须在同样条件下分支。
func makeSystemComposer(root: @escaping () -> UIViewController?) -> any FeedbackMailComposer {
    SystemMailComposer(recipient: "support@example.com", presenter: root)
}
#endif
```

> 别忘了把这个 `composer` 存到宿主的某个长生命周期对象上（`AppComposition` 之类），否则 sheet 关不掉。

成功判据：

```bash
cd ios && ./tools/build-test.sh              # ✓ module graph OK
swift test   # 全量跑，按 suite 名 grep "Test Suite 'FeatureFeedbackTests'"     # 全绿
./demo/ios/run-demo.sh                           # 模拟器里点 Settings →（宿主接的）反馈页，发送会拉起邮件 App
```

## 常见坑 / 不要做

- **调查"为什么日志没附上"先看音量**：`mailto:` 路径（默认）**永远不会**带附件，不管 `includeDiagnostics` 是 `true` 还是 `false`。要附件只能换 `SystemMailComposer`（或自己实现 composer）。
- **日志是加密的。** `AppKitLogKit` 的归档是密文，收件人还需要私钥（`logkit-decrypt`）。所以"附上日志"不等于"支持工程师能读"——把私钥交付路径也写进 runbook，不要在 SDK 里偷偷解密。
- **`../../docs/ios-architecture.md` 的"待办 5"读法要小心**：那里写"`FeatureFeedback` 的日志附件没有默认实现"。准确的说法是——**默认实现有**（`NoLogAttachmentProvider`，返回 `[]`），缺的是"从 `AppKitLogKit` 读归档"这条具体实现，而它必须住在宿主（加边会破页面的依赖规则）。
  > ⚠️ 措辞过时处未修（写文档时不允许改 `docs/ios-architecture.md`）。
- **别在 `FeedbackScreen` 之外重复做 `isSubmittable` 判断。** 阈值（trim 后 4~4000 字符）只应该有一处；现在就是 `FeedbackDraft.isSubmittable`，按钮和宿主的 `onSubmit` 都该用它。
- **`onAttachLogs` 传了但 `draft.includeDiagnostics == false` 时按钮不显示**——这是有意的（勾掉诊断还让用户点"查看日志"是自相矛盾）。
- **`FeedbackScreen` 会自己发一条 `feedback_submit` 遥测事件**（参数 `diagnostics: "1"/"0"`），用的是传入的 `telemetry`（默认 `NoOpTelemetry`）。宿主自己也发一条会得到双份漏斗。
- **不要在 macOS 目标里引用 `SystemMailComposer`。** 整个类型在 `#if canImport(MessageUI) && canImport(UIKit)` 里，`swift build`（macOS 宿主）时它**根本不参与编译**，引用会编译失败。同理，改这个文件之后必须跑一次模拟器那条命令（`../../docs/ios-agents.md`）。
- **别把 composer 换成 `@MainActor` 类却不改协议。** `compose` 是 `async` 非隔离方法；把实现整个标 `@MainActor` 会让 `FeedbackMailSender`（非隔离）调用时报隔离错误。
- **`MailtoMailComposer.url(for:)` 不要改成字符串拼接。** subject 里出现 `&` 或换行正是 bug 报告的样子（有测试守着）。
- **`recipient` 有两处**：`FeedbackMailSender(recipient:)` 与 `SystemMailComposer(recipient:)`。`SystemMailComposer` 用 `mail.recipient.isEmpty ? recipient : mail.recipient` 兜底，所以两处传同一个地址最省心。

## 测试

`swift test   # 全量跑，按 suite 名 grep "Test Suite 'FeatureFeedbackTests'"`（3 个文件）：

| 文件 | 守的是什么 |
|---|---|
| `FeedbackDraftTests` | 空/纯空白不可提交、`hi` 太短、trim 后校验、超长时按钮不可点但 `payload` 被截到 4000 |
| `FeedbackMailTests` | 主题含版本与 SHA、无 SHA 时写 `unknown`、正文顺序（用户的话在前）与四行快照、**构造期丢附件**、正文遵守长度截断、`mailto:` 的 percent-encoding（`&`、换行）、`userMessage` 只给死路 |
| `FeedbackMailSenderTests` | 勾诊断 → provider 被调一次且附件进了 composer、**不勾诊断 → provider 一次都不调**、`.unavailable` 原样透出、`canCompose` 转发、`NoLogAttachmentProvider` 返回空 |

**测试覆盖空白**：

- `MailtoMailComposer.compose` 的三条分支（URL 成功 → `.openedExternally`、`open` 返回 `false` → `.unavailable`、URL 拼不出）**没有测试**，而 `open:` 参数就是为可测而存在的。
- `SystemMailComposer` 一行都没测（macOS 上编不到；要测只能在模拟器里做 UI 测试）。
- `FeedbackScreen` 的渲染与那条 `feedback_submit` 事件没有测试。
- `DeviceInfoProvider.currentDeviceDescription` / `currentOSDescription` 没有断言（平台分支）。

## 与 Android 的差异

| 方面 | Android `:feature-feedback` | iOS `FeatureFeedback` |
|---|---|---|
| 发送机制 | `ACTION_SEND_MULTIPLE` intent 交给已装客户端；`mailto:` 兜底 | 默认 `mailto:`；可选 `MFMailComposeViewController`（唯一能带附件的） |
| 附件能带吗 | 能（intent + FileProvider） | 只有 `SystemMailComposer`；`mailto:` 明确丢附件→`.openedExternally` |
| 日志来源 | `:core-telemetry` 的 `RingLogBuffer`（内存环） | `FeedbackLogAttachmentProvider` 协议注入；包内默认 `[]` |
| 截图 | `FeedbackScreenshotHost` 包住内容根节点截图 | **没有**（`FeedbackAttachment` 理论上能塞任何数据，但没有捕获机制） |
| FileProvider | `${applicationId}.feedback.fileprovider` | 无（附件是内存字节） |
| 权限/清单 | 模块自带 manifest（`<queries>`/`<provider>`） | 无（`mailto:` / MessageUI 都不需要） |
| 正文格式 | 不可配置（与 iOS 同四行，但字段格式各自固定） | `FeedbackMailBuilder` + `DeviceInfoProvider`，同样四行、同样不可配置 |
| 文案 | `appkit_` 字符串资源可覆盖 | 全部硬编码英文（这一屏**没有**文案注入点） |
| Hilt | `FeedbackRoute` + `feedbackGraph(navController)` | 无 Route/图；页面无状态，`onSubmit` 是唯一出口 |
