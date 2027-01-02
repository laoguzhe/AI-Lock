import UserNotifications
import AppKit
import ServiceManagement
import SwiftUI

// ============================================================================
//  设置
//  各设置项读写的 key 与阈值校验方式保持不变。
// ============================================================================

struct LumenPreferencesView: View {
    @ObservedObject private var localizationState = LumenLanguageState.shared
    @ObservedObject private var language = LumenLanguageState.shared
    @ObservedObject private var updater = UpdateService.shared
    @AppStorage(LumenPreferencesView.sectionKey) private var storedSection = "通用设置"
    @AppStorage("overview.language") private var selectedEnglish = false
    @AppStorage("overview.followSystemLanguage") private var followSystemLanguage = true
    @AppStorage("appearance.mode") private var appearanceMode = "system"
    @AppStorage("overview.fontScale.v1") private var fontScale = 1.0
    @AppStorage("overview.statusMetrics") private var statusMetricsRaw = ""

    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginMessage: String?

    static let sectionKey = "preferences.selectedSection"

    /// 设置分节直接列在主窗口侧栏里：通用设置在最上面，其余排在 AI 安全模块之后。
    static let leadingGroups: [(String, [String])] = [
        ("常规", ["通用设置"])
    ]
    static let groups: [(String, [String])] = [
        ("快捷工具", ["程序坞锁定", "菜单栏收纳"])
    ]

    /// 旧版本写入的分节名到这里统一归一，避免升级后落到空白页；已删除的分节回落到通用设置。
    private static let legacyNames: [String: String] = [
        "DockLock": "程序坞锁定"
    ]

    static func normalized(_ stored: String) -> String {
        let name = legacyNames[stored] ?? stored
        return (leadingGroups + groups).contains { $0.1.contains(name) } ? name : "通用设置"
    }

    static func symbol(_ section: String) -> String {
        switch section {
        case "程序坞锁定": return "dock.rectangle"
        case "菜单栏收纳": return "menubar.rectangle"
        default: return "gearshape"
        }
    }

    private var selection: String { Self.normalized(storedSection) }

