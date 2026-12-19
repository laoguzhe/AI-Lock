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

    func start() {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().getNotificationSettings { settings in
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

    // Called on the main queue only for newly delivered, deduplicated events.
    func reportAudit(_ records: [FileAuditRecord]) {
        guard auditEnabled else { return }
        let now = Date()
        lastAuditAlert = lastAuditAlert.filter { now.timeIntervalSince($0.value) < 30 }
        for record in records where record.isAI {
            let reason: String
            switch record.decision {
            case "denied": reason = "已拦截"
            case "would-deny": reason = "模拟拦截"
            case "timeout-allowed": reason = "询问超时，已放行"
            case "user-allowed", "user-denied": continue
            default:
                guard record.sensitiveReason != nil else { continue }
                reason = "AI 敏感访问"
            }
            let key = record.application + "|" + reason
            guard lastAuditAlert[key] == nil else { continue }
            lastAuditAlert[key] = now
            let content = UNMutableNotificationContent()
            content.title = L10n.text("AI 文件风险提醒")
            content.body = [record.application, L10n.text(reason), L10n.text(record.sensitiveReason ?? record.kind)].joined(separator: " · ")
            content.sound = .default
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
}

/// Floating panel for "ask" mode, one request at a time. A notification banner can be hidden by Focus modes and
/// cannot carry the countdown, so the panel floats above other windows on every Space without taking focus from the
/// app the user is typing in. It has no keyboard shortcuts for the same reason: a keystroke meant for another
/// window must never answer a prompt. When nobody answers, the extension allows the request at the deadline.
final class AuditPromptPanelController {
    static let shared = AuditPromptPanelController()
    private var panel: NSPanel?
    private var subscription: AnyCancellable?

    func start() {
        guard subscription == nil else { return }
        subscription = AuditExtensionClient.shared.$prompts.receive(on: RunLoop.main).sink { [weak self] prompts in self?.show(prompts) }
    }

    private func show(_ prompts: [AuditPrompt]) {
        guard let prompt = prompts.first else { panel?.orderOut(nil); return }
        let panel = self.panel ?? Self.makePanel()
        self.panel = panel
        let host = NSHostingView(rootView: AuditPromptView(prompt: prompt, queued: prompts.count - 1))
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.maxX - panel.frame.width - 16, y: screen.maxY - 16))
        }
        panel.orderFrontRegardless()
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 200), styleMask: [.titled, .nonactivatingPanel, .utilityWindow], backing: .buffered, defer: true)
        panel.title = L10n.text("AI Lock 询问")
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
    @State private var remember = false
    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.format("%{0} 请求%{1}", arguments: [prompt.application, L10n.text(prompt.action)]))
                .font(Lumen.Typo.title()).foregroundStyle(Lumen.Palette.text)
            VStack(alignment: .leading, spacing: 3) {
                Text(prompt.path).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                if let destination = prompt.destination {
                    Text("→ " + destination).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                }
            }
            .foregroundStyle(Lumen.Palette.text)
            .fixedSize(horizontal: false, vertical: true)
            Text(L10n.format("命中规则：%{0}", arguments: [prompt.rule]))
                .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
            if !prompt.lineage.isEmpty {
                Text(L10n.format("进程链：%{0}", arguments: [prompt.lineage.joined(separator: " → ")]))
                    .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(L10n.text("本会话记住此选择（同一 AI 进程、同一规则）"), isOn: $remember)
                .toggleStyle(.checkbox).font(Lumen.Typo.dense())
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.format("%{0} 秒后自动放行并记录", arguments: [String(max(0, Int(prompt.respondBy.timeIntervalSince(now).rounded(.up))))]))
                    if queued > 0 { Text(L10n.format("另有 %{0} 个请求等待", arguments: [String(queued)])) }
                }
                .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                Spacer()
                Button(L10n.text("拒绝")) { AuditExtensionClient.shared.answer(prompt, allow: false, remember: remember) }
                    .lumenButton(.danger, compact: true)
                Button(L10n.text("允许")) { AuditExtensionClient.shared.answer(prompt, allow: true, remember: remember) }
                    .lumenButton(.secondary, compact: true)
            }
        }
        .padding(16)
        .frame(width: 440, alignment: .leading)
        .onReceive(tick) { now = $0 }
    }
}
