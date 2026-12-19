import AppKit
import Darwin
import SwiftUI

// ============================================================================
//  安全活动（应用、网络与 Endpoint Security 文件审计）
//  筛选语义、导出字段、核实标记、免责说明全部保持原样；
//  布局改为「概览 → 筛选 → 表格 → 详情」的单一纵向流。
// ============================================================================

struct LumenFileActivityView: View {
    private enum Section: String, CaseIterable, Identifiable {
        case overview = "概览", ai = "AI 调用", system = "安全时间线", apps = "应用与网络", files = "文件记录"
        var id: String { rawValue }
    }
    @ObservedObject private var localizationState = LumenLanguageState.shared
    @ObservedObject private var audit = AuditExtensionClient.shared
    @ObservedObject private var extensions = SystemExtensionController.shared
    @ObservedObject private var aiUsage = AIUsageTracker.shared
    @ObservedObject private var agentEvents = AgentHookStore.shared
    @ObservedObject private var timeline = SecurityTimeline.shared
    @ObservedObject private var telemetry = ProcessTelemetryClient.shared
    @StateObject private var activity = SecurityActivityMonitor()
    @State private var securityFilter = "全部"
    @State private var section: Section = .overview
    private static let securityFilters: [(title: String, kinds: Set<String>)] = [
        ("全部", []),
        ("登录与会话", ["login", "session", "authentication", "ssh", "screenshare"]),
        ("提权与账户", ["privilege", "account", "authorization"]),
        ("持久化与配置", ["launch-item", "launch-item-removed", "profile", "kextload", "tcc", "gatekeeper"]),
        ("卷与恶意软件", ["mount", "unmount", "malware"])
    ]

    @State private var scope = "全部程序"
    @State private var operation = "全部操作"
    @State private var sensitiveOnly = false
    @State private var application = "全部应用"
    @State private var period = "最近 24 小时"
    @State private var unreviewedOnly = false
    @State private var confirmClear = false
    @State private var selected: UUID?
    @State private var paused = false
    @State private var frozen: [FileAuditRecord] = []
    @State private var exportError = ""
    @State private var showingNotes = false
    @State private var exceptionsDraft = ""
    @State private var confirmEnforce = false
    private static let visibleRowLimit = 200

    private static let operations = ["全部操作", "打开 / 可能读取", "创建", "修改", "删除", "移动", "复制 / 克隆 / 链接", "进程行为", "拦截 / 演练"]
    private func filteredRecords() -> [FileAuditRecord] {
        let cutoff = period == "全部历史" ? Date.distantPast : Date().addingTimeInterval(period == "最近 1 小时" ? -3600 : -86400)
        let reviewed = audit.reviewed
        return (paused ? frozen : audit.events).filter {
            (scope != "AI 工具（推测）" || $0.isAI)
                && (!sensitiveOnly || $0.sensitiveReason != nil)
                && (application == "全部应用" || $0.executable == application)
                && $0.date >= cutoff
                && (!unreviewedOnly || !reviewed.contains($0.id))
                && (operation == "全部操作"
                    || (operation == "打开 / 可能读取" && $0.kind == "open")
                    || (operation == "修改" && ($0.operation == "修改后关闭" || $0.kind == "write" || $0.kind == "truncate"))
                    || (operation == "创建" && $0.kind == "create")
                    || (operation == "删除" && $0.kind == "unlink")
                    || (operation == "移动" && $0.kind == "rename")
                    || (operation == "复制 / 克隆 / 链接" && ["clone", "copyfile", "link", "exchangedata"].contains($0.kind))
                    || (operation == "进程行为" && $0.isBehavior)
                    || (operation == "拦截 / 演练" && $0.kind == "auth"))
        }
    }