    var body: some View {
        let _ = localizationState.revision
        let _ = language.revision
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                sectionContent
            }
            .padding(.horizontal, Lumen.Metrics.s6)
            .padding(.top, Lumen.Metrics.s5)
            .padding(.bottom, Lumen.Metrics.s8)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollContentBackground(.hidden)
        .background(Lumen.Palette.canvas)
    }

    // ---------------------------------------------------------------- 内容

    @ViewBuilder
    private var sectionContent: some View {
        switch selection {
        case "程序坞锁定": dockLockSection
        case "菜单栏收纳": menuBarSection
        default: generalSection
        }
    }

    private func sectionTitle(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.text(title))
                .font(.system(size: 16.5 * Lumen.scale, weight: .semibold))
            Text(L10n.text(detail))
                .font(Lumen.Typo.caption())
                .foregroundStyle(Lumen.Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, Lumen.Metrics.s3)
    }

    // ---------------------------------------------------------------- 通用设置

    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("通用设置", "外观、语言、快速搜索、开机启动、预警阈值与版本信息。阈值改完要点「保存阈值」，其他改动立即生效。")

            LumenPanel("外观", code: "APPEARANCE") {
                VStack(spacing: 0) {
                    SettingRow("主题", detail: "浅色为默认，深色为完整对等模式") {
                        Picker("", selection: Binding(
                            get: { appearanceMode },
                            set: { value in
                                appearanceMode = value
                                NotificationCenter.default.post(name: .appearanceModeChanged, object: nil)
                            }
                        )) {
                            Text(L10n.text("跟随系统")).tag("system")
                            Text(L10n.text("浅色")).tag("light")
                            Text(L10n.text("深色")).tag("dark")
                        }
                        .labelsHidden()
                        .frame(width: 150)
                    }

                    SettingRow("界面字号", detail: "影响当前窗口及后续打开页面的排版密度") {
                        HStack(spacing: Lumen.Metrics.s2) {
                            Slider(value: $fontScale, in: 0.8...1.4, step: 0.05)
                                .frame(width: 150)
                                .tint(Lumen.Palette.active)
                            MonoText(text: String(format: "%.0f%%", fontScale * 100), size: 12)
                                .frame(width: 46, alignment: .trailing)
                        }
                    }

                    SettingRow("界面语言", detail: "中文为源语言，英文为完整翻译") {
                        Picker("", selection: Binding(
                            get: { followSystemLanguage ? "system" : (selectedEnglish ? "en" : "zh") },
                            set: { value in
                                followSystemLanguage = value == "system"
                                if value != "system" { selectedEnglish = value == "en" }
                                NotificationCenter.default.post(name: L10n.changed, object: nil)
                            }
                        )) {
                            Text(L10n.text("跟随系统")).tag("system")
                            Text(L10n.text("简体中文")).tag("zh")
                            Text("English").tag("en")
                        }
                        .labelsHidden()
                        .frame(width: 150)
                    }
                }
            }

            QuickSearchSettings()
                .padding(.top, Lumen.Metrics.s3)

            LumenPanel("菜单栏指标", code: "STATUS") {
                HStack(spacing: Lumen.Metrics.s5) {
                    statusMetric("cpu", title: "CPU", symbol: "cpu")
                    statusMetric("memory", title: "内存", symbol: "memorychip")
                    statusMetric("disk", title: "硬盘", symbol: "internaldrive")
                    statusMetric("network", title: "网络", symbol: "network")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.top, Lumen.Metrics.s3)

            LumenPanel("开机启动", code: "STARTUP") {
                SettingRow("登录时启动", detail: "在后台运行，不显示窗口") {
                    LumenToggle(isOn: Binding(
                        get: { launchAtLogin },
                        set: { setLaunchAtLogin($0) }
                    ))
                }
            }
            .padding(.top, Lumen.Metrics.s3)

            if let loginMessage {
                NoticeBar(level: .caution, text: loginMessage)
                    .padding(.top, Lumen.Metrics.s2)
            }

            LumenAlertsThresholdsView()
                .padding(.top, Lumen.Metrics.s3)

            HStack(spacing: Lumen.Metrics.s3) {
                Button(L10n.text("查看项目主页")) {
                    if let url = URL(string: "https://github.com/laoguzhe/AI-Lock") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .lumenButton(.secondary, icon: "link")

                Spacer()

                Button {
                    UpdateService.shared.checkForUpdate(showUpToDate: true)
                } label: {
                    HStack(spacing: 5) {
                        if updater.isChecking {
                            ProgressView().controlSize(.small).scaleEffect(0.75)
                            Text(L10n.text("正在检查版本更新…"))
                        } else {
                            Text(L10n.format("版本：%{0} · 检查更新", arguments: [version]))
                                .underline()
                        }
                    }
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.activeInk)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.text("检查更新"))
                .accessibilityHint(L10n.text("检查更新"))
                .disabled(updater.isChecking)
            }
            .padding(.top, Lumen.Metrics.s4)
        }
        .onChange(of: fontScale) { _, value in
            Lumen.scale = CGFloat(value)
            LumenLanguageState.shared.refresh()
        }
        .onAppear {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            Lumen.scale = CGFloat(fontScale)
        }
    }

    private func statusMetric(_ key: String, title: String, symbol: String) -> some View {
        let selected = statusMetricBinding(key).wrappedValue
        return Button {
            statusMetricBinding(key).wrappedValue.toggle()
        } label: {
            VStack(spacing: 5) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: symbol)
                        .font(.system(size: 21))
                        .foregroundStyle(selected ? Lumen.Palette.activeInk : Lumen.Palette.textFaint)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(Lumen.Palette.active)
                            .offset(x: 5, y: -4)
                    }
                }
                .frame(width: 34, height: 30)
                Text(L10n.text(title))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(selected ? Lumen.Palette.text : Lumen.Palette.textFaint)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func statusMetricBinding(_ key: String) -> Binding<Bool> {
        Binding(get: {
            let values = Set(statusMetricsRaw.split(separator: ",").map(String.init))
            return key == "network"
                ? values.contains("network") || values.contains("networkUpload") || values.contains("networkDownload")
                : values.contains(key)
        }, set: { enabled in
            var values = Set(statusMetricsRaw.split(separator: ",").map(String.init))
            if key == "network" {
                values.remove("networkUpload")
                values.remove("networkDownload")
                if enabled { values.insert("network") } else { values.remove("network") }
            } else if enabled {
                values.insert(key)
            } else {
                values.remove(key)
            }
            statusMetricsRaw = values.sorted().joined(separator: ",")
            NotificationCenter.default.post(name: .statusMetricsChanged, object: nil)
        })
    }

    /// 登录项注册可能失败（未签名、被策略阻止），失败时如实回报而不是假装成功。
    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
            loginMessage = nil
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            loginMessage = L10n.format("启动项设置失败：%{0}", arguments: [String(error.localizedDescription)])
        }
    }

    // ---------------------------------------------------------------- 快捷工具

    private var dockLockSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("程序坞锁定", "多显示器时把程序坞固定在选定的屏幕上，避免它跟着指针跑到别的屏幕。")
            LumenDockLockView()
        }
    }

    private var menuBarSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("菜单栏收纳", "把不常用的菜单栏图标折叠到箭头左侧，让菜单栏保持整洁。")
            LumenMenuBarOrganizerView()
        }
    }

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(short) (\(build))"
    }
}

