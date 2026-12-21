import AppKit
import Charts
import Darwin
import SwiftUI

// ============================================================================
//  AI 活动
//  首页按杀毒软件的思路只回答三件事：防护是否在运行、哪个 AI 做了什么危险操作、结果如何。
//  事件表格、筛选、安全时间线、导出等专业内容放在「全部记录」高级视图里，语义保持原样。
// ============================================================================

struct LumenFileActivityView: View {
    private let audit = AuditExtensionClient.shared
    @State private var advanced = false
    @State private var section: AIActivitySection = .files

    var body: some View {
        Group {
            if advanced {
                AIActivityAdvancedView(section: $section, onBack: { advanced = false })
            } else {
                AIProtectionDashboard(onAdvanced: { advanced = true })
            }
        }
        .onAppear { if !audit.active && !audit.busy { audit.start(root: URL(fileURLWithPath: "/")) } }
        .onAppear { reportBadge(audit.incidents) }
        .onReceive(audit.$incidents) { reportBadge($0) }
        .onReceive(NotificationCenter.default.publisher(for: .showAIProcesses)) { _ in
            section = .processes
            advanced = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .showAIIncident)) { _ in advanced = false }
    }

    /// The sidebar badge counts today's risky AI actions, not raw events.
    private func reportBadge(_ incidents: [AuditThreatIncident]) {
        ModuleBadgeCenter.shared.report(.files, AuditThreatStats(incidents).today.total)
    }
}

// ============================================================================
// MARK: - 首页
// ============================================================================

/// Dates follow the app's language choice, which can differ from the system locale.
private var appLocale: Locale { Locale(identifier: L10n.isEnglish ? "en_US" : "zh_CN") }

extension AuditThreatIncident {
    var outcomeTone: PillTone {
        switch outcome {
        case .blocked: return .active
        case .allowed: return .caution
        case .recorded: return .neutral
        }
    }

    var outcomeSymbol: String {
        switch outcome {
        case .blocked: return "hand.raised.fill"
        case .allowed: return "arrow.right"
        case .recorded: return "doc.text"
        }
    }
}

/// 防护状态的大白话结论。AI 活动首页和菜单栏弹窗共用，两处说法保持一致。
struct AIProtectionVerdict {
    let tone: PillTone
    let symbol: String
    let title: String
    let detail: String
    var action: (title: String, run: () -> Void)?

    var colors: (ink: Color, wash: Color) {
        switch tone {
        case .active: return (Lumen.Palette.active, Lumen.Palette.activeWash)
        case .caution: return (Lumen.Palette.caution, Lumen.Palette.cautionWash)
        case .danger: return (Lumen.Palette.danger, Lumen.Palette.dangerWash)
        case .neutral: return (Lumen.Palette.textMuted, Lumen.Palette.fill)
        }
    }

    static func current(_ stats: AuditThreatStats, audit: AuditExtensionClient = .shared,
                        extensions: SystemExtensionController = .shared) -> AIProtectionVerdict {
        if !audit.active {
            if audit.busy || audit.status.contains("自动重连") {
                return AIProtectionVerdict(tone: .neutral, symbol: "shield.lefthalf.filled", title: L10n.text("正在启动 AI 防护…"),
                                           detail: L10n.text("正在连接审计扩展，通常几秒内完成。"))
            }
            if audit.status.contains("完全磁盘访问") {
                return AIProtectionVerdict(tone: .danger, symbol: "xmark.shield.fill", title: L10n.text("AI 防护未运行"),
                                           detail: L10n.text("需要在系统设置中为「AI Lock 审计扩展」开启完全磁盘访问。"),
                                           action: (L10n.text("打开完全磁盘访问设置"), openFullDiskAccess))
            }
            if audit.status.contains("团队签名") {
                return AIProtectionVerdict(tone: .danger, symbol: "xmark.shield.fill", title: L10n.text("AI 防护未运行"),
                                           detail: L10n.text("当前构建没有有效签名，无法连接审计扩展。"))
            }
            return AIProtectionVerdict(tone: .danger, symbol: "xmark.shield.fill", title: L10n.text("AI 防护未运行"),
                                       detail: L10n.text("审计扩展还没有安装，或还没有在系统设置中批准。"),
                                       action: (L10n.text("立即修复"), { extensions.activateAudit() }))
        }
        if audit.protection.mode == .off {
            return AIProtectionVerdict(tone: .caution, symbol: "exclamationmark.shield.fill", title: L10n.text("AI 防护已关闭"),
                                       detail: L10n.text("AI 的危险操作只会记录在下方，不会询问你，也不会拦截。"),
                                       action: (L10n.text("开启防护"), {
                                           var settings = audit.protection
                                           settings.mode = .ask
                                           audit.updateProtection(settings)
                                       }))
        }
        if stats.unblockedHighToday > 0 {
            return AIProtectionVerdict(tone: .caution, symbol: "exclamationmark.shield.fill",
                                       title: L10n.format("今天有 %{0} 次高危操作没有被拦截", arguments: [String(stats.unblockedHighToday)]),
                                       detail: L10n.text("可以在下方查看是哪个 AI 做的，以及当时的处理结果。"))
        }
        let detail = stats.today.total == 0
            ? L10n.text("今天没有发现 AI 危险操作。")
            : L10n.format("今天发现 %{0} 次危险操作，已拦截 %{1} 次。", arguments: [String(stats.today.total), String(stats.today.blocked)])
        return AIProtectionVerdict(tone: .active, symbol: "checkmark.shield.fill", title: L10n.text("AI 防护运行中"), detail: detail)
    }

