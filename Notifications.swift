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
            case "denied": headline = "已拦截 AI 危险操作"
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
        subscription = AuditExtensionClient.shared.$prompts.receive(on: RunLoop.main).sink { [weak self] prompts in self?.show(prompts) }
    }

    private func show(_ prompts: [AuditPrompt]) {
        guard let prompt = prompts.first else { panel?.orderOut(nil); shownID = nil; return }
        let panel = self.panel ?? Self.makePanel()
        self.panel = panel
        // The request on screen keeps its view, so a newly queued one does not reset the checkbox or the details.
        let view = AnyView(AuditPromptView(prompt: prompt, queued: prompts.count - 1, onResize: { [weak self] in self?.fit() }).id(prompt.id))
        let replacing = shownID != nil
        if let host, shownID == prompt.id {
            host.rootView = view
        } else {
            let host = NSHostingView(rootView: view)
            self.host = host
            panel.contentView = host
        }
        shownID = prompt.id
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

private struct AuditPromptView: View {
    let prompt: AuditPrompt
    let queued: Int
    let onResize: () -> Void
    @State private var remember = true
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
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(L10n.text("本次运行中不再询问同类操作"), isOn: $remember)
                .toggleStyle(.checkbox).font(Lumen.Typo.dense())
            HStack(spacing: 8) {
                Button(L10n.text("总是允许")) { AuditExtensionClient.shared.alwaysAllow(prompt) }
                    .lumenButton(.plain)
                    .help(L10n.text("以后这个 AI 的同类操作都直接放行，不再提示。可在设置 › AI 活动中撤销。"))
                Spacer()
                Button(L10n.text("放行")) { AuditExtensionClient.shared.answer(prompt, allow: true, remember: remember) }
                    .lumenButton(.secondary)
                Button(L10n.text("拦截（推荐）")) { AuditExtensionClient.shared.answer(prompt, allow: false, remember: remember) }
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
                    DetailPair(key: "位置", value: prompt.path, mono: true)
                    if let destination = prompt.destination { DetailPair(key: "目标路径", value: destination, mono: true) }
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