    var body: some View {
        let _ = localizationState.revision
        // Filter once per render; the page redraws on every extension delivery.
        let records = (section == .ai || section == .files) ? filteredRecords() : []
        let selectedRecord = records.first { $0.id == selected } ?? timeline.events.first { $0.id == selected }
        ModulePage(
            module: .files,
            subtitle: subtitle,
            trailing: { headerActions(records) },
            footer: { footer(records, selectedRecord: selectedRecord) },
            content: { content(records, selectedRecord: selectedRecord) }
        )
        .alert(L10n.text("清空本地安全活动历史？"), isPresented: $confirmClear) {
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("清空历史"), role: .destructive) {
                audit.clearHistory()
                activity.clearHistory()
                agentEvents.clearHistory()
                timeline.clear()
                frozen = []
                selected = nil
            }
        } message: {
            Text(L10n.text("删除本地事件和核实标记。采集会继续，已导出的文件不会删除。"))
        }
        .alert(L10n.text("开启拦截？"), isPresented: $confirmEnforce) {
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("开启拦截")) {
                var settings = audit.protection
                settings.mode = .enforce
                audit.updateProtection(settings)
            }
        } message: {
            Text(L10n.text("AI 进程树中的程序（包括它启动的 ssh、git、docker 等命令）访问所选位置时会收到“不允许操作”错误。建议先用演练模式确认影响。"))
        }
        .onAppear { exceptionsDraft = audit.protection.exceptions.joined(separator: "\n") }
        .onAppear { if !audit.active && !audit.busy { audit.start(root: URL(fileURLWithPath: "/")) } }
        .onAppear { ModuleBadgeCenter.shared.report(.files, audit.events.count) }
        .onAppear { if section == .apps { activity.start() }; telemetry.acquire("security") }
        .onDisappear { activity.stop(); telemetry.release("security") }
        .onChange(of: section) { _, next in
            if next == .apps { activity.start() } else { activity.stop() }
        }
        .moduleActivity(module: .files,
                        onResume: { ModuleBadgeCenter.shared.report(.files, audit.events.count); activity.start(); telemetry.acquire("security") },
                        onSuspend: { activity.stop(); telemetry.release("security") })
    }

    private var subtitle: String {
        UnitFormat.joined([audit.status, audit.historyStatus])
    }

    private var overviewRiskEvents: some View {
        LumenPanel("需要留意", code: "RECENT RISKS") {
            let events = audit.events.filter { $0.sensitiveReason != nil }.prefix(5)
            if events.isEmpty {
                Text(L10n.text("目前没有待关注的风险事件。"))
                    .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(events) { event in
                        Button { selected = event.id } label: {
                            HStack(spacing: 8) {
                                Image(systemName: event.isAI ? "sparkles" : "exclamationmark.triangle")
                                    .foregroundStyle(Lumen.Palette.cautionInk)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(event.application) · \(L10n.text(event.operation))")
                                        .font(Lumen.Typo.dense()).foregroundStyle(Lumen.Palette.text)
                                    Text(event.sensitiveReason.map(L10n.text) ?? event.path)
                                        .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Text(event.date.formatted(date: .omitted, time: .shortened))
                                    .font(Lumen.Typo.mono(10)).foregroundStyle(Lumen.Palette.textFaint)
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func headerActions(_ records: [FileAuditRecord]) -> some View {
        Menu {
            Button(L10n.text(paused ? "继续显示" : "暂停显示")) {
                if !paused { frozen = audit.events }
                paused.toggle()
            }
            Button(L10n.text("导出 JSON…")) { exportRecords(records) }.disabled(records.isEmpty && activity.events.isEmpty && agentEvents.events.isEmpty && timeline.events.isEmpty)
            Button(L10n.text("清空历史…")) { confirmClear = true }.disabled(audit.events.isEmpty && activity.events.isEmpty && agentEvents.events.isEmpty && timeline.events.isEmpty)
            Divider()
            Button(L10n.text("查询审计扩展")) { extensions.queryAudit() }.disabled(extensions.busy)
            Button(L10n.text("安装 / 更新审计扩展")) { extensions.activateAudit() }.disabled(extensions.busy)
            Button(L10n.text("打开完全磁盘访问设置")) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(url)
                }
            }
        } label: {
            Text(L10n.text("更多操作"))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .buttonStyle(LumenButtonStyle(kind: .secondary))
    }

    // ---------------------------------------------------------------- 内容

    private func content(_ records: [FileAuditRecord], selectedRecord: FileAuditRecord?) -> some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
                // Shown first: the install action lives in the header menu, so its result must be visible without scrolling.
                if extensions.status != "尚未查询系统扩展" {
                    NoticeBar(level: extensions.status.contains("失败") || extensions.status.contains("请先") ? .caution : .info,
                              text: extensions.status, symbol: "puzzlepiece.extension")
                }
                Picker(L10n.text("AI 活动分区"), selection: $section) {
                    ForEach(Section.allCases) { item in Text(L10n.text(item.rawValue)).tag(item) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .id(localizationState.revision)

                switch section {
                case .overview:
                    scopeSummary(records)
                    if !audit.active { inactiveNotice }
                    if !audit.gaps.isEmpty { gapsNotice }
                    if audit.filtered > 0 {
                        NoticeBar(level: .info, text: L10n.format("全机审计只保留敏感路径访问和 AI 进程树的文件活动；扩展已过滤 %{0} 条其他事件，这不是丢失。", arguments: [String(audit.filtered)]))
                    }
                    overviewRiskEvents
                    if let record = audit.events.first(where: { $0.id == selected }) { detailPanel(record) }
                case .ai:
                    aiBehaviorPanel
                    filterPanel
                    eventTable(records.filter(\.isAI))
                    if let record = selectedRecord { detailPanel(record) }
                case .system:
                    securityPanel
                    if let record = timeline.events.first(where: { $0.id == selected }) { detailPanel(record) }
                case .apps:
                    activityPanel
                case .files:
                    filterPanel
                    eventTable(records)
                    if let record = selectedRecord { detailPanel(record) }
                }
                if !exportError.isEmpty {
                    NoticeBar(level: .danger, text: exportError)
                }
            }
            .padding(.horizontal, Lumen.Metrics.pageInset)
            .padding(.bottom, Lumen.Metrics.s5)
        }
        .scrollContentBackground(.hidden)
        .background(Lumen.Palette.canvas)
    }

    private var aiBehaviorPanel: some View {
        LumenPanel("AI 调用记录", code: "AI ACTIVITY") {
            VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
                Text(L10n.text("通过本机 Agent 工具钩子记录调用时间、工具、命令和目标路径。风险提示只供人工核对，监视模式不会阻止操作；提示词和模型回复正文不会保存。"))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)

                if agentEvents.events.isEmpty {
                    Text(L10n.text("尚无 AI 工具调用记录。可在设置 › AI 活动中选择要监视的工具。"))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textFaint)
                        .padding(.vertical, 5)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(agentEvents.events.prefix(12)) { event in
                            HStack(alignment: .top, spacing: 9) {
                                Image(systemName: event.reason.isEmpty ? "checkmark.circle" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(event.reason.isEmpty ? Lumen.Palette.activeInk : Lumen.Palette.cautionInk)
                                    .frame(width: 15)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(event.provider).font(.system(size: 11, weight: .semibold))
                                        Text("· \(event.tool) · \(event.outcome)")
                                            .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
                                        Spacer()
                                        Text(event.date.formatted(date: .omitted, time: .shortened))
                                            .font(Lumen.Typo.mono(10)).foregroundStyle(Lumen.Palette.textFaint)
                                    }
                                    if !event.reason.isEmpty {
                                        Text(L10n.text(event.reason)).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.cautionInk)
                                    }
                                    let target = !event.path.isEmpty ? event.path : event.command
                                    if !target.isEmpty {
                                        Text(target).font(Lumen.Typo.mono(10)).foregroundStyle(Lumen.Palette.textMuted)
                                            .lineLimit(2).textSelection(.enabled)
                                    }
                                    if !event.workingDirectory.isEmpty {
                                        Text(L10n.format("工作目录：%{0}", arguments: [event.workingDirectory])).font(Lumen.Typo.mono(9)).foregroundStyle(Lumen.Palette.textFaint)
                                            .lineLimit(1).textSelection(.enabled)
                                    }
                                }
                            }
                            .padding(.vertical, 6)
                            if event.id != agentEvents.events.prefix(12).last?.id {
                                Divider().overlay(Lumen.Palette.hairlineSoft)
                            }
                        }
                    }
                }
                NoticeBar(level: .info, text: "风险标签是基于命令片段、工具名称或敏感路径的启发式提示。工具钩子记录的是 Agent 发起的调用，不保证操作已经成功，也不涵盖未接入的程序；需和下方系统文件审计、进程网络活动交叉核实。")
            }
        }
    }

    // ---------------------------------------------------------------- 安全事件

    private var securityEvents: [FileAuditRecord] {
        let kinds = Self.securityFilters.first { $0.title == securityFilter }?.kinds ?? []
        return kinds.isEmpty ? timeline.events : timeline.events.filter { kinds.contains($0.kind) }
    }

    /// System-wide timeline from the extension: not limited to AI trees, delivered while this page or the file audit is active.
    private var securityPanel: some View {
        LumenPanel("安全事件", code: "SECURITY TIMELINE") {
            VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
                HStack(spacing: Lumen.Metrics.s2) {
                    Image(systemName: telemetry.connected || audit.active ? "dot.radiowaves.left.and.right" : "pause.circle")
                        .foregroundStyle(telemetry.connected || audit.active ? Lumen.Palette.activeInk : Lumen.Palette.cautionInk)
                    Text(L10n.text(telemetry.connected || audit.active ? "审计扩展正在报告全机安全事件" : telemetry.status))
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    Picker("", selection: $securityFilter) {
                        ForEach(Self.securityFilters, id: \.title) { Text(L10n.text($0.title)).tag($0.title) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize().id(localizationState.revision)
                    Text(L10n.format("%{0} 条", arguments: [String(securityEvents.count)]))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textMuted)
                }
                if securityEvents.isEmpty {
                    Text(L10n.text(telemetry.connected || audit.active ? "尚未观察到安全事件。登录、锁屏、sudo、屏幕共享、启动项注册、描述文件和隐私权限变更会出现在这里。" : "安装并批准审计扩展后，这里会显示登录与会话、提权、启动项注册、描述文件、内核扩展、隐私权限变更和 XProtect 事件；不限于 AI 进程。"))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 5)
                } else {
                    ForEach(securityEvents.prefix(12)) { event in
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: Self.securitySymbol(event.kind))
                                .foregroundStyle(event.sensitiveReason == nil ? Lumen.Palette.textFaint : Lumen.Palette.cautionInk)
                                .frame(width: 15)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(L10n.text(event.operation)).font(.system(size: 11, weight: .semibold))
                                    if let detail = event.detail {
                                        Text(detail).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted).lineLimit(1)
                                    }
                                    if let label = event.aiLabel { Pill(label, tone: .caution) }
                                    Spacer()
                                    Text(event.date.formatted(date: .omitted, time: .shortened))
                                        .font(Lumen.Typo.mono(10)).foregroundStyle(Lumen.Palette.textFaint)
                                }
                                HStack(spacing: 6) {
                                    Text("\(event.application) · PID \(event.pid)").font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                                    Text(event.path).font(Lumen.Typo.mono(10)).foregroundStyle(Lumen.Palette.textMuted)
                                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                }
                            }
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                        .onTapGesture { selected = event.id }
                        if event.id != securityEvents.prefix(12).last?.id {
                            Divider().overlay(Lumen.Palette.hairlineSoft)
                        }
                    }
                    if securityEvents.count > 12 {
                        Text(L10n.format("另有 %{0} 条，可导出 JSON 查看。", arguments: [String(securityEvents.count - 12)]))
                            .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                    }
                }
                NoticeBar(level: .info, text: "安全事件来自 Endpoint Security 对全机的系统级通知，不限于 AI 进程；AI 进程树发起的会带 AI 标签。Gatekeeper 覆盖需要 macOS 15，隐私权限变更需要 macOS 15.4。事件只含元数据，历史保留 7 天。")
            }
        }
    }

    private static func securitySymbol(_ kind: String) -> String {
        switch kind {
        case "login", "session", "authentication": return "person.badge.key"
        case "ssh", "screenshare": return "antenna.radiowaves.left.and.right"
        case "privilege": return "lock.open"
        case "authorization": return "lock.shield"
        case "account": return "person.2"
        case "launch-item", "launch-item-removed": return "bolt.badge.clock"
        case "profile": return "doc.badge.gearshape"
        case "kextload": return "cpu"
        case "tcc": return "hand.raised"
        case "gatekeeper": return "shield.slash"
        case "malware": return "ladybug"
        case "mount", "unmount": return "externaldrive"
        default: return "circle"
        }
    }

    private var activityPanel: some View {
        LumenPanel("应用与网络活动", code: "LIVE ACTIVITY") {
            VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
                HStack(spacing: Lumen.Metrics.s2) {
                    Image(systemName: activity.isMonitoring ? "dot.radiowaves.left.and.right" : "pause.circle")
                        .foregroundStyle(activity.isMonitoring ? Lumen.Palette.activeInk : Lumen.Palette.cautionInk)
                    Text(L10n.text(activity.isMonitoring ? "正在观察应用启动与网络连接" : "监测已暂停"))
                        .font(.system(size: 11, weight: .semibold))
                    Spacer()
                    Text(L10n.format("%{0} 条活动", arguments: [String(activity.events.count)]))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textMuted)
                }

                if activity.events.isEmpty {
                    Text(L10n.text("打开应用或建立网络连接后，活动会显示在这里。"))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textMuted)
                        .padding(.vertical, 8)
                } else {
                    ForEach(activity.events.prefix(12)) { event in
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: event.isWarning ? "exclamationmark.triangle.fill" : event.symbol)
                                .foregroundStyle(event.isWarning ? Lumen.Palette.cautionInk : Lumen.Palette.textFaint)
                                .frame(width: 15)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(L10n.text(event.title)).font(.system(size: 11, weight: .semibold))
                                    Text("· \(event.process) · PID \(event.pid)")
                                        .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
                                    Spacer()
                                    Text(event.date.formatted(date: .omitted, time: .shortened))
                                        .font(Lumen.Typo.mono(10)).foregroundStyle(Lumen.Palette.textFaint)
                                }
                                Text(event.detail).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
                                    .lineLimit(2).textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, 5)
                        if event.id != activity.events.prefix(12).last?.id {
                            Divider().overlay(Lumen.Palette.hairlineSoft)
                        }
                    }
                }
                NoticeBar(level: .info, text: "此处显示当前模块开启期间观察到的应用启动和进程网络连接。新连接不等于恶意行为；风险标签仅按程序所在路径作启发式提示。网络数据是连接概况，不包含数据包内容。")
            }
        }
    }

    // ---------------------------------------------------------------- 概览

    private func scopeSummary(_ records: [FileAuditRecord]) -> some View {
        HStack(spacing: Lumen.Metrics.s3) {
            tile("采集状态", audit.active ? "进行中" : "未采集",
                 tone: audit.active ? Lumen.Palette.activeInk : Lumen.Palette.cautionInk,
                 symbol: audit.active ? "record.circle" : "pause.circle")
            tile("事件总数", "\(audit.events.count)", symbol: "doc.text")
            tile("AI 敏感访问", "\(audit.summary.aiSensitive)", tone: audit.summary.aiSensitive > 0 ? Lumen.Palette.cautionInk : Lumen.Palette.text,
                 symbol: "exclamationmark.triangle")
            tile("待核实风险操作", "\(audit.summary.unreviewed)", tone: audit.summary.unreviewed > 0 ? Lumen.Palette.cautionInk : Lumen.Palette.text,
                 symbol: "checkmark.circle")
            tile("当前显示", "\(records.count) / \(audit.events.count)", symbol: "line.3.horizontal.decrease")
        }
    }

    private func tile(_ label: String, _ value: String, tone: Color = Lumen.Palette.text, symbol: String = "") -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                if !symbol.isEmpty {
                    Image(systemName: symbol)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Lumen.Palette.textFaint)
                }
                MicroText(label)
            }
            MonoText(text: value, size: 15, weight: .light, color: tone)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .lumenPanel()
    }

    private var inactiveNotice: some View {
        NoticeBar(level: .caution,
                  text: "文件审计需要安装审计扩展、在系统设置中批准，并为扩展开启完全磁盘访问。当前未采集文件事件；下方历史记录不代表正在监测。")
    }

    private var gapsNotice: some View {
        NoticeBar(level: .caution, text: audit.gaps.map { L10n.text($0) }.joined(separator: " · "))
    }

    // ---------------------------------------------------------------- 保护

    private var protectionPanel: some View {
        LumenPanel("敏感目录保护", code: "PROTECTION") {
            VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
                Text(L10n.text("对归属到 AI 进程树的程序，按策略拒绝其打开、复制、移动、链接或改写所选凭据位置，连接密钥代理或容器 socket，以及执行所选受限命令；其他程序不受影响。仅在 AI Lock 运行且文件审计开启时生效。"))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Lumen.Metrics.s3) {
                    MicroText("模式")
                    Picker("", selection: Binding(get: { audit.protection.mode }, set: { mode in
                        if mode == .enforce { confirmEnforce = true; return }
                        var settings = audit.protection
                        settings.mode = mode
                        audit.updateProtection(settings)
                    })) {
                        ForEach(AuditProtectionMode.allCases, id: \.self) { Text(L10n.text($0.title)).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 320)
                    .id(localizationState.revision)
                    Spacer(minLength: 0)
                }
                ForEach(AuditProtectedCategory.Kind.allCases, id: \.self) { kind in
                    VStack(alignment: .leading, spacing: 5) {
                        MicroText(kind.title)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 2), alignment: .leading, spacing: 6) {
                            ForEach(AuditProtectedCategory.allCases.filter { $0.kind == kind }) { category in
                                VStack(alignment: .leading, spacing: 2) {
                                    Toggle(L10n.text(category.title), isOn: Binding(get: { audit.protection.categories.contains(category) }, set: { enabled in
                                        var settings = audit.protection
                                        settings.categories.removeAll { $0 == category }
                                        if enabled { settings.categories.append(category) }
                                        audit.updateProtection(settings)
                                    }))
                                    .toggleStyle(.checkbox)
                                    .font(Lumen.Typo.dense())
                                    if let note = category.note {
                                        Text(L10n.text(note))
                                            .font(Lumen.Typo.caption())
                                            .foregroundStyle(Lumen.Palette.textFaint)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .padding(.leading, 20)
                                    }
                                }
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 5) {
                    MicroText("例外程序（每行一个绝对路径）")
                    TextEditor(text: $exceptionsDraft)
                        .font(Lumen.Typo.mono(10))
                        .scrollContentBackground(.hidden)
                        .frame(height: 48)
                        .padding(4)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Lumen.Palette.hairlineSoft))
                    HStack(alignment: .top, spacing: Lumen.Metrics.s3) {
                        Button(L10n.text("保存例外")) {
                            var settings = audit.protection
                            settings.exceptions = exceptionsDraft.split(whereSeparator: \.isNewline)
                                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                            audit.updateProtection(settings)
                        }
                        .lumenButton(.secondary, compact: true)
                        Text(L10n.text("默认例外 /usr/bin/ssh：SSH 认证需要读取密钥目录，移除后 AI 发起的 git push 等 SSH 操作会失败。"))
                            .font(Lumen.Typo.caption())
                            .foregroundStyle(Lumen.Palette.textFaint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text(L10n.text(audit.protectionStatus))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(audit.protection.mode == .off ? Lumen.Palette.textMuted : Lumen.Palette.text)
                NoticeBar(level: .caution, text: "拦截会让 AI 调用的命令在访问所选位置、连接所选 socket 或执行所选命令时失败，建议先用演练模式观察。通过其他应用间接打开文件（例如让访达或文本编辑打开）不在归属范围内；拒绝也不能撤销此前已经发生的读取。")
            }
        }
    }

    // ---------------------------------------------------------------- 筛选

    private var filterPanel: some View {
        LumenPanel("筛选", code: "FILTER") {
            VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: 4), alignment: .leading, spacing: 10) {
                    filterField("程序") {
                        Picker("", selection: $scope) {
                            Text(L10n.text("全部程序")).tag("全部程序")
                            Text(L10n.text("AI 工具（推测）")).tag("AI 工具（推测）")
                        }.id(localizationState.revision)
                    }
                    filterField("应用") {
                        Picker("", selection: $application) {
                            Text(L10n.text("全部应用")).tag("全部应用")
                            ForEach(audit.summary.executables, id: \.self) { path in
                                Text(URL(fileURLWithPath: path).lastPathComponent).tag(path)
                            }
                        }.id(localizationState.revision)
                    }
                    filterField("操作") {
                        Picker("", selection: $operation) {
                            ForEach(Self.operations, id: \.self) {
                                Text(L10n.text($0)).tag($0)
                            }
                        }.id(localizationState.revision)
                    }
                    filterField("时间") {
                        Picker("", selection: $period) {
                            ForEach(["最近 1 小时", "最近 24 小时", "全部历史"], id: \.self) {
                                Text(L10n.text($0)).tag($0)
                            }
                        }.id(localizationState.revision)
                    }
                }

                HStack(spacing: Lumen.Metrics.s5) {
                    Toggle(L10n.text("仅敏感路径"), isOn: $sensitiveOnly)
                        .toggleStyle(.checkbox)
                        .font(Lumen.Typo.dense())
                    Toggle(L10n.text("仅待核实"), isOn: $unreviewedOnly)
                        .toggleStyle(.checkbox)
                        .font(Lumen.Typo.dense())
                    Spacer(minLength: Lumen.Metrics.s3)
                    Button(L10n.text("查看全部活动")) {
                        scope = "全部程序"
                        sensitiveOnly = false
                        application = "全部应用"
                        period = "全部历史"
                        unreviewedOnly = false
                    }
                    .lumenButton(.plain, compact: true)
                }
            }
        }
    }

    private func filterField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            MicroText(title)
            content()
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // ---------------------------------------------------------------- 表格

    private static let columns: [ColumnSpec] = [
        .fixed("时间", 78, numeric: true),
        .flex("程序", min: 110, ideal: 140),
        .fixed("核实", 68),
        .flex("操作", min: 115, ideal: 140),
        .flex("关注", min: 120, ideal: 160),
        .flex("文件路径", min: 180, ideal: 320)
    ]

    private func eventTable(_ records: [FileAuditRecord]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(Array(Self.columns.enumerated()), id: \.offset) { _, column in
                    Text(L10n.text(column.title))
                        .microLabel()
                        .frame(maxWidth: column.fileFlexible ? .infinity : nil, alignment: column.alignment)
                        .frame(width: column.fileFixed, alignment: column.alignment)
                        .padding(.horizontal, 10)
                }
            }
            .frame(height: 26)
            .hairlineBottom()

            if records.isEmpty {
                EmptyState(
                    symbol: "doc.text.magnifyingglass",
                    title: (audit.active || !audit.events.isEmpty) ? "当前筛选下暂无文件访问事件" : "文件审计尚未采集",
                    detail: (audit.active || !audit.events.isEmpty)
                        ? "等待程序访问文件，或调整筛选条件。"
                        : "开始审计后，可查看哪个程序在何时访问了哪些文件。"
                )
                .frame(height: 240)
            } else {
                // Bounded row count keeps each redraw cheap; the full set stays reachable through filters and export.
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(records.prefix(Self.visibleRowLimit)) { record in
                            FileEventRow(
                                record: record,
                                reviewed: audit.reviewed.contains(record.id),
                                correlated: audit.correlated.contains(record.id),
                                selected: selected == record.id,
                                onTap: { selected = record.id }
                            )
                        }
                        if records.count > Self.visibleRowLimit {
                            Text(L10n.format("仅显示最新 %{0} 条；收紧筛选或导出 JSON 查看其余 %{1} 条。",
                                             arguments: [String(Self.visibleRowLimit), String(records.count - Self.visibleRowLimit)]))
                                .font(Lumen.Typo.caption())
                                .foregroundStyle(Lumen.Palette.textFaint)
                                .padding(10)
                        }
                    }
                }
                .frame(maxHeight: 380)
            }
        }
        .lumenPanel()
    }

    // ---------------------------------------------------------------- 详情

    private func detailPanel(_ record: FileAuditRecord) -> some View {
        LumenPanel("选中事件详情", code: "DETAIL") {
            VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
                VStack(alignment: .leading, spacing: 3) {
                    DetailPair(key: "程序", value: "\(record.application) · PID \(record.pid)")
                    DetailPair(key: "可执行文件", value: record.executable, mono: true)
                    DetailPair(key: "操作", value: L10n.text(record.operation))
                    DetailPair(key: "时间", value: record.date.formatted())
                    DetailPair(key: record.isBehavior ? "目标" : "文件路径", value: record.path, mono: true)
                    if let destination = record.destination {
                        DetailPair(key: record.kind == "mount" ? "挂载来源" : "目标路径", value: destination, mono: true)
                    }
                    if let detail = record.detail {
                        DetailPair(key: "详情", value: detail, mono: true)
                    }
                    if let cwd = record.processMetadata["cwd"] {
                        DetailPair(key: "工作目录", value: cwd, mono: true)
                    }
                    if let tty = record.processMetadata["tty"] {
                        DetailPair(key: "终端", value: tty, mono: true)
                    }
                    if let reason = record.sensitiveReason {
                        DetailPair(key: "敏感规则", value: L10n.text(reason))
                    }
                    if record.kind == "auth" {
                        DetailPair(key: "保护策略", value: L10n.text(record.decision == "denied" ? "已拒绝" : "演练：本应拒绝，实际已放行"))
                        if let action = record.actionTitle {
                            DetailPair(key: "系统动作", value: L10n.text(action))
                        }
                    }
                }

                if !record.processMetadata.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        MicroText("进程元数据")
                        MonoText(text: record.processMetadata.filter { $0.key != "cwd" && $0.key != "tty" }.sorted { $0.key < $1.key }
                            .map { $0.key + "=" + $0.value }.joined(separator: "  ·  "),
                                 size: 10, color: Lumen.Palette.textMuted)
                            .textSelection(.enabled)
                    }
                }

                NoticeBar(level: .info, text: record.explanation, symbol: "info.circle")

                VStack(alignment: .leading, spacing: 5) {
                    MicroText("AI 关联")
                    let evidence = record.aiEvidenceParts
                    Text(L10n.format(evidence.template, arguments: evidence.arguments))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    if let usage = aiUsage.likelyMatch(for: record) {
                        Text(L10n.format("可能关联的模型会话：%{0} · %{1} · %{2} tokens",
                                         arguments: [usage.tool, usage.model, usage.totalTokens.formatted()]))
                            .font(Lumen.Typo.caption())
                            .foregroundStyle(Lumen.Palette.text)
                        if let directory = usage.workingDirectory {
                            MonoText(text: directory, size: 10, color: Lumen.Palette.textFaint)
                        }
                        Text(L10n.text("关联依据是工作目录与时间接近；这不能证明该模型直接执行了此文件操作。"))
                            .font(Lumen.Typo.caption())
                            .foregroundStyle(Lumen.Palette.textFaint)
                    } else if record.isAI {
                        Text(L10n.text("未找到可关联的本机模型用量记录；AI 程序标签与会话归属均为推测。"))
                            .font(Lumen.Typo.caption())
                            .foregroundStyle(Lumen.Palette.textFaint)
                    }
                }

                if record.attribution?.rootKey != nil { networkFollowUps(record) }

                Divider().overlay(Lumen.Palette.hairlineSoft)

                AdaptiveGrid(minimum: 132, spacing: 8) {
                    Button(L10n.text("定位文件")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.path)])
                    }.lumenButton(.secondary, compact: true)

                    Button(L10n.text("定位程序")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.executable)])
                    }.lumenButton(.secondary, compact: true)

                    Button(L10n.text("复制事件详情")) { copyDetails(record) }
                        .lumenButton(.secondary, compact: true)

                    Button(L10n.text("查看网络活动")) { _ = DashboardWindow.open(.network) }
                        .lumenButton(.secondary, compact: true)

                    Button(L10n.text("管理运行进程")) { _ = DashboardWindow.open(.processes) }
                        .lumenButton(.secondary, compact: true)

                    Button(L10n.text("标记已核实")) { audit.markReviewed(record) }
                        .lumenButton(.secondary, compact: true)
                        .disabled(audit.reviewed.contains(record.id))
                }

                Text(L10n.text("若访问不符合预期，可在进程管理中退出对应应用，并检查网络活动。退出应用不能撤销已经发生的读取；已核实只是人工标记，不表示事件安全。"))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                if audit.protection.mode == .off || audit.protection.mode == .observe {
                    Text(L10n.text("当前未开启拦截；可在上方「敏感目录保护」中开启。"))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textFaint)
                }
            }
        }
    }

    private func networkFollowUps(_ record: FileAuditRecord) -> some View {
        let followUps = AuditCorrelation.networkAfter(record, in: audit.network)
        return VStack(alignment: .leading, spacing: 5) {
            MicroText("访问后联网")
            if followUps.isEmpty {
                Text(L10n.text("访问后 2 分钟内未观察到同一 AI 进程树的新连接。每 2 秒采样一次，极短连接和已有长连接上的后续传输不会出现在这里。"))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(followUps.prefix(8)) { connection in
                    HStack(spacing: 8) {
                        MonoText(text: "+\(Int(connection.date.timeIntervalSince(record.date)))s", size: 10, color: Lumen.Palette.textFaint)
                            .frame(width: 44, alignment: .leading)
                        Text("\(connection.application) · PID \(connection.pid)")
                            .font(Lumen.Typo.caption())
                            .foregroundStyle(Lumen.Palette.text)
                            .lineLimit(1)
                        MonoText(text: connection.protocolName + " " + connection.remote, size: 10, color: Lumen.Palette.textMuted)
                            .textSelection(.enabled)
                        if connection.isLoopback { Pill("本机回环", tone: .neutral) }
                        Spacer(minLength: 0)
                    }
                }
                if followUps.count > 8 {
                    Text(L10n.format("另有 %{0} 条连接，可导出 JSON 查看。", arguments: [String(followUps.count - 8)]))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textFaint)
                }
                Text(L10n.text("同一 AI 进程树在访问后 2 分钟内建立的新连接，只说明时间先后，不能证明文件内容被发送。回环地址通常是本机代理或本地服务，真实目标不可见。"))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // ---------------------------------------------------------------- 说明

    private var notesDisclosure: some View {
        DisclosureGroup(isExpanded: $showingNotes) {
            VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
                Text(L10n.text(audit.historyStatus))
                if !audit.active {
                    Text(L10n.text("全机采集需要包含审计扩展的签名构建：在「更多操作」中安装审计扩展，于系统设置批准，并为 AI Lock 审计扩展开启完全磁盘访问后开始。下方历史记录不代表当前正在监测。"))
                }
                Text(L10n.text("记录打开、创建、写入、关闭、修改后关闭、删除、移动、克隆、复制、硬链接、交换内容与截断事件；不能证明逐次 read/write、正文内容或数据外传。全机模式只保留敏感路径访问和 AI 进程树活动，跳过系统目录和重复事件。敏感标签按路径规则匹配，需人工核实。历史仅存本机路径和事件元数据，不保存文件正文；保留期、数量上限及系统事件缺口会影响完整性。"))
                Text(L10n.text("「进程行为」只记录 AI 进程树：执行值得注意的系统命令（只存命令路径和首个子命令）、连接密钥代理或容器 socket、sudo / su / 切换到 root、向进程树以外发送信号、获取任务端口或附加调试器、移除隔离属性和挂载卷。这些是行为线索，不是恶意判定。"))
                Text(L10n.text("AI 归属按扩展实时追踪的进程启动、派生和系统责任进程判断：AI 程序本身按名称规则识别，名称不匹配时再看 AI 工具为子进程设置的环境变量名（只记录变量名）；它启动的 shell、脚本和命令归入同一进程树。审计开始前已运行的进程按当时的父进程快照归属。由 AI 应用派生的进程也可能来自用户在该应用中的手动操作。"))
                Text(L10n.text("「访问后联网」列出同一 AI 进程树在文件访问后 2 分钟内新建的连接，每 2 秒采样，只表示时间先后；已有长连接上的传输与极短连接无法观察。"))
                Text(L10n.text("模型用量仅从本机 Codex 与 Claude Code 会话日志读取。文件事件与模型会话只按项目目录和时间窗口作启发式关联，不代表因果关系；提示词、回复正文和凭据不会被保存。"))
            }
            .font(Lumen.Typo.caption())
            .foregroundStyle(Lumen.Palette.textFaint)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, Lumen.Metrics.s2)
            .textSelection(.enabled)
        } label: {
            MicroText("采集与历史说明")
        }
        .padding(.horizontal, 2)
    }

    private func footer(_ records: [FileAuditRecord], selectedRecord: FileAuditRecord?) -> some View {
        PageFooter(
            leading: paused ? "显示已暂停" : audit.status,
            tone: paused ? .caution : (audit.active ? .active : .caution),
            trailing: [
                L10n.format("显示 %{0} / %{1} 条", arguments: [String(records.count), String(audit.events.count)]),
                L10n.format("AI 敏感访问 %{0} 条", arguments: [String(audit.summary.aiSensitive)]),
                L10n.format("已拦截 %{0} 次", arguments: [String(audit.summary.denied)]),
                selectedRecord == nil ? "选中事件查看详情" : "已选中 1 项"
            ]
        )
    }

    // ---------------------------------------------------------------- 操作

    private func copyDetails(_ record: FileAuditRecord) {
        let details = [
            record.date.formatted(),
            record.application + " · PID " + record.pid,
            record.executable,
            L10n.text(record.operation),
            record.path,
            record.destination ?? "",
            L10n.text(record.aiEvidence),
            record.sensitiveReason.map { L10n.text($0) } ?? "",
            L10n.text(record.explanation)
        ].filter { !$0.isEmpty }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(details, forType: .string)
    }

    private func exportRecords(_ records: [FileAuditRecord]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = L10n.text("安全活动.json")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let rows: [[String: Any]] = records.map { record in
            var row: [String: Any] = [
                "time": ISO8601DateFormatter().string(from: record.date),
                "pid": record.pid,
                "executable": record.executable,
                "kind": record.kind,
                "operation": record.operation,
                "path": record.path,
                "aiHeuristic": record.isAI
            ]
            row["processMetadata"] = record.processMetadata
            row["reviewed"] = audit.reviewed.contains(record.id)
            row["aiEvidence"] = record.aiEvidence
            row["explanation"] = record.explanation
            if let destination = record.destination { row["destinationPath"] = destination }
            if let reason = record.sensitiveReason { row["sensitivePathRule"] = reason }
            if let detail = record.detail { row["detail"] = detail }
            if record.isBehavior { row["behavior"] = true }
            if let attribution = record.attribution {
                row["attribution"] = attribution.kind
                row["lineage"] = attribution.lineage
                if let key = attribution.rootKey { row["aiRootKey"] = key }
                if let executable = attribution.rootExecutable { row["aiRootExecutable"] = executable }
            }
            if let decision = record.decision { row["protectionDecision"] = decision }
            if let action = record.action { row["protectionAction"] = action }
            let followUps = AuditCorrelation.networkAfter(record, in: audit.network)
            if !followUps.isEmpty { row["networkAfterAccess"] = followUps.map(\.id.uuidString) }
            return row
        }
        let networkRows: [[String: Any]] = audit.network.map { connection in
            var row: [String: Any] = [
                "id": connection.id.uuidString,
                "time": ISO8601DateFormatter().string(from: connection.date),
                "pid": connection.pid,
                "executable": connection.executable,
                "protocol": connection.protocolName,
                "local": connection.local,
                "remote": connection.remote,
                "state": connection.state,
                "preexisting": connection.preexisting
            ]
            if let key = connection.rootKey { row["aiRootKey"] = key }
            return row
        }
        let activityRows: [[String: Any]] = activity.events.map { event in
            [
                "time": ISO8601DateFormatter().string(from: event.date),
                "process": event.process,
                "pid": event.pid,
                "type": L10n.text(event.title),
                "detail": event.detail,
                "warningHeuristic": event.isWarning
            ]
        }
        let securityRows: [[String: Any]] = timeline.events.map { event in
            var row: [String: Any] = ["time": ISO8601DateFormatter().string(from: event.date), "kind": event.kind, "operation": event.operation,
                                      "pid": event.pid, "executable": event.executable, "target": event.path, "aiHeuristic": event.isAI]
            if let detail = event.detail { row["detail"] = detail }
            if let destination = event.destination { row["destinationPath"] = destination }
            if let attribution = event.attribution { row["attribution"] = attribution.kind; row["lineage"] = attribution.lineage }
            return row
        }
        let agentRows: [[String: Any]] = agentEvents.events.map { event in
            [
                "time": ISO8601DateFormatter().string(from: event.date),
                "provider": event.provider,
                "sessionID": event.sessionID,
                "callID": event.callID,
                "tool": event.tool,
                "workingDirectory": event.workingDirectory,
                "path": event.path,
                "command": event.command,
                "outcome": event.outcome,
                "decision": event.decision,
                "warningHeuristic": event.reason
            ]
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: [
                "events": rows,
                "aiProcessTreeConnections": networkRows,
                "applicationActivity": activityRows,
                "aiToolActivity": agentRows,
                "securityTimeline": securityRows,
                "gaps": audit.gaps,
                "filteredOutOfScope": String(audit.filtered),
                "scope": scope,
                "operation": operation,
                "sensitiveOnly": sensitiveOnly,
                "limit": AuditExtensionClient.eventLimit,
                "retentionDays": 7,
                "storageStatus": audit.historyStatus,
                "application": application,
                "period": period,
                "unreviewedOnly": unreviewedOnly,
                "protectionMode": audit.protection.mode.rawValue,
                "protectedCategories": audit.protection.categories.map(\.rawValue),
                "protectionExceptions": audit.protection.exceptions,
                "blocksAccess": audit.active && audit.protection.mode == .enforce
            ], options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
            exportError = ""
        } catch {
            exportError = "导出失败：" + error.localizedDescription
        }
    }
}