// ============================================================================
// MARK: - 快速搜索（通用设置）
// ============================================================================

private struct QuickSearchSettings: View {
    @StateObject private var recorder = QuickSearchShortcutRecorder()
    @State private var hasAccess = DashboardWindow.hasInputMonitoringAccess

    var body: some View {
        LumenPanel("快速搜索", code: "SEARCH") {
            VStack(alignment: .leading, spacing: 0) {
                searchBar
                SettingRow("全局快捷键", detail: recorder.recording
                           ? (recorder.needsModifier ? "需要同时按住 ⌘、⌥ 或 ⌃，Esc 取消" : "请按下快捷键组合，Esc 取消")
                           : "在任何应用里按下，都会弹出快速搜索") {
                    HStack(spacing: Lumen.Metrics.s2) {
                        Button(L10n.text(recorder.recording ? "正在录制…" : "录制快捷键")) {
                            if recorder.recording { recorder.stop() } else { recorder.start() }
                        }
                        .lumenButton(recorder.recording ? .primary : .secondary, compact: true)
                        if recorder.isCustom {
                            Button(L10n.text("恢复为双击 ⌘")) { recorder.reset() }
                                .lumenButton(.secondary, compact: true)
                        }
                    }
                }
                if !hasAccess {
                    NoticeBar(level: .caution, text: "还没有「输入监控」权限，快捷键在其他应用里不起作用。")
                        .padding(.top, Lumen.Metrics.s3)
                    Button(L10n.text("打开输入监控设置")) { DashboardWindow.openInputMonitoringSettings() }
                        .lumenButton(.primary, icon: "lock.open", compact: true)
                        .padding(.top, Lumen.Metrics.s2)
                }
            }
        }
        .onAppear { hasAccess = DashboardWindow.hasInputMonitoringAccess }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasAccess = DashboardWindow.hasInputMonitoringAccess
        }
        .onDisappear { recorder.stop() }
    }

    /// 外观是搜索条，点一下打开和快捷键相同的全局快速搜索。
    private var searchBar: some View {
        Button {
            recorder.stop()
            DashboardWindow.openLauncher()
        } label: {
            HStack(spacing: Lumen.Metrics.s2) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Lumen.Palette.textFaint)
                Text(L10n.text("搜索应用、文件或快捷操作"))
                    .font(Lumen.Typo.body())
                    .foregroundStyle(Lumen.Palette.textFaint)
                Spacer(minLength: Lumen.Metrics.s2)
                if !recorder.isCustom {
                    Text(L10n.text("连按两次"))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textFaint)
                }
                HStack(spacing: 4) {
                    ForEach(Array(recorder.keys.enumerated()), id: \.offset) { _, key in
                        Text(key)
                            .font(.system(size: 12 * Lumen.scale, weight: .medium))
                            .foregroundStyle(Lumen.Palette.text)
                            .padding(.horizontal, 6)
                            .frame(minWidth: 24, minHeight: 22)
                            .background(Lumen.Palette.raised, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(Lumen.Palette.hairline, lineWidth: 1))
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
            .background(Lumen.Palette.sunken, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Lumen.Palette.hairline, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.text("打开快速搜索"))
    }
}