    private static func openFullDiskAccess() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(url) }
    }
}

private struct AIProtectionDashboard: View {
    let onAdvanced: () -> Void
    @ObservedObject private var localizationState = LumenLanguageState.shared
    @ObservedObject private var audit = AuditExtensionClient.shared
    @ObservedObject private var extensions = SystemExtensionController.shared
    @State private var expanded: UUID?
    @State private var toolFilter: String?
    @State private var categoryFilter: AuditThreatCategory?
    @State private var visibleLimit = 20
    @State private var confirmEnforce = false
    @State private var hoveredDay: Date?

    var body: some View {
        let _ = localizationState.revision
        let stats = AuditThreatStats(audit.incidents)
        ModulePage(module: .files, subtitle: "实时监视 AI 的危险操作，必要时由你决定放行还是拦截", trailing: { headerActions }) {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
                        hero(stats)
                        tiles(stats)
                        AIRunningPanel()
                        HStack(alignment: .top, spacing: Lumen.Metrics.s3) {
                            trendPanel(stats).frame(maxWidth: .infinity)
                            toolPanel(stats).frame(width: 300)
                        }
                        categoryPanel(stats)
                        recentPanel
                        Text(L10n.text("危险程度和说明按规则推断，帮你快速判断；需要核实时点「详情」或「全部记录」。"))
                            .font(Lumen.Typo.caption())
                            .foregroundStyle(Lumen.Palette.textFaint)
                            .padding(.horizontal, 2)
                    }
                    .padding(.horizontal, Lumen.Metrics.pageInset)
                    .padding(.bottom, Lumen.Metrics.s5)
                }
                .scrollContentBackground(.hidden)
                .background(Lumen.Palette.canvas)
                .onAppear { focusPendingIncident(proxy) }
                .onReceive(NotificationCenter.default.publisher(for: .showAIIncident)) { _ in focusPendingIncident(proxy) }
            }
        }
        .alert(L10n.text("开启自动拦截？"), isPresented: $confirmEnforce) {
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("开启自动拦截")) { setMode(.enforce) }
        } message: {
            Text(L10n.text("AI 以及它启动的命令（ssh、git、docker 等）访问受保护位置时会直接失败，不再询问你。如果某个 AI 工具因此无法正常工作，可以改回「询问我」。"))
        }
    }

    private var headerActions: some View {
        HStack(spacing: Lumen.Metrics.s2) {
            Button(L10n.text("全部记录"), action: onAdvanced)
                .lumenButton(.secondary, icon: "list.bullet.rectangle")
            Button(L10n.text("设置")) { DashboardWindow.openPreferences(section: "AI 活动") }
                .lumenButton(.secondary, icon: "gearshape")
        }
    }

    private func setMode(_ mode: AuditProtectionMode) {
        var settings = audit.protection
        settings.mode = mode
        audit.updateProtection(settings)
    }

    /// Opened from a record in the menu bar popover: clear filters, expand that record and bring it into view.
    private func focusPendingIncident(_ proxy: ScrollViewProxy) {
        guard let id = AIActivityNavigation.pendingIncident else { return }
        AIActivityNavigation.pendingIncident = nil
        guard let index = audit.incidents.firstIndex(where: { $0.id == id }) else { return }
        toolFilter = nil
        categoryFilter = nil
        visibleLimit = max(visibleLimit, index + 1)
        expanded = id
        // Wait one pass so the expanded row is laid out before scrolling to it.
        DispatchQueue.main.async { withAnimation { proxy.scrollTo(id, anchor: .top) } }
    }

    // ---------------------------------------------------------------- 状态横幅

    private func hero(_ stats: AuditThreatStats) -> some View {
        let state = AIProtectionVerdict.current(stats)
        let colors = state.colors
        return HStack(alignment: .center, spacing: 18) {
            Image(systemName: state.symbol)
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(colors.ink)
                .frame(width: 72, height: 72)
                .background(colors.wash, in: Circle())
            VStack(alignment: .leading, spacing: 6) {
                Text(state.title)
                    .font(.system(size: 20 * Lumen.scale, weight: .semibold))
                    .foregroundStyle(Lumen.Palette.text)
                Text(state.detail)
                    .font(Lumen.Typo.body())
                    .foregroundStyle(Lumen.Palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                if let action = state.action {
                    Button(action.title, action: action.run)
                        .lumenButton(.primary)
                        .disabled(extensions.busy)
                        .padding(.top, 4)
                }
                if !audit.active && extensions.status != "尚未查询系统扩展" {
                    Text(L10n.text(extensions.status))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Lumen.Metrics.s4)
            modeCard
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [colors.wash, colors.wash.opacity(0.2)], startPoint: .leading, endPoint: .trailing),
                    in: RoundedRectangle(cornerRadius: Lumen.Metrics.rPanel, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Lumen.Metrics.rPanel, style: .continuous).strokeBorder(colors.ink.opacity(0.22), lineWidth: 1))
    }

    private var modeCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            MicroText("防护方式")
            Picker("", selection: Binding(get: { audit.protection.mode }, set: { mode in
                if mode == .enforce { confirmEnforce = true } else { setMode(mode) }
            })) {
                ForEach([AuditProtectionMode.ask, .enforce, .observe, .off], id: \.self) { Text(L10n.text($0.title)).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .id(localizationState.revision)
            Text(L10n.text(audit.protection.mode.detail))
                .font(Lumen.Typo.caption())
                .foregroundStyle(Lumen.Palette.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 240, alignment: .leading)
        .background(Lumen.Palette.raised.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // ---------------------------------------------------------------- 今日统计

    private func tiles(_ stats: AuditThreatStats) -> some View {
        HStack(spacing: Lumen.Metrics.s3) {
            tile("今日危险操作", stats.today.total, symbol: "exclamationmark.triangle.fill", tint: Lumen.Palette.danger)
            tile("今日已拦截", stats.today.blocked, symbol: "hand.raised.fill", tint: Lumen.Palette.active)
            tile("今日已放行", stats.today.allowed, symbol: "arrow.right.circle.fill", tint: Lumen.Palette.caution)
            tile("近 7 天危险操作", stats.week.total, symbol: "calendar", tint: Lumen.Palette.textMuted)
        }
    }

    private func tile(_ label: String, _ value: Int, symbol: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                Text(L10n.text(label))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textMuted)
                    .lineLimit(1)
            }
            Text(String(value))
                .font(.system(size: 26 * Lumen.scale, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Lumen.Palette.text)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .lumenPanel()
    }

    // ---------------------------------------------------------------- 趋势

    private static let outcomeColors: [AuditThreatOutcome: Color] = [.blocked: Lumen.Palette.active, .allowed: Lumen.Palette.caution, .recorded: Lumen.Palette.textFaint]

    private func trendPanel(_ stats: AuditThreatStats) -> some View {
        let locale = appLocale
        let hovered = hoveredDay.flatMap { day in stats.days.first { Calendar.current.isDate($0.day, inSameDayAs: day) } }
        return LumenPanel("近 7 天趋势", code: "TREND") {
            VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
                HStack(spacing: 14) {
                    ForEach(AuditThreatOutcome.allCases, id: \.self) { outcome in
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 2).fill(Self.outcomeColors[outcome] ?? .gray).frame(width: 9, height: 9)
                            Text(L10n.text(outcome.title)).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
                            Text(String(stats.week.value(outcome))).font(Lumen.Typo.caption()).monospacedDigit().foregroundStyle(Lumen.Palette.text)
                        }
                    }
                    Spacer(minLength: 0)
                }
                Chart {
                    ForEach(stats.days, id: \.day) { entry in
                        ForEach(AuditThreatOutcome.allCases, id: \.self) { outcome in
                            BarMark(x: .value("Day", entry.day, unit: .day), y: .value("Count", entry.counts.value(outcome)), width: .ratio(0.5))
                                .foregroundStyle(Self.outcomeColors[outcome] ?? .gray)
                                .opacity(hovered == nil || hovered?.day == entry.day ? 1 : 0.45)
                        }
                    }
                    if let hovered {
                        RuleMark(x: .value("Day", hovered.day, unit: .day))
                            .foregroundStyle(Lumen.Palette.hairlineHard)
                            .annotation(position: .top, spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                                dayTooltip(hovered.day, hovered.counts, locale: locale)
                            }
                    }
                }
                .chartXSelection(value: $hoveredDay)
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day)) { value in
                        AxisValueLabel(centered: true) {
                            if let day = value.as(Date.self) { Text(day.formatted(.dateTime.weekday(.abbreviated).locale(locale))) }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
                        AxisGridLine().foregroundStyle(Lumen.Palette.chartGrid)
                        AxisValueLabel()
                    }
                }
                .chartYScale(domain: 0...max(4, stats.days.map { $0.counts.total }.max() ?? 0))
                .frame(height: 150)
                .overlay {
                    if stats.week.total == 0 {
                        Text(L10n.text("近 7 天没有危险操作"))
                            .font(Lumen.Typo.caption())
                            .foregroundStyle(Lumen.Palette.textFaint)
                    }
                }
            }
        }
    }

    private func dayTooltip(_ day: Date, _ counts: AuditThreatStats.Counts, locale: Locale) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(day.formatted(.dateTime.month().day().weekday(.abbreviated).locale(locale)))
                .font(.system(size: 10.5 * Lumen.scale, weight: .semibold))
                .foregroundStyle(Lumen.Palette.text)
            ForEach(AuditThreatOutcome.allCases, id: \.self) { outcome in
                HStack(spacing: 5) {
                    Circle().fill(Self.outcomeColors[outcome] ?? .gray).frame(width: 6, height: 6)
                    Text(L10n.text(outcome.title)).foregroundStyle(Lumen.Palette.textMuted)
                    Spacer(minLength: 8)
                    Text(String(counts.value(outcome))).monospacedDigit().foregroundStyle(Lumen.Palette.text)
                }
            }
        }
        .font(.system(size: 10.5 * Lumen.scale))
        .padding(8)
        .frame(width: 120)
        .background(Lumen.Palette.raised, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Lumen.Palette.hairlineHard))
    }

    // ---------------------------------------------------------------- 按 AI 工具

    private func toolPanel(_ stats: AuditThreatStats) -> some View {
        let tools = Array(stats.tools.prefix(6))
        let top = max(1, tools.first?.count ?? 1)
        return LumenPanel("各 AI 工具", code: "BY TOOL") {
            if tools.isEmpty {
                Text(L10n.text("近 7 天还没有 AI 触发危险操作。"))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .frame(maxWidth: .infinity, minHeight: 150, alignment: .center)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(tools, id: \.name) { tool in
                        Button { toolFilter = toolFilter == tool.name ? nil : tool.name } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 8) {
                                    AppGlyph(name: tool.name, image: toolIcon(tool.name), size: 18)
                                    Text(tool.name)
                                        .font(Lumen.Typo.dense())
                                        .foregroundStyle(Lumen.Palette.text)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    if tool.high > 0 {
                                        Text(L10n.format("高危 %{0}", arguments: [String(tool.high)]))
                                            .font(Lumen.Typo.caption())
                                            .foregroundStyle(Lumen.Palette.dangerInk)
                                    }
                                    Text(String(tool.count))
                                        .font(.system(size: 12 * Lumen.scale, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(Lumen.Palette.text)
                                }
                                GeometryReader { proxy in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Lumen.Palette.fill)
                                        Capsule().fill(Lumen.Palette.caution)
                                            .frame(width: max(4, proxy.size.width * CGFloat(tool.count) / CGFloat(top)))
                                    }
                                }
                                .frame(height: 4)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                            .background(toolFilter == tool.name ? Lumen.Palette.rowSelected : .clear,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(L10n.text("点击只看这个 AI 的记录"))
                    }
                }
            }
        }
    }

    /// App bundles get their own icon; command-line tools fall back to initials.
    private func toolIcon(_ tool: String) -> NSImage? {
        guard let root = audit.incidents.first(where: { $0.tool == tool })?.records.first?.attribution?.rootExecutable,
              let range = root.range(of: ".app/") else { return nil }
        return ExecutableIconCache.icon(for: String(root[..<range.lowerBound]) + ".app")
    }

    // ---------------------------------------------------------------- 危险类型

    private func categoryPanel(_ stats: AuditThreatStats) -> some View {
        let counts = Dictionary(uniqueKeysWithValues: stats.categories.map { ($0.category, $0.count) })
        return LumenPanel("危险类型", code: "BY TYPE") {
            AdaptiveGrid(minimum: 150, spacing: 10) {
                ForEach(AuditThreatCategory.allCases, id: \.self) { category in
                    let count = counts[category] ?? 0
                    let selected = categoryFilter == category
                    Button { categoryFilter = selected ? nil : category } label: {
                        HStack(spacing: 10) {
                            Image(systemName: category.symbol)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(count > 0 ? Lumen.Palette.cautionInk : Lumen.Palette.textGhost)
                                .frame(width: 32, height: 32)
                                .background(count > 0 ? Lumen.Palette.cautionWash : Lumen.Palette.fill, in: Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.text(category.title))
                                    .font(Lumen.Typo.dense())
                                    .foregroundStyle(Lumen.Palette.text)
                                    .lineLimit(1)
                                Text(L10n.format("%{0} 次", arguments: [String(count)]))
                                    .font(Lumen.Typo.caption())
                                    .monospacedDigit()
                                    .foregroundStyle(Lumen.Palette.textMuted)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(8)
                        .background(selected ? Lumen.Palette.rowSelected : Lumen.Palette.sunken.opacity(0.6),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(selected ? Lumen.Palette.active.opacity(0.5) : Lumen.Palette.hairlineSoft))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(count == 0 && !selected)
                }
            }
        }
    }

    // ---------------------------------------------------------------- 最近的危险操作

    private var recentPanel: some View {
        let filtered = audit.incidents.filter {
            (toolFilter == nil || $0.tool == toolFilter) && (categoryFilter == nil || $0.threat.category == categoryFilter)
        }
        return LumenPanel("最近的危险操作", code: "RECENT", trailing: AnyView(filterChips)) {
            if filtered.isEmpty {
                VStack(spacing: Lumen.Metrics.s2) {
                    Image(systemName: audit.incidents.isEmpty ? "checkmark.shield" : "line.3.horizontal.decrease.circle")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(audit.incidents.isEmpty ? Lumen.Palette.activeInk : Lumen.Palette.textGhost)
                    Text(L10n.text(audit.incidents.isEmpty ? "近 7 天没有发现 AI 危险操作" : "没有符合筛选条件的记录"))
                        .font(Lumen.Typo.heading())
                        .foregroundStyle(Lumen.Palette.textMuted)
                    if audit.incidents.isEmpty {
                        Text(L10n.text("AI Lock 会持续留意 AI 读取密钥、添加开机自启、获取管理员权限、运行下载的程序等操作。"))
                            .font(Lumen.Typo.caption())
                            .foregroundStyle(Lumen.Palette.textFaint)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Lumen.Metrics.s6)
            } else {
                VStack(spacing: 0) {
                    ForEach(filtered.prefix(visibleLimit)) { incident in
                        ThreatIncidentRow(incident: incident, expanded: expanded == incident.id) {
                            expanded = expanded == incident.id ? nil : incident.id
                        }
                        .id(incident.id)
                        if incident.id != filtered.prefix(visibleLimit).last?.id {
                            Divider().overlay(Lumen.Palette.hairlineSoft)
                        }
                    }
                    if filtered.count > visibleLimit {
                        Button(L10n.format("显示更多（还有 %{0} 条）", arguments: [String(filtered.count - visibleLimit)])) { visibleLimit += 20 }
                            .lumenButton(.plain, compact: true)
                            .padding(.top, Lumen.Metrics.s2)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var filterChips: some View {
        HStack(spacing: 6) {
            if let toolFilter {
                chip(toolFilter) { self.toolFilter = nil }
            }
            if let categoryFilter {
                chip(L10n.text(categoryFilter.title)) { self.categoryFilter = nil }
            }
        }
    }

    private func chip(_ title: String, clear: @escaping () -> Void) -> some View {
        Button(action: clear) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 10.5 * Lumen.scale, weight: .medium))
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(Lumen.Palette.activeInk)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(Lumen.Palette.activeWash, in: Capsule())
        }
        .buttonStyle(.plain)
        .help(L10n.text("清除筛选"))
    }
}

private struct ThreatIncidentRow: View {
    let incident: AuditThreatIncident
    let expanded: Bool
    let onToggle: () -> Void

    private var high: Bool { incident.threat.level == .high }
    private var time: String {
        Calendar.current.isDateInToday(incident.date)
            ? incident.date.formatted(date: .omitted, time: .shortened)
            : incident.date.formatted(.dateTime.month().day().hour().minute().locale(appLocale))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: high ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(high ? Lumen.Palette.danger : Lumen.Palette.caution)
                    .frame(width: 22)
                    .help(L10n.text(incident.threat.level.title))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(incident.tool)
                            .font(.system(size: 12.5 * Lumen.scale, weight: .semibold))
                            .foregroundStyle(Lumen.Palette.text)
                        Text(L10n.text(incident.threat.title))
                            .font(.system(size: 12.5 * Lumen.scale))
                            .foregroundStyle(Lumen.Palette.text)
                        if incident.count > 1 {
                            Text("×\(incident.count)")
                                .font(Lumen.Typo.mono(10.5))
                                .foregroundStyle(Lumen.Palette.textFaint)
                        }
                    }
                    .lineLimit(1)
                    Text(L10n.text(incident.threat.risk))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textMuted)
                        .lineLimit(expanded ? nil : 1)
                }
                Spacer(minLength: Lumen.Metrics.s2)
                Pill(incident.records[0].outcomeTitle, tone: incident.outcomeTone, symbol: incident.outcomeSymbol)
                Text(time)
                    .font(Lumen.Typo.mono(10.5))
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .frame(minWidth: 64, alignment: .trailing)
                Button(L10n.text(expanded ? "收起" : "详情"), action: onToggle)
                    .lumenButton(.secondary, icon: expanded ? "chevron.up" : "chevron.down", compact: true)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .onTapGesture(perform: onToggle)

            if expanded {
                VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
                    if incident.count > 1, let first = incident.records.last {
                        Text(L10n.format("这是 %{0} 次同类操作中最近的一次（从 %{1} 开始），其余记录可在「全部记录」中查看。",
                                         arguments: [String(incident.count), first.date.formatted(date: .omitted, time: .shortened)]))
                            .font(Lumen.Typo.caption())
                            .foregroundStyle(Lumen.Palette.textMuted)
                    }
                    AuditEventDetail(record: incident.records[0])
                }
                .padding(14)
                .background(Lumen.Palette.sunken, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.leading, 34)
                .padding(.bottom, 12)
            }
        }
    }
}