private struct SecurityActivityEvent: Identifiable {
    let id = UUID()
    let date: Date
    let title: String
    let process: String
    let pid: Int32
    let detail: String
    let symbol: String
    let isWarning: Bool
}

/// Read-only, foreground monitoring for application launches and new socket connections.
/// File events remain sourced from the separately authorized Endpoint Security extension.
@MainActor
private final class SecurityActivityMonitor: ObservableObject {
    @Published private(set) var events: [SecurityActivityEvent] = []
    @Published private(set) var isMonitoring = false

    private var launchObserver: NSObjectProtocol?
    private var timer: Timer?
    private var knownConnections: Set<String> = []
    private var hasNetworkBaseline = false
    private var samplingNetwork = false

    func start() {
        guard !isMonitoring else { return }
        isMonitoring = true
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let path = app.executableURL?.path ?? ""
            let process = app.localizedName ?? URL(fileURLWithPath: path).lastPathComponent
            let pid = app.processIdentifier
            let suspicious = Self.isRiskyPath(path)
            Task { @MainActor [weak self] in
                self?.append(SecurityActivityEvent(
                    date: Date(),
                    title: suspicious ? "从非应用目录启动" : "应用启动",
                    process: process,
                    pid: pid,
                    detail: path.isEmpty ? "未能读取可执行文件路径" : path,
                    symbol: "app.badge",
                    isWarning: suspicious
                ))
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.sampleConnections() }
        }
        sampleConnections()
    }

    func stop() {
        guard isMonitoring else { return }
        isMonitoring = false
        timer?.invalidate()
        timer = nil
        if let launchObserver { NSWorkspace.shared.notificationCenter.removeObserver(launchObserver) }
        launchObserver = nil
        hasNetworkBaseline = false
    }

    func clearHistory() { events.removeAll() }

    private func sampleConnections() {
        guard isMonitoring, !samplingNetwork else { return }
        samplingNetwork = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let sample = try? NetworkInspector.connections()
            DispatchQueue.main.async {
                guard let self else { return }
                self.samplingNetwork = false
                guard self.isMonitoring else { return }
                guard let connections = sample else { return }
                let current = Set(connections.map(\.id))
                if self.hasNetworkBaseline {
                    for connection in connections where !self.knownConnections.contains(connection.id) && connection.remote != "*" {
                        let suspicious = Self.isRiskyPath(Self.executablePath(pid: connection.pid))
                        self.append(SecurityActivityEvent(
                            date: Date(),
                            title: suspicious ? "可疑路径程序建立网络连接" : "新建网络连接",
                            process: connection.process,
                            pid: connection.pid,
                            detail: "\(connection.protocolName)  \(connection.local) → \(connection.remote)",
                            symbol: "network",
                            isWarning: suspicious
                        ))
                    }
                } else {
                    self.hasNetworkBaseline = true
                }
                self.knownConnections = current
            }
        }
    }

    private func append(_ event: SecurityActivityEvent) {
        events.insert(event, at: 0)
        if events.count > 500 { events.removeLast(events.count - 500) }
    }

    private static func executablePath(pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        return String(cString: buffer)
    }

    nonisolated private static func isRiskyPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        let riskyRoots = ["/Downloads/", "/Desktop/", "/.Trash/", "/private/tmp/", "/tmp/", "/Library/LaunchAgents/", "/Library/LaunchDaemons/"]
        return riskyRoots.contains { normalized.contains($0) }
    }
}