/// 用本地事件监听录制，⌘ 组合键也能录到，不会先被菜单或窗口拿走。
@MainActor
private final class QuickSearchShortcutRecorder: ObservableObject {
    @Published private(set) var recording = false
    @Published private(set) var needsModifier = false
    @Published private(set) var isCustom = DashboardWindow.hasCustomQuickActionShortcut

    private var monitor: Any?
    private var resignObserver: NSObjectProtocol?

    var keys: [String] { DashboardWindow.quickActionShortcutKeys }

    func start() {
        guard !recording else { return }
        recording = true
        needsModifier = false
        DashboardWindow.isRecordingQuickActionShortcut = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            self.capture(event)
            return nil
        }
        // 切到别的窗口或应用就放弃录制，否则快捷键会一直停用。
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    func stop() {
        guard recording else { return }
        recording = false
        needsModifier = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        monitor = nil
        resignObserver = nil
        // 等这次按键处理完再恢复，避免刚录好的组合立刻触发一次。
        DispatchQueue.main.async { DashboardWindow.isRecordingQuickActionShortcut = false }
    }

    func reset() {
        stop()
        DashboardWindow.resetQuickActionShortcut()
        isCustom = false
    }

    private func capture(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 53, modifiers.isEmpty { return stop() } // Esc
        // 只按 Shift 会和正常打字冲突。
        guard !modifiers.isDisjoint(with: [.command, .option, .control]) else {
            needsModifier = true
            return
        }
        DashboardWindow.saveQuickActionShortcut(keyCode: event.keyCode, modifiers: modifiers)
        isCustom = true
        stop()
    }
}

// ============================================================================
// MARK: - AI 活动设置（AI 活动页「设置」弹窗）
// ============================================================================

struct AIActivitySettingsSheet: View {
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "AI 活动设置", subtitle: "选择 AI 遇到敏感操作时的处理方式") {
                Button(L10n.text("完成"), action: onClose)
                    .lumenButton(.primary)
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView(.vertical, showsIndicators: true) {
                LumenAIAuditSettingsView()
                    .padding(.horizontal, Lumen.Metrics.pageInset)
                    .padding(.bottom, Lumen.Metrics.s5)
            }
            .scrollContentBackground(.hidden)
        }
        .background(Lumen.Palette.canvas)
        .frame(width: 680, height: 600)
    }
}

struct LumenAIAuditSettingsView: View {
    @ObservedObject private var audit = AuditExtensionClient.shared
    @ObservedObject private var hooks = AgentHookManager.shared
    @ObservedObject private var extensions = SystemExtensionController.shared
    @State private var confirmEnforce = false
    @State private var exceptions = ""
    @State private var showAdvanced = false
    @State private var showAllowed = false