// ============================================================================
// MARK: - 全部记录（高级视图）
//  原安全活动页的筛选语义、导出字段、核实标记、免责说明全部保持原样。
// ============================================================================

enum AIActivitySection: String, CaseIterable, Identifiable {
    case files = "文件记录", processes = "运行中的进程", ai = "AI 调用", system = "安全时间线", apps = "应用与网络"
    var id: String { rawValue }
}

private struct AIActivityAdvancedView: View {
    @Binding var section: AIActivitySection
    let onBack: () -> Void
    @ObservedObject private var localizationState = LumenLanguageState.shared
    @ObservedObject private var audit = AuditExtensionClient.shared
    @ObservedObject private var extensions = SystemExtensionController.shared
    @ObservedObject private var agentEvents = AgentHookStore.shared
    @ObservedObject private var timeline = SecurityTimeline.shared
    @ObservedObject private var telemetry = ProcessTelemetryClient.shared
    @StateObject private var activity = SecurityActivityMonitor()
    @State private var securityFilter = "全部"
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
        .onAppear { if section == .apps { activity.start() }; telemetry.acquire("security") }
        .onDisappear { activity.stop(); telemetry.release("security") }
        .onChange(of: section) { _, next in
            if next == .apps { activity.start() } else { activity.stop() }
        }
        .moduleActivity(module: .files,
                        onResume: { if section == .apps { activity.start() }; telemetry.acquire("security") },
                        onSuspend: { activity.stop(); telemetry.release("security") })
    }

    private var subtitle: String {
        UnitFormat.joined([audit.status, audit.historyStatus])
    }

    @ViewBuilder
    private func headerActions(_ records: [FileAuditRecord]) -> some View {
        HStack(spacing: Lumen.Metrics.s2) {
            Button(L10n.text("返回概览"), action: onBack)
                .lumenButton(.secondary, icon: "chevron.left")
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
                    ForEach(AIActivitySection.allCases) { item in Text(L10n.text(item.rawValue)).tag(item) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .id(localizationState.revision)

                switch section {
                case .processes:
                    AIProcessTable()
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
                    if !audit.active { inactiveNotice }
                    if !audit.gaps.isEmpty { gapsNotice }
                    if audit.filtered > 0 {
                        NoticeBar(level: .info, text: L10n.format("全机审计只保留敏感路径访问和 AI 进程树的文件活动；扩展已过滤 %{0} 条其他事件，这不是丢失。", arguments: [String(audit.filtered)]))
                    }
                    filterPanel
                    eventTable(records)
                    if let record = selectedRecord { detailPanel(record) }
                }
                if !exportError.isEmpty {
                    NoticeBar(level: .danger, text: exportError)
                }
                notesDisclosure
            }
            .padding(.horizontal, Lumen.Metrics.pageInset)
            .padding(.bottom, Lumen.Metrics.s5)
        }
        .scrollContentBackground(.hidden)
        .background(Lumen.Palette.canvas)
    }

    private func detailPanel(_ record: FileAuditRecord) -> some View {
        LumenPanel("选中事件详情", code: "DETAIL") {
            AuditEventDetail(record: record)
        }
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

    private var inactiveNotice: some View {
        NoticeBar(level: .caution,
                  text: "文件审计需要安装审计扩展、在系统设置中批准，并为扩展开启完全磁盘访问。当前未采集文件事件；下方历史记录不代表正在监测。")
    }

    private var gapsNotice: some View {
        NoticeBar(level: .caution, text: audit.gaps.map { L10n.text($0) }.joined(separator: " · "))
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

    // ---------------------------------------------------------------- 导出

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

// ============================================================================
// MARK: - 事件详情（首页「详情」与高级视图共用）
// ============================================================================

private struct AuditEventDetail: View {
    let record: FileAuditRecord
    @ObservedObject private var audit = AuditExtensionClient.shared
    @ObservedObject private var aiUsage = AIUsageTracker.shared

    var body: some View {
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
                    DetailPair(key: "保护策略", value: L10n.text(record.outcomeTitle))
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

            if record.attribution?.rootKey != nil { networkFollowUps }

            Divider().overlay(Lumen.Palette.hairlineSoft)

            AdaptiveGrid(minimum: 132, spacing: 8) {
                Button(L10n.text("定位文件")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.path)])
                }.lumenButton(.secondary, compact: true)

                Button(L10n.text("定位程序")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.executable)])
                }.lumenButton(.secondary, compact: true)

                Button(L10n.text("复制事件详情")) { copyDetails() }
                    .lumenButton(.secondary, compact: true)

                Button(L10n.text("查看网络活动")) { _ = DashboardWindow.open(.network) }
                    .lumenButton(.secondary, compact: true)

                Button(L10n.text("查看运行中的进程")) { AIActivityNavigation.showProcesses() }
                    .lumenButton(.secondary, compact: true)

                Button(L10n.text("标记已核实")) { audit.markReviewed(record) }
                    .lumenButton(.secondary, compact: true)
                    .disabled(audit.reviewed.contains(record.id))
            }

            Text(L10n.text("若访问不符合预期，可在「运行中的进程」里结束对应程序，并检查网络活动。结束程序不能撤销已经发生的读取；已核实只是人工标记，不表示事件安全。"))
                .font(Lumen.Typo.caption())
                .foregroundStyle(Lumen.Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
            if audit.protection.mode == .off || audit.protection.mode == .observe {
                Text(L10n.text("当前未开启拦截；可在 AI 活动首页或设置 › AI 活动中更改防护方式。"))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textFaint)
            }
        }
    }

    private var networkFollowUps: some View {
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

    private func copyDetails() {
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
}

// ============================================================================
// MARK: - 应用与网络活动采样
// ============================================================================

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
                        Pill(record.outcomeTitle, tone: record.threatOutcome == .blocked ? .danger : .caution)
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
