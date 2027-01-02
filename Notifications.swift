import Foundation
import UserNotifications
import AppKit
import SwiftUI
import Combine

enum NotificationSendError: LocalizedError {
    case notAuthorized

    var errorDescription: String? {
        "通知未授权：请在系统设置 › 通知 中允许 AI Lock 发送通知。"
    }
}

final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    private override init() { super.init() }

    private static let auditCategory = "ailock.audit"
    private static let muteAction = "ailock.audit.mute"
    static let processCategory = "ailock.process"
    private static let endProcessAction = "ailock.process.end"

    func start() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // One action shows as a button on the banner. The event has already happened, so there is nothing to allow or block.
        center.setNotificationCategories([UNNotificationCategory(
            identifier: Self.auditCategory,
            actions: [UNNotificationAction(identifier: Self.muteAction, title: L10n.text("不再提醒"), options: [])],
            intentIdentifiers: [], options: []
        ), UNNotificationCategory(
            // A leftover or runaway program is still running, so here the user can still act on it.
            identifier: Self.processCategory,
            actions: [UNNotificationAction(identifier: Self.endProcessAction, title: L10n.text("结束程序"), options: [.destructive]),
                      UNNotificationAction(identifier: Self.muteAction, title: L10n.text("不再提醒"), options: [])],
            intentIdentifiers: [], options: []
        )])
        center.getNotificationSettings { settings in
            log("通知权限状态：\(settings.authorizationStatus.rawValue)")
        }
    }

    func requestAuthorization(completion: @escaping (UNAuthorizationStatus) -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                    log("请求通知授权：granted=\(granted) error=\(error?.localizedDescription ?? "无")")
                    center.getNotificationSettings { updated in
                        DispatchQueue.main.async { completion(updated.authorizationStatus) }
                    }
                }
            default:
                DispatchQueue.main.async { completion(settings.authorizationStatus) }
            }
        }
    }

    var auditEnabled: Bool {
        UserDefaults.standard.object(forKey: "alert.aiAudit.enabled") as? Bool ?? true
    }

    private var lastAuditAlert: [String: Date] = [:]
    /// Agents repeat routine actions every minute or so; one banner per tool and action in this window is enough.
    private let auditRepeatInterval: TimeInterval = 600

    // Called on the main queue only for newly delivered, deduplicated events. Answered prompts are not repeated,
    // and suspicious-but-common actions (an agent reading .env) stay on the activity page instead of interrupting.
    func reportAudit(_ records: [FileAuditRecord]) {
        guard auditEnabled else { return }
        let now = Date()
        lastAuditAlert = lastAuditAlert.filter { now.timeIntervalSince($0.value) < auditRepeatInterval }
        for record in records {
            guard let threat = record.threat else { continue }
            let headline: String
            switch record.decision {
            case "user-allowed", "user-denied": continue
            case "denied", "timeout-denied": headline = "已拦截 AI 危险操作"
            case "timeout-allowed": headline = "AI 危险操作已超时放行"
            default:
                guard threat.level == .high else { continue }
                headline = "发现 AI 危险操作"
            }
            let tool = record.aiTool
            guard !AuditExtensionClient.shared.notificationsMuted(tool: tool, title: threat.title) else { continue }
            let key = tool + "|" + threat.title + "|" + headline
            guard lastAuditAlert[key] == nil else { continue }
            lastAuditAlert[key] = now
            let content = UNMutableNotificationContent()
            content.title = L10n.text(headline)
            content.subtitle = tool + " · " + L10n.text(threat.title)
            content.body = L10n.text(threat.risk)
            content.sound = .default
            content.categoryIdentifier = Self.auditCategory
            content.userInfo = ["tool": tool, "threat": threat.title]
            UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "ailock.audit.\(UUID().uuidString)", content: content, trigger: nil
            )) { error in
                if let error { log("审计通知失败：\(error.localizedDescription)") }
            }
        }
    }

    /// A tool that reported its calls through AI Lock's hook stopped doing so: its configuration lost the hook.
    func reportHookRemoved(_ tool: String) {
        let content = UNMutableNotificationContent()
        content.title = L10n.format("%{0} 的 AI Lock 钩子被移除了", arguments: [tool])
        content.body = L10n.text("以后它的操作不会再被记录。如果不是你删的，可能是 AI 或其他程序改了它的设置；可以在 AI 行为页重新接入。")
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "ailock.hook.removed.\(tool)", content: content, trigger: nil)) { error in
            if let error { log("钩子移除通知失败：\(error.localizedDescription)") }
        }
    }

    /// Rows of the local history did not carry this app's seal: something rewrote, planted or deleted records.
    func reportHistoryTampered() {
        let content = UNMutableNotificationContent()
        content.title = L10n.text("AI 活动记录被改动过")
        content.body = L10n.text("有程序绕过 AI Lock 改写、删除或塞入了本地记录。AI 可能在掩盖它做过的事，请留意最近的 AI 活动。")
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "ailock.history.tampered", content: content, trigger: nil)) { error in
            if let error { log("记录改动通知失败：\(error.localizedDescription)") }
        }
    }

    /// The stored protection settings did not carry this app's seal (see ProtectionSeal) and were reset.
    func reportProtectionTampered() {
        let content = UNMutableNotificationContent()
        content.title = L10n.text("AI 防护设置被改动过")
        content.body = L10n.text("有程序绕过 AI Lock 改写了防护设置或「总是允许」列表，已恢复默认。请到 AI 活动 › 设置检查一遍。")
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "ailock.protection.tampered", content: content, trigger: nil)) { error in
            if let error { log("防护设置改动通知失败：\(error.localizedDescription)") }
        }
    }

    /// A secret the AI read, followed by an upload command or a connection to a new address from the same AI; found
    /// once the command or connection arrives.
    func reportCredentialEscalations(_ items: [(record: FileAuditRecord, escalation: AuditEscalation)]) {
        guard auditEnabled else { return }
        for (record, escalation) in items {
            let threat = escalation.threat
            let tool = record.aiTool, key = tool + "|" + threat.title
            guard !AuditExtensionClient.shared.notificationsMuted(tool: tool, title: threat.title), lastAuditAlert[key] == nil else { continue }
            lastAuditAlert[key] = Date()
            let content = UNMutableNotificationContent()
            content.title = L10n.text("发现 AI 危险操作")
            content.subtitle = tool + " · " + L10n.text(threat.title)
            content.body = L10n.text(threat.risk) + "\n" + L10n.format(escalation.basisTemplate, arguments: escalation.basisArguments) + "\n" + record.path
            content.sound = .default
            content.categoryIdentifier = Self.auditCategory
            content.userInfo = ["tool": tool, "threat": threat.title]
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "ailock.audit.\(UUID().uuidString)", content: content, trigger: nil)) { error in
                if let error { log("审计通知失败：\(error.localizedDescription)") }
            }
        }
    }

    /// Programs an AI tool started reached internet addresses none of its programs had reached before.
    func reportNovelDestinations(tool: String, lines: [String], count: Int) {
        guard auditEnabled else { return }
        let title = NetworkActivityRecorder.novelTitle
        let content = UNMutableNotificationContent()
        content.title = L10n.format("%{0} 启动的程序连接了 %{1} 个以前没连过的地址", arguments: [tool, String(count)])
        content.body = lines.joined(separator: "\n") + "\n" + L10n.text("如果不是你让它做的，可以在网络活动里查看或结束这个程序。")
        content.sound = .default
        content.categoryIdentifier = Self.auditCategory
        content.userInfo = ["tool": tool, "threat": title]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "ailock.network.novel.\(UUID().uuidString)", content: content, trigger: nil)) { error in
            if let error { log("新地址通知失败：\(error.localizedDescription)") }
        }
    }

    func sendTestNotification(completion: @escaping (Result<Void, Error>) -> Void) {
        requestAuthorization { status in
            guard status == .authorized || status == .provisional else {
                completion(.failure(NotificationSendError.notAuthorized))
                return
            }
            let content = UNMutableNotificationContent()
            content.title = L10n.text("AI Lock 测试通知")
            content.body = L10n.text("通知权限已配置，可收到资源预警。")
            content.sound = .default
            let request = UNNotificationRequest(identifier: "ailock.test.\(UUID().uuidString)",
                                                content: content,
                                                trigger: UNTimeIntervalNotificationTrigger(timeInterval: 0.5, repeats: false))
            UNUserNotificationCenter.current().add(request) { error in
                log("测试通知 add 结果：\(error?.localizedDescription ?? "成功")")
                DispatchQueue.main.async { completion(error.map { .failure($0) } ?? .success(())) }
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let request = response.notification.request
        guard request.identifier.hasPrefix("ailock.audit.") || request.identifier.hasPrefix("ailock.process.") else { completionHandler(); return }
        switch response.actionIdentifier {
        case Self.endProcessAction:
            let userInfo = request.content.userInfo
            DispatchQueue.main.async { AIProcessWatcher.shared.endFromNotification(userInfo) }
        case Self.muteAction:
            guard let tool = request.content.userInfo["tool"] as? String, let title = request.content.userInfo["threat"] as? String else { break }
            DispatchQueue.main.async { AuditExtensionClient.shared.muteNotifications(tool: tool, title: title) }
            center.getDeliveredNotifications { delivered in
                center.removeDeliveredNotifications(withIdentifiers: delivered.filter {
                    $0.request.content.userInfo["tool"] as? String == tool && $0.request.content.userInfo["threat"] as? String == title
                }.map(\.request.identifier))
            }
        case UNNotificationDefaultActionIdentifier:
            DispatchQueue.main.async { _ = DashboardWindow.open(.files) }
        default: break
        }
        completionHandler()
    }
}

/// Floating panel for "ask" mode, one request at a time. A notification banner can be hidden by Focus modes and
/// cannot carry the countdown, so the panel floats above other windows on every Space without taking focus from the
/// app the user is typing in. It has no keyboard shortcuts for the same reason: a keystroke meant for another
/// window must never answer a prompt. When nobody answers, the extension allows the request at the deadline.
final class AuditPromptPanelController {
    static let shared = AuditPromptPanelController()
    private var panel: NSPanel?
    private var host: NSHostingView<AnyView>?
    private var shownID: String?
    private var subscription: AnyCancellable?

    func start() {
        guard subscription == nil else { return }
        subscription = AuditExtensionClient.shared.$prompts.combineLatest(NetworkActivityRecorder.shared.$uploadPrompts)
            .receive(on: RunLoop.main)
            .sink { [weak self] prompts, uploads in self?.show(prompts, uploads) }
    }

    /// Extension requests come first: they hold a program back and expire on their own.
    private func show(_ prompts: [AuditPrompt], _ uploads: [NetworkUploadPrompt]) {
        let queued = prompts.count + uploads.count - 1
        let id: String
        let content: AnyView
        if let prompt = prompts.first {
            id = prompt.id
            content = AnyView(AuditPromptView(prompt: prompt, queued: queued, onResize: { [weak self] in self?.fit() }).id(prompt.id))
        } else if let upload = uploads.first {
            id = upload.id.uuidString
            content = AnyView(NetworkUploadPromptView(prompt: upload, queued: queued, onResize: { [weak self] in self?.fit() }).id(upload.id))
        } else {
            // A hidden view would go on counting down every second for as long as the app runs.
            panel?.orderOut(nil); panel?.contentView = nil; host = nil; shownID = nil; return
        }
        let panel = self.panel ?? Self.makePanel()
        self.panel = panel
        // The request on screen keeps its view, so a newly queued one does not reset the checkbox or the details.
        let replacing = shownID != nil
        if let host, shownID == id {
            host.rootView = content
        } else {
            let host = NSHostingView(rootView: content)
            self.host = host
            panel.contentView = host
        }
        shownID = id
        fit(keepTop: replacing)
        panel.orderFrontRegardless()
    }

    /// Resizes to the content and keeps the panel at the top-right corner, or at its current top edge while shown.
    private func fit(keepTop: Bool = true) {
        guard let panel, let host else { return }
        let top = panel.frame.maxY
        panel.setContentSize(host.fittingSize)
        guard let screen = NSScreen.main?.visibleFrame else { return }
        panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - panel.frame.width - 16, y: keepTop && panel.isVisible ? top : screen.maxY - 16))
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 200), styleMask: [.titled, .nonactivatingPanel, .utilityWindow], backing: .buffered, defer: true)
        panel.title = L10n.text("AI Lock 安全提醒")
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return panel
    }
}