    var body: some View {
        VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
            LumenPanel("遇到危险操作时", symbol: "hand.raised") {
                VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
                    Picker(L10n.text("防护方式"), selection: Binding(get: { audit.protection.mode }, set: { mode in
                        if mode == .enforce { confirmEnforce = true; return }
                        var settings = audit.protection
                        settings.mode = mode
                        audit.updateProtection(settings)
                    })) {
                        ForEach([AuditProtectionMode.ask, .enforce, .observe, .off], id: \.self) { Text(L10n.text($0.title)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text(L10n.text(audit.protection.mode.detail))
                        .font(Lumen.Typo.dense()).foregroundStyle(Lumen.Palette.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    if audit.protection.mode == .ask {
                        Text(L10n.text("弹窗通常出现在屏幕右上角。超时后按下面的选项处理。"))
                            .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                        // The label sits above the control: beside it, a longer translation is squeezed to one letter per line.
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.text("没来得及回答时")).font(Lumen.Typo.dense())
                            Picker(L10n.text("没来得及回答时"), selection: Binding(get: { audit.protection.timeoutBlocks }, set: { blocks in
                                var settings = audit.protection
                                settings.timeoutBlocks = blocks
                                audit.updateProtection(settings)
                            })) {
                                Text(L10n.text("放行（AI 能继续工作）")).tag(false)
                                Text(L10n.text("拦截（更安全）")).tag(true)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                        }
                    }
                    Text(L10n.text(audit.protectionStatus)).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                }
            }
            LumenPanel("自动放行", symbol: "checkmark.shield") {
                let rules = audit.alwaysAllowed.filter { $0.holds() }
                if rules.isEmpty {
                    Text(L10n.text("目前没有自动放行的操作。"))
                        .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                } else {
                    DisclosureGroup(L10n.format("查看 %{0} 项自动放行", arguments: [String(rules.count)]), isExpanded: $showAllowed) {
                        VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
                            ForEach(rules) { rule in
                                HStack(spacing: Lumen.Metrics.s3) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(rule.tool + " · " + L10n.text(rule.title)).font(Lumen.Typo.dense())
                                        if !rule.rule.isEmpty {
                                            Text(rule.rule).font(Lumen.Typo.mono(10)).foregroundStyle(Lumen.Palette.textFaint)
                                                .lineLimit(1).truncationMode(.middle)
                                        }
                                        if let until = rule.until {
                                            Text(L10n.format("放行到 %{0}", arguments: [until.formatted(.dateTime.hour().minute().locale(Locale(identifier: L10n.isEnglish ? "en_US" : "zh_CN")))]))
                                                .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                                        }
                                    }
                                    Spacer()
                                    Button(L10n.text(rule.rule.isEmpty ? "恢复提醒" : "恢复询问")) { audit.removeAlwaysAllow(rule) }
                                        .lumenButton(.secondary, compact: true)
                                }
                                .padding(.vertical, 3)
                            }
                        }
                        .padding(.top, Lumen.Metrics.s2)
                    }
                    .font(Lumen.Typo.dense())
                }
            }
            DisclosureGroup(isExpanded: $showAdvanced) {
              VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
            LumenPanel("保护范围", symbol: "slider.horizontal.3") {
                VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
                    Text(L10n.text("只对 AI 以及它启动的命令生效，其他程序不受影响。"))
                        .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
                    ForEach(AuditProtectedCategory.Kind.allCases, id: \.self) { kind in
                        VStack(alignment: .leading, spacing: 5) {
                            MicroText(kind.title)
                            ForEach(AuditProtectedCategory.allCases.filter { $0.kind == kind }) { category in
                                Toggle(L10n.text(category.title), isOn: Binding(get: {
                                    audit.protection.categories.contains(category)
                                }, set: { enabled in
                                    var settings = audit.protection
                                    settings.categories.removeAll { $0 == category }
                                    if enabled { settings.categories.append(category) }
                                    audit.updateProtection(settings)
                                })).toggleStyle(.checkbox)
                                if let note = category.note {
                                    Text(L10n.text(note))
                                        .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .padding(.leading, 20)
                                }
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(L10n.text("例外程序（每行一个绝对路径）")).font(Lumen.Typo.caption())
                        TextEditor(text: $exceptions)
                            .font(Lumen.Typo.mono(10))
                            .frame(height: 56)
                        Button(L10n.text("保存例外")) {
                            var settings = audit.protection
                            settings.exceptions = exceptions.split(whereSeparator: \.isNewline)
                                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                            audit.updateProtection(settings)
                        }.lumenButton(.secondary, compact: true)
                        Text(L10n.text("SSH 密钥只交给系统自带的 ssh、ssh-add、ssh-keygen，密钥代理只交给系统自带的 ssh，AI 发起的 git push 不受影响；ssh 用 -F 改读别的配置文件时，它读取密钥也会被拦下或询问。这里填的程序不受任何保护规则限制。"))
                            .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Button(L10n.text("查询审计扩展")) { extensions.queryAudit() }
                            .lumenButton(.secondary, compact: true).disabled(extensions.busy)
                        Button(L10n.text("安装 / 更新审计扩展")) { extensions.activateAudit() }
                            .lumenButton(.secondary, compact: true).disabled(extensions.busy)
                    }
                }
            }
            LumenPanel("AI 调用记录", symbol: "waveform.path") {
                VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
                    Text(L10n.text("选择要记录调用信息的 AI 工具。接入后需重启对应程序生效。"))
                        .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
                    ForEach(AgentHookProvider.allCases) { provider in
                        let status = hooks.statuses[provider] ?? "未接入"
                        let monitoring = status.contains("仅监视已接入")
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(provider.rawValue).font(Lumen.Typo.dense())
                                Text(L10n.text(status)).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                            }
                            Spacer()
                            Button(L10n.text(monitoring ? "移除" : "接入监视")) {
                                if monitoring { hooks.uninstall(provider) }
                                else { hooks.installMonitor(provider) }
                            }.lumenButton(.secondary, compact: true)
                        }
                    }
                }
            }
              }
              .padding(.top, Lumen.Metrics.s2)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("高级选项")).font(Lumen.Typo.heading()).foregroundStyle(Lumen.Palette.text)
                    Text(L10n.text("保护范围、例外程序和 AI 调用记录")).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                }
            }
            .padding(12)
            .background(Lumen.Palette.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Lumen.Palette.hairline, lineWidth: 1))
        }
        .onAppear { exceptions = audit.protection.exceptions.joined(separator: "\n") }
        .alert(L10n.text("开启自动拦截？"), isPresented: $confirmEnforce) {
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("开启自动拦截")) {
                var settings = audit.protection
                settings.mode = .enforce
                audit.updateProtection(settings)
            }
        } message: {
            Text(L10n.text("AI 以及它启动的命令（ssh、git、docker 等）访问受保护位置时会直接失败，不再询问你。如果某个 AI 工具因此无法正常工作，可以改回「询问我」。"))
        }
    }
}