private extension ColumnSpec {
    var fileFlexible: Bool { if case .flexible = width { return true }; return false }
    var fileFixed: CGFloat? { if case .fixed(let w) = width { return w }; return nil }
}

// ============================================================================
// MARK: - 事件行
// ============================================================================

/// NSWorkspace icon lookups hit the disk; rows redraw every second, so cache per executable.
@MainActor
private enum ExecutableIconCache {
    private static var icons: [String: NSImage] = [:]
    static func icon(for executable: String) -> NSImage {
        if let cached = icons[executable] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: executable)
        if icons.count >= 512 { icons.removeAll(keepingCapacity: true) }
        icons[executable] = icon
        return icon
    }
}

private struct FileEventRow: View {
    let record: FileAuditRecord
    let reviewed: Bool
    let correlated: Bool
    let selected: Bool
    let onTap: () -> Void

    var body: some View {
        GridRow(selected: selected, onTap: onTap) {
            HStack(spacing: 0) {
                MonoText(text: record.date.formatted(date: .omitted, time: .standard), size: 10.5, color: Lumen.Palette.textMuted)
                    .padding(.horizontal, 10)
                    .frame(width: 78, alignment: .leading)

                HStack(spacing: 7) {
                    AppGlyph(name: record.application, image: ExecutableIconCache.icon(for: record.executable), size: 17)
                    Text(record.application)
                        .font(Lumen.Typo.dense())
                        .foregroundStyle(Lumen.Palette.text)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(record.executable)

                HStack {
                    Pill(reviewed ? "已核实" : "待核实", tone: reviewed ? .neutral : .caution)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(width: 68)

                HStack {
                    Text(L10n.text(record.operation))
                        .font(Lumen.Typo.dense())
                        .foregroundStyle(Lumen.Palette.textMuted)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    if let label = record.aiLabel {
                        Pill(label, tone: record.sensitiveReason == nil ? .neutral : .caution)
                    }
                    if record.kind == "auth" {
                        Pill(record.decision == "denied" ? "已拦截" : "演练拦截", tone: record.decision == "denied" ? .danger : .caution)
                    }
                    if correlated { Pill("访问后联网", tone: .caution, symbol: "network") }
                    if let reason = record.sensitiveReason { Pill(reason, tone: .caution) }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(record.path)
                    .font(Lumen.Typo.mono(10))
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(record.path)
            }
        }
    }
}