private enum AnswerMemory: Hashable { case once, run, hour }

private struct AuditPromptView: View {
    let prompt: AuditPrompt
    let queued: Int
    let onResize: () -> Void
    @State private var memory = AnswerMemory.run
    @State private var details = false
    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    private var high: Bool { prompt.threat.level == .high }
    private var tint: Color { high ? Lumen.Palette.danger : Lumen.Palette.caution }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 46, height: 46)
                    .background(tint.opacity(0.13), in: Circle())
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Pill(prompt.threat.level.title, tone: high ? .danger : .caution)
                        Text(L10n.text(prompt.threat.category.title)).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                    }
                    Text(L10n.format("%{0} 想要%{1}", arguments: [prompt.application, L10n.text(prompt.threat.title)]))
                        .font(.system(size: 15 * Lumen.scale, weight: .semibold))
                        .foregroundStyle(Lumen.Palette.text)
                    Text(L10n.text(prompt.threat.risk))
                        .font(Lumen.Typo.body())
                        .foregroundStyle(Lumen.Palette.textMuted)
                    if let advice = prompt.threat.advice {
                        Label(L10n.text(advice), systemImage: "lightbulb")
                            .font(Lumen.Typo.caption())
                            .foregroundStyle(Lumen.Palette.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let upload = prompt.upload {
                        Text(upload)
                            .font(Lumen.Typo.mono(11))
                            .foregroundStyle(Lumen.Palette.text)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(Lumen.Palette.sunken, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .textSelection(.enabled)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            StablePicker(L10n.text("这次的选择记住多久"), selection: $memory, options: [
                (.once, L10n.text("只这一次")), (.run, L10n.text("本次运行")), (.hour, L10n.text("1 小时"))
            ])
            .pickerStyle(.segmented)
            .font(Lumen.Typo.dense())
            .help(L10n.text("「本次运行」：这个 AI 这次运行期间同类操作不再询问；「1 小时」：一小时内这个 AI 的同类操作直接放行，拦截时按「本次运行」处理"))
            if prompt.tainted {
                Text(L10n.text("这个 AI 刚运行过从网上下载的程序，之前选过的「总是允许」「1 小时」「本次运行」这次都不算数，需要你重新确认。"))
                    .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.cautionInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button(L10n.text("总是允许")) { AuditExtensionClient.shared.alwaysAllow(prompt) }
                    .lumenButton(.plain)
                    .help(L10n.text("以后这个 AI 的同类操作都直接放行，不再提示。可在 AI 活动 › 设置中撤销。"))
                Spacer()
                Button(L10n.text("放行")) {
                    switch memory {
                    case .once: AuditExtensionClient.shared.answer(prompt, allow: true, remember: false)
                    case .run: AuditExtensionClient.shared.answer(prompt, allow: true, remember: true)
                    case .hour: AuditExtensionClient.shared.alwaysAllow(prompt, until: Date().addingTimeInterval(3600))
                    }
                }
                    .lumenButton(.secondary)
                Button(L10n.text("拦截（推荐）")) { AuditExtensionClient.shared.answer(prompt, allow: false, remember: memory != .once) }
                    .lumenButton(.primary, icon: "hand.raised.fill")
            }
            HStack(spacing: 8) {
                Text(L10n.format("%{0} 秒后自动放行并记录", arguments: [String(max(0, Int(prompt.respondBy.timeIntervalSince(now).rounded(.up))))]))
                if queued > 0 { Text(L10n.format("另有 %{0} 个请求等待", arguments: [String(queued)])) }
                Spacer()
                Button(L10n.text(details ? "收起详情" : "技术详情")) {
                    details.toggle()
                    DispatchQueue.main.async(execute: onResize)
                }
                .lumenButton(.plain, compact: true)
            }
            .font(Lumen.Typo.caption())
            .foregroundStyle(Lumen.Palette.textFaint)
            if details {
                VStack(alignment: .leading, spacing: 3) {
                    DetailPair(key: prompt.upload == nil ? "位置" : "上传内容", value: prompt.path, mono: true)
                    if let destination = prompt.destination { DetailPair(key: prompt.upload == nil ? "目标路径" : "目标主机", value: destination, mono: true) }
                    DetailPair(key: "发起程序", value: prompt.executable, mono: true)
                    DetailPair(key: "具体动作", value: L10n.text(prompt.action))
                    DetailPair(key: "命中规则", value: prompt.rule, mono: true)
                    if !prompt.lineage.isEmpty { DetailPair(key: "进程链", value: prompt.lineage.joined(separator: " → "), mono: true) }
                }
                .textSelection(.enabled)
            }
        }
        .padding(18)
        .frame(width: 460, alignment: .leading)
        .onReceive(tick) { now = $0 }
    }
}

/// An AI-started program is already sending; nothing waits on this answer, so there is no countdown.
private struct NetworkUploadPromptView: View {
    let prompt: NetworkUploadPrompt
    let queued: Int
    let onResize: () -> Void
    @State private var details = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "icloud.and.arrow.up.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Lumen.Palette.danger)
                    .frame(width: 46, height: 46)
                    .background(Lumen.Palette.danger.opacity(0.13), in: Circle())
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Pill("高危", tone: .danger)
                        Text(L10n.text("上传风险")).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                    }
                    Text(L10n.format("%{0} 启动的 %{1} 正在大量上传数据", arguments: [prompt.aiTool, prompt.program]))
                        .font(.system(size: 15 * Lumen.scale, weight: .semibold))
                        .foregroundStyle(Lumen.Palette.text)
                    Text(L10n.format("约 %{0} 秒内已经上传了 %{1}。如果这不是你让它做的，它可能正在把你的文件传出去。",
                                     arguments: [String(prompt.seconds), UnitFormat.bytes(UInt64(max(0, prompt.bytes)))]))
                        .font(Lumen.Typo.body())
                        .foregroundStyle(Lumen.Palette.textMuted)
                    if let evidence = prompt.evidence, let file = evidence.files.first {
                        Text(L10n.text(evidence.commandHost == nil ? "可能相关的文件" : "上传命令指定的文件")
                             + " · " + (file.path as NSString).lastPathComponent)
                            .font(Lumen.Typo.caption()).lineLimit(1).truncationMode(.middle)
                            .help(file.path)
                    } else {
                        Text(L10n.text("内容未知")).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                    }
                    if !prompt.destinations.isEmpty {
                        Text(prompt.destinations.prefix(3).joined(separator: "\n"))
                            .font(Lumen.Typo.mono(11))
                            .foregroundStyle(Lumen.Palette.text)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(Lumen.Palette.sunken, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .textSelection(.enabled)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button(L10n.text("总是允许")) { NetworkActivityRecorder.shared.answer(prompt, .allowAlways) }
                    .lumenButton(.plain)
                    .help(L10n.text("以后这个 AI 启动的同一程序大量上传时直接放行，不再提示。可在 AI 活动 › 设置中撤销。"))
                Spacer()
                Button(L10n.text("放行")) { NetworkActivityRecorder.shared.answer(prompt, .allow) }
                    .lumenButton(.secondary)
                Button(L10n.text("拦截（推荐）")) { NetworkActivityRecorder.shared.answer(prompt, .block) }
                    .lumenButton(.primary, icon: "hand.raised.fill")
                    .help(L10n.text("立即结束这个程序；已经传出去的数据无法收回。"))
            }
            HStack(spacing: 8) {
                Text(L10n.text(prompt.paused ? "已先暂停这个程序，不会再往外传；1 分钟内没回答，按 AI 防护里「没来得及回答时」的设置处理"
                                             : "拦截会立即结束这个程序"))
                    .fixedSize(horizontal: false, vertical: true)
                if queued > 0 { Text(L10n.format("另有 %{0} 个请求等待", arguments: [String(queued)])) }
                Spacer()
                Button(L10n.text(details ? "收起详情" : "技术详情")) {
                    details.toggle()
                    DispatchQueue.main.async(execute: onResize)
                }
                .lumenButton(.plain, compact: true)
            }
            .font(Lumen.Typo.caption())
            .foregroundStyle(Lumen.Palette.textFaint)
            if details {
                VStack(alignment: .leading, spacing: 3) {
                    DetailPair(key: "程序", value: prompt.executable ?? prompt.program, mono: true)
                    DetailPair(key: "进程号", value: String(prompt.pid), mono: true)
                    DetailPair(key: "判断依据", value: L10n.format("1 分钟内发往网络超过 %{0}；和本机其他程序之间的传输不算", arguments: [UnitFormat.bytes(UInt64(NetworkActivityRecorder.uploadThreshold))]))
                    if prompt.destinations.count > 3 { DetailPair(key: "当时的连接", value: prompt.destinations.joined(separator: "\n"), mono: true) }
                }
                .textSelection(.enabled)
            }
        }
        .padding(18)
        .frame(width: 460, alignment: .leading)
    }
}