// ============================================================================
// MARK: - 预警阈值（通用设置里的一段）
// ============================================================================

struct LumenAlertsThresholdsView: View {
    @ObservedObject private var localizationState = LumenLanguageState.shared
    private func refreshNotificationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async { notificationsDenied = settings.authorizationStatus == .denied }
        }
    }

    @State private var notificationsDenied = false
    @AppStorage("alert.aiAudit.enabled") private var auditAlerts = true
    @State private var alerts = AppSettings.shared.alerts
    @State private var cameraMonitoringEnabled = UserDefaults.standard.bool(forKey: "alert.camera.enabled")
    @State private var microphoneMonitoringEnabled = UserDefaults.standard.bool(forKey: "alert.microphone.enabled")
    @State private var message: String?
    @State private var savedAlerts = AppSettings.shared.alerts
    @State private var isSaving = false
    @State private var savedCamera = UserDefaults.standard.bool(forKey: "alert.camera.enabled")
    @State private var savedMicrophone = UserDefaults.standard.bool(forKey: "alert.microphone.enabled")
    private var hasChanges: Bool { alerts != savedAlerts || cameraMonitoringEnabled != savedCamera || microphoneMonitoringEnabled != savedMicrophone }

    var body: some View {
        let _ = localizationState.revision
        VStack(alignment: .leading, spacing: 0) {
            LumenPanel("预警阈值", code: "ALERT") {
                VStack(spacing: 0) {
                    SettingRow("AI 风险提醒", detail: "AI 的危险操作被发现或拦截、AI 退出后留下程序、AI 启动的程序长时间占满处理器时，发系统通知。开关即时生效。") {
                        LumenToggle(isOn: $auditAlerts)
                    }
                    .onChange(of: auditAlerts) { _, enabled in
                        if enabled { NotificationManager.shared.requestAuthorization { notificationsDenied = $0 == .denied } }
                    }
                    .onAppear { refreshNotificationStatus() }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        refreshNotificationStatus()
                    }
                    if auditAlerts && notificationsDenied {
                        NoticeBar(level: .caution, text: "通知未授权：请在系统设置 › 通知 中允许 AI Lock 发送通知。")
                    }
                    SettingRow("摄像头使用提醒", detail: "需要启用后，才会在 macOS 报告摄像头正在使用时提醒") {
                        LumenToggle(isOn: Binding(
                            get: { cameraMonitoringEnabled },
                            set: { cameraMonitoringEnabled = $0 }
                        ))
                    }
                    SettingRow("麦克风使用提醒", detail: "需要启用后，才会在 macOS 报告麦克风正在使用时提醒") {
                        LumenToggle(isOn: Binding(
                            get: { microphoneMonitoringEnabled },
                            set: { microphoneMonitoringEnabled = $0 }
                        ))
                    }
                    row("处理器占用", $alerts.cpu, unit: "%", range: 1...100)
                    row("内存占用", $alerts.memory, unit: "%", range: 1...100)
                    row("磁盘剩余空间", $alerts.diskFreePercent, unit: "%", range: 1...100)
                    row("网络速率", $alerts.networkMB, unit: "MB/s", range: 0.1...1_000)
                    row("电池电量", $alerts.batteryPercent, unit: "%", range: 1...100)
                    SettingRow("温度预警", detail: "达到所选温度状态时提醒") {
                        Picker(L10n.text("温度预警"), selection: $alerts.thermalLevel) {
                            Text(L10n.text("高温")).tag(2.0)
                            Text(L10n.text("严重过热")).tag(3.0)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 270)
                    }
                }
            }

            HStack(spacing: Lumen.Metrics.s3) {
                Button(L10n.text("保存阈值")) {
                    guard hasChanges, !isSaving else { return }
                    isSaving = true
                    let snapshot = alerts
                    let camera = cameraMonitoringEnabled
                    let microphone = microphoneMonitoringEnabled
                    Task { @MainActor in
                        await Task.yield()
                        let ok = AppSettings.shared.saveAlerts(snapshot)
                        if ok {
                            savedAlerts = snapshot; savedCamera = camera; savedMicrophone = microphone
                            UserDefaults.standard.set(camera, forKey: "alert.camera.enabled")
                            UserDefaults.standard.set(microphone, forKey: "alert.microphone.enabled")
                            NotificationCenter.default.post(name: .mediaMonitoringSettingsChanged, object: nil)
                        }
                        message = ok ? "阈值已保存，下次采样生效。" : "设置由更高版本写入，当前版本不会覆盖。"
                        isSaving = false
                    }
                }
                .lumenButton(hasChanges && !isSaving ? .primary : .secondary)
                .disabled(!hasChanges || isSaving)

                Button(L10n.text("测试提醒")) {
                    NotificationCenter.default.post(name: .resourceAlertPreview, object: nil)
                }
                .lumenButton(.secondary, icon: "bell")
            }
            .padding(.top, Lumen.Metrics.s3)

            if let message {
                NoticeBar(level: message.contains("更高版本") ? .caution : .info, text: message)
                    .padding(.top, Lumen.Metrics.s2)
            }

            NoticeBar(level: .info,
                      text: "电池仅在使用电池供电时参与判断。摄像头与麦克风监视默认关闭。")
                .padding(.top, Lumen.Metrics.s3)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onAppear {
            alerts = AppSettings.shared.alerts; savedAlerts = alerts
            cameraMonitoringEnabled = UserDefaults.standard.bool(forKey: "alert.camera.enabled"); savedCamera = cameraMonitoringEnabled
            microphoneMonitoringEnabled = UserDefaults.standard.bool(forKey: "alert.microphone.enabled"); savedMicrophone = microphoneMonitoringEnabled
        }
    }

    private func row(_ title: String, _ value: Binding<Double>, unit: String, range: ClosedRange<Double>) -> some View {
        SettingRow(title) {
            HStack(spacing: Lumen.Metrics.s2) {
                Slider(value: value, in: range)
                    .frame(width: 150)
                    .tint(Lumen.Palette.active)
                NumberField(value: value, width: 58, unit: unit)
            }
        }
    }
}
