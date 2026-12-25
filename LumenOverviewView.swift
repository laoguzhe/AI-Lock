import AppKit
import SwiftUI

// ============================================================================
//  菜单栏总览弹窗
//  按杀毒软件的思路：先给今天拦住、没拦住和数据外泄的数量，紧跟着列出对应的操作，然后是今天的 AI 行为、功能开关和搜索。
//  资源读数只留底部一行小字，超过预警阈值时变色。
// ============================================================================

struct LumenOverviewView: View {
    @ObservedObject private var localizationState = LumenLanguageState.shared
    @ObservedObject private var monitoring = MonitoringService.shared
    @ObservedObject private var organizer = MenuBarOrganizer.shared
    @ObservedObject private var badgeCenter = ModuleBadgeCenter.shared
    @ObservedObject private var audit = AuditExtensionClient.shared
    @ObservedObject private var extensions = SystemExtensionController.shared

    @AppStorage("overview.fontScale.v1") private var fontSize = 1.0
    @AppStorage("overview.language") private var selectedEnglish = false
    @AppStorage("overview.followSystemLanguage") private var followSystemLanguage = true
    @AppStorage("appearance.mode") private var appearanceMode = "system"

    @State private var query = ""
    @State private var searchResults: [SearchResult] = []
    @State private var needsDiskAccess = false
    @State private var dockLockEnabled = DashboardWindow.dockLockEnabled
    @State private var dragging: String?
    /// 不直接观察网络记录器：它每 2 秒更新一次速率，弹窗只关心今天的上传记录。
    @State private var aiUploads: [OverviewUpload] = []

    private var snapshot: SystemSnapshot { monitoring.snapshot }
    private let search = QuickSearch.shared
    private let alerts = ResourceAlerts()

    var body: some View {
        let _ = localizationState.revision
        let stats = AuditThreatStats(audit.incidents)
        let leaks = leaksToday
        let base = AIProtectionVerdict.current(stats, audit: audit, extensions: extensions)
        let verdict = base.tone == .active && leaks > 0
            ? AIProtectionVerdict(tone: .caution, symbol: "exclamationmark.shield.fill", title: base.title, detail: base.detail)
            : base
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                topBar
                hero(verdict, stats, leaks: leaks)
            }
            .background(LinearGradient(colors: [verdict.colors.wash, verdict.colors.wash.opacity(0)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            .hairlineBottom()

            VStack(alignment: .leading, spacing: 12) {
                AIBehaviorSection()
                if !featureModules.isEmpty { featureSection }
                footer
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .background(Lumen.Palette.sunken)
        }
        .frame(width: 392)
        .background(Lumen.Palette.raised)
        .preferredColorScheme(DashboardWindow.preferredColorScheme)
        .onAppear {
            Lumen.scale = resolvedScale
        }
        .onReceive(NetworkActivityRecorder.shared.$programs) { programs in
            let next = OverviewUpload.today(programs)
            if next != aiUploads { aiUploads = next }
        }
        .onChange(of: fontSize) { _, value in
            Lumen.scale = CGFloat(value > 3 ? value / 13 : value)
        }
    }

    private var resolvedScale: CGFloat {
        CGFloat(fontSize > 3 ? fontSize / 13 : fontSize)
    }

    private func open(_ module: DashboardWindow.Module) {
        _ = DashboardWindow.open(module)
    }

    // ---------------------------------------------------------------- 顶栏

    private var topBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Lumen.Palette.active)
            Text("AI Lock")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Lumen.Palette.text)
            Spacer(minLength: 0)
            Button {
                followSystemLanguage = false
                selectedEnglish.toggle()
                NotificationCenter.default.post(name: L10n.changed, object: nil)
            } label: {
                Text(selectedEnglish ? "中" : "EN")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Lumen.Palette.textMuted)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.text("切换语言"))
            IconAction(symbol: appearanceMode == "dark" ? "moon.fill" : "sun.max.fill",
                       help: appearanceMode == "dark" ? "切换到浅色模式" : "切换到深色模式") {
                appearanceMode = appearanceMode == "dark" ? "light" : "dark"
                NSApp.appearance = DashboardWindow.preferredAppearance
                NotificationCenter.default.post(name: .appearanceModeChanged, object: nil)
            }
            IconAction(symbol: "slider.horizontal.3", help: "设置") {
                DashboardWindow.openPreferences()
            }
            IconAction(symbol: "power", help: "退出 AI Lock") {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(.horizontal, 15)
        .frame(height: 40)
    }

    // ---------------------------------------------------------------- 防护结论

    /// 防护在运行时只给今天的三个数字和对应记录；没在运行时照旧说明原因并给修复按钮。
    private func hero(_ verdict: AIProtectionVerdict, _ stats: AuditThreatStats, leaks: Int) -> some View {
        let protecting = audit.active && audit.protection.mode != .off
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                ShieldBadge(symbol: verdict.symbol, ink: verdict.colors.ink)
                if protecting {
                    HStack(alignment: .top, spacing: 22) {
                        heroCount("已拦截", stats.today.blocked, ink: Lumen.Palette.activeInk)
                        heroCount("未拦截", stats.unblockedHighToday, ink: Lumen.Palette.cautionInk)
                        heroCount("数据外泄", leaks, ink: Lumen.Palette.dangerInk)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verdict.title)
                            .font(.system(size: 16 * Lumen.scale, weight: .semibold))
                            .foregroundStyle(Lumen.Palette.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(verdict.detail)
                            .font(.system(size: 11 * Lumen.scale))
                            .foregroundStyle(Lumen.Palette.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                        if let action = verdict.action {
                            Button(action.title, action: action.run)
                                .lumenButton(.primary, compact: true)
                                .disabled(extensions.busy)
                                .padding(.top, 4)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            if audit.active { heroRecords }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 14)
    }

    private func heroCount(_ label: String, _ value: Int, ink: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(String(value))
                .font(.system(size: 28 * Lumen.scale, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(value > 0 ? ink : Lumen.Palette.text)
            Text(L10n.text(label))
                .font(.system(size: 11.5 * Lumen.scale))
                .foregroundStyle(Lumen.Palette.textMuted)
        }
    }

    /// 数据真正发出去的次数。AI 启动的程序大量上传时，弹窗出现前数据已经发出，所以不论怎么回答都算；
    /// 上传命令只算没被拦下的，它们同时也算在「未拦截」里。
    private var leaksToday: Int {
        aiUploads.count + audit.incidents.filter {
            Calendar.current.isDateInToday($0.date) && $0.threat.category == .upload && $0.threat.level == .high && $0.outcome != .blocked
        }.count
    }

    /// 正好是上面三个数字所数的记录：今天被拦下的、没拦住的高危操作，加上 AI 启动的程序大量上传。
    private var heroRecords: some View {
        let incidents = audit.incidents.filter {
            Calendar.current.isDateInToday($0.date) && ($0.outcome == .blocked || $0.threat.level == .high)
        }
        let counted = (incidents.map(HeroRecord.incident) + aiUploads.map(HeroRecord.upload)).sorted { $0.date > $1.date }
        let shown = Array(counted.prefix(3))
        let rest = counted.dropFirst(shown.count)
        return VStack(spacing: 0) {
            if shown.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundStyle(Lumen.Palette.active)
                    Text(L10n.text("今天没有高危操作"))
                        .foregroundStyle(Lumen.Palette.textMuted)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11.5 * Lumen.scale))
                .padding(.horizontal, 12)
                .frame(height: 36)
            } else {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, record in
                    Group {
                        switch record {
                        case .incident(let incident):
                            OverviewIncidentRow(incident: incident) { AIActivityNavigation.showIncident(incident.id) }
                        case .upload(let upload):
                            OverviewUploadRow(upload: upload) { open(.network) }
                        }
                    }
                    .overlay(alignment: .top) { if index > 0 { rowDivider } }
                }
                if !rest.isEmpty {
                    Button { open(rest.contains(where: \.isIncident) ? .files : .network) } label: {
                        HStack(spacing: 2) {
                            Text(L10n.format("还有 %{0} 条", arguments: [String(rest.count)]))
                            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 10.5 * Lumen.scale))
                        .foregroundStyle(Lumen.Palette.textMuted)
                        .padding(.leading, 34)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .overlay(alignment: .top) { rowDivider }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .lumenPanel(radius: 10)
    }

    private var rowDivider: some View {
        Rectangle().fill(Lumen.Palette.hairlineSoft).frame(height: 1).padding(.leading, 34)
    }

    private func sectionHeader<Trailing: View>(_ title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack {
            Text(L10n.text(title))
                .font(.system(size: 11.5 * Lumen.scale, weight: .semibold))
                .foregroundStyle(Lumen.Palette.text)
            Spacer(minLength: 0)
            trailing()
        }
        .padding(.horizontal, 2)
    }

    // ---------------------------------------------------------------- 功能

    private var featureSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader("功能") { EmptyView() }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 2), spacing: 8) {
                ForEach(featureModules, id: \.rawValue) { module in
                    FeatureCard(
                        module: module,
                        status: featureStatus(module),
                        isOn: switchState(module),
                        badge: module == .files ? nil : badgeCenter.badges[module.rawValue],
                        action: { handleTap(module) }
                    )
                    .onDrag {
                        dragging = module.rawValue
                        return NSItemProvider(object: module.rawValue as NSString)
                    }
                    .onDrop(of: [.text], delegate: ModuleDropDelegate(
                        target: module.rawValue,
                        dragging: $dragging,
                        order: orderedModuleIDs,
                        commit: { AppSettings.shared.orderedModuleIDs = $0 }
                    ))
                }
            }
        }
    }

    private func handleTap(_ module: DashboardWindow.Module) {
        switch module {
        case .dockLock:
            dockLockEnabled = DashboardWindow.toggleDockLock()
        case .menuBarOrganizer:
            organizer.toggleEnabled()
        default:
            open(module)
        }
    }

    private func switchState(_ module: DashboardWindow.Module) -> Bool? {
        switch module {
        case .dockLock: return dockLockEnabled
        case .menuBarOrganizer: return organizer.enabled
        default: return nil
        }
    }

    private func featureStatus(_ module: DashboardWindow.Module) -> (text: String, tone: PillTone) {
        switch module {
        case .files:
            if !audit.active { return ("未运行", .danger) }
            return audit.protection.mode == .off ? ("防护已关闭", .caution) : ("防护中", .active)
        case .network:
            return NetworkActivityRecorder.shared.paused ? ("已暂停记录", .caution) : ("正在记录", .active)
        case .dockLock:
            return dockLockEnabled ? ("已开启", .active) : ("未开启", .neutral)
        case .menuBarOrganizer:
            return organizer.enabled ? ("已开启", .active) : ("未开启", .neutral)
        default:
            return ("", .neutral)
        }
    }

    private var orderedModuleIDs: [String] {
        let known = Set(ModuleCatalog.all.map(\.rawValue))
        var result = AppSettings.shared.orderedModuleIDs.filter { known.contains($0) }
        for module in ModuleCatalog.all where !result.contains(module.rawValue) {
            result.append(module.rawValue)
        }
        return result
    }

    /// 设置已在顶栏，不再占一张卡片。
    private var featureModules: [DashboardWindow.Module] {
        let byID = Dictionary(uniqueKeysWithValues: ModuleCatalog.all.map { ($0.rawValue, $0) })
        return orderedModuleIDs.compactMap { byID[$0] }.filter { $0 != .preferences }
    }

    // ---------------------------------------------------------------- 搜索与资源

    private var footer: some View {
        VStack(spacing: 8) {
            if !query.isEmpty { searchResultsSection }
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Lumen.Palette.textFaint)
                TextField(L10n.text("搜索应用、文件或快捷操作"), text: $query)
                    .textFieldStyle(.plain)
                    .font(Lumen.Typo.dense())
                    .onChange(of: query) { _, value in
                        search.search(value) { results in
                            searchResults = results
                            needsDiskAccess = search.requiresFullDiskAccess
                        }
                    }
                    .onSubmit {
                        if let first = searchResults.first { search.open(first); query = ""; searchResults = [] }
                    }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .lumenPanel(radius: 8)
            resourceLine
        }
    }

    private var searchResultsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            if needsDiskAccess {
                Button(action: SearchDiskAccess.openSettings) {
                    Label(L10n.text("文件访问被系统拦截，点此授权"), systemImage: "externaldrive.badge.exclamationmark")
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.cautionInk)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
            }
            ForEach(searchResults.prefix(5)) { result in
                Button {
                    search.open(result)
                    search.cancel()
                    query = ""
                    searchResults = []
                } label: {
                    HStack(spacing: 8) {
                        Image(nsImage: result.icon)
                            .resizable().scaledToFit().frame(width: 20, height: 20)
                        Text(L10n.text(result.title))
                            .font(Lumen.Typo.dense())
                            .foregroundStyle(Lumen.Palette.text)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(L10n.text(result.typeLabel))
                            .font(Lumen.Typo.caption())
                            .foregroundStyle(Lumen.Palette.textFaint)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .lumenPanel(radius: 8)
    }

    private var resourceLine: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                metric("处理器", String(format: "%.0f%%", snapshot.cpuUsage * 100), warning: snapshot.cpuUsage * 100 >= alerts.threshold(for: .cpu))
                metric("内存", String(format: "%.0f%%", memoryFraction * 100), warning: memoryAlert)
                metric("磁盘", String(format: "%.0f%%", diskFraction * 100), warning: diskLow)
                networkMetric
                Spacer(minLength: 0)
            }
            if let otherAlerts {
                Text(otherAlerts).foregroundStyle(Lumen.Palette.cautionInk)
            }
        }
        .font(.system(size: 10, weight: .medium))
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, 2)
    }

    private func metric(_ title: String, _ value: String, warning: Bool) -> some View {
        HStack(spacing: 3) {
            Text(L10n.text(title)).foregroundStyle(Lumen.Palette.textFaint)
            Text(value).monospacedDigit().foregroundStyle(warning ? Lumen.Palette.danger : Lumen.Palette.textMuted)
        }
    }

    private var networkMetric: some View {
        let down = UnitFormat.rateParts(Double(snapshot.networkDownload))
        let up = UnitFormat.rateParts(Double(snapshot.networkUpload))
        let warning = Double(max(snapshot.networkDownload, snapshot.networkUpload)) >= alerts.threshold(for: .network) * 1_000_000
        return HStack(spacing: 3) {
            Text(L10n.text("网络")).foregroundStyle(Lumen.Palette.textFaint)
            Text("↓\(down.value) \(down.unit) ↑\(up.value) \(up.unit)")
                .monospacedDigit()
                .foregroundStyle(warning ? Lumen.Palette.danger : Lumen.Palette.textMuted)
        }
    }

    /// 底部读数之外的预警（摄像头、麦克风、电池等）。
    private var otherAlerts: String? {
        let names = alerts.evaluate(snapshot).compactMap { metric -> String? in
            switch metric {
            case .swap: return L10n.text("交换空间")
            case .battery: return L10n.text("电池")
            case .thermal: return L10n.text("温度")
            case .camera: return L10n.text("摄像头")
            case .microphone: return L10n.text("麦克风")
            case .cpu, .memory, .disk, .network: return nil
            }
        }
        return names.isEmpty ? nil : L10n.text("留意：") + names.joined(separator: L10n.isEnglish ? ", " : "、")
    }

    private var memoryFraction: Double {
        snapshot.memoryTotal > 0 ? Double(snapshot.memoryUsed) / Double(snapshot.memoryTotal) : 0
    }
    private var diskFraction: Double {
        snapshot.diskTotal > 0 ? Double(snapshot.diskUsed) / Double(snapshot.diskTotal) : 0
    }
    private var memoryAlert: Bool {
        snapshot.memoryTotal > 0 && memoryFraction * 100 >= alerts.threshold(for: .memory)
    }
    private var diskLow: Bool {
        let free = snapshot.diskTotal > snapshot.diskUsed ? snapshot.diskTotal - snapshot.diskUsed : 0
        guard snapshot.diskTotal > 0 else { return false }
        return Double(free) / Double(snapshot.diskTotal) * 100 <= alerts.threshold(for: .diskFreePercent)
    }
}

// ============================================================================
// MARK: - 盾牌徽章
// ============================================================================

private struct ShieldBadge: View {
    let symbol: String
    let ink: Color

    var body: some View {
        ZStack {
            Circle().fill(ink.opacity(0.08)).frame(width: 78, height: 78)
            Circle().fill(ink.opacity(0.14)).frame(width: 64, height: 64)
            Circle()
                .fill(LinearGradient(colors: [ink.opacity(0.78), ink], startPoint: .top, endPoint: .bottom))
                .frame(width: 50, height: 50)
                .shadow(color: ink.opacity(0.35), radius: 6, y: 2)
            Image(systemName: symbol)
                .font(.system(size: 23, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: 78, height: 78)
    }
}

// ============================================================================
// MARK: - 最近危险操作行
// ============================================================================

private struct OverviewIncidentRow: View {
    let incident: AuditThreatIncident
    let action: () -> Void
    @State private var hovering = false

    private var time: String {
        let locale = Locale(identifier: L10n.isEnglish ? "en_US" : "zh_CN")
        return Calendar.current.isDateInToday(incident.date)
            ? incident.date.formatted(.dateTime.hour().minute().locale(locale))
            : incident.date.formatted(.dateTime.month(.defaultDigits).day().locale(locale))
    }

    var body: some View {
        let high = incident.threat.level == .high
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: high ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(high ? Lumen.Palette.danger : Lumen.Palette.caution)
                    .frame(width: 16)
                HStack(spacing: 4) {
                    Text(incident.tool)
                        .fontWeight(.semibold)
                        .fixedSize()
                    Text(L10n.text(incident.threat.title))
                        .truncationMode(.tail)
                }
                .font(.system(size: 11.5 * Lumen.scale))
                .foregroundStyle(Lumen.Palette.text)
                .lineLimit(1)
                Spacer(minLength: 4)
                Pill(incident.records[0].outcomeTitle, tone: incident.outcomeTone)
                Text(time)
                    .font(Lumen.Typo.mono(10))
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .fixedSize()
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(hovering ? Lumen.Palette.fill : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(L10n.text(incident.threat.risk))
    }
}

/// 今天 AI 启动的程序的一次大量上传。
private struct OverviewUpload: Equatable, Identifiable {
    let id: UUID
    let date: Date
    let tool: String
    let program: String
    let bytes: Int64
    let outcome: String

    /// 只有 AI 启动的程序会被询问；「仅记录」是普通程序，或 AI 工具自己和它的服务通信。
    static func today(_ programs: [NetworkProgram]) -> [OverviewUpload] {
        let today = Calendar.current.startOfDay(for: Date())
        return programs.flatMap { program in
            program.bursts.filter { $0.date >= today && $0.outcome != "仅记录" }.map {
                OverviewUpload(id: $0.id, date: $0.date, tool: program.aiTool ?? "AI", program: program.name, bytes: $0.bytes, outcome: $0.outcome)
            }
        }
        .sorted { $0.date > $1.date }
    }
}

private enum HeroRecord: Identifiable {
    case incident(AuditThreatIncident)
    case upload(OverviewUpload)

    var id: UUID {
        switch self {
        case .incident(let incident): return incident.id
        case .upload(let upload): return upload.id
        }
    }
    var date: Date {
        switch self {
        case .incident(let incident): return incident.date
        case .upload(let upload): return upload.date
        }
    }
    var isIncident: Bool {
        if case .incident = self { return true }
        return false
    }
}

private struct OverviewUploadRow: View {
    let upload: OverviewUpload
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "icloud.and.arrow.up.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Lumen.Palette.danger)
                    .frame(width: 16)
                HStack(spacing: 4) {
                    Text(upload.tool)
                        .fontWeight(.semibold)
                        .fixedSize()
                    Text(L10n.format("让 %{0} 上传了 %{1}", arguments: [upload.program, UnitFormat.bytes(UInt64(max(0, upload.bytes)))]))
                        .truncationMode(.tail)
                }
                .font(.system(size: 11.5 * Lumen.scale))
                .foregroundStyle(Lumen.Palette.text)
                .lineLimit(1)
                Spacer(minLength: 4)
                Pill(upload.outcome, tone: upload.outcome == "你已拦截" ? .active : .caution)
                Text(upload.date.formatted(.dateTime.hour().minute().locale(Locale(identifier: L10n.isEnglish ? "en_US" : "zh_CN"))))
                    .font(Lumen.Typo.mono(10))
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .fixedSize()
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(hovering ? Lumen.Palette.fill : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(L10n.text("AI 启动的程序短时间内上传了大量数据。提醒出现时这些数据已经发出，拦截只能阻止它继续上传。"))
    }
}

// ============================================================================
// MARK: - AI 行为
// ============================================================================

/// 今天各类行为的次数，加最近 3 条。点类别或记录打开「全部记录 › AI 行为」；弹窗打开后高度固定，不在里面展开。
private struct AIBehaviorSection: View {
    @ObservedObject private var log = AIBehaviorLog.shared
    @ObservedObject private var hooks = AgentHookManager.shared

    var body: some View {
        let events = log.events
        let counts = Dictionary(grouping: events, by: \.kind).mapValues(\.count)
        let recent = Array(events.prefix(3))
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.text("AI 行为"))
                    .font(.system(size: 11.5 * Lumen.scale, weight: .semibold))
                    .foregroundStyle(Lumen.Palette.text)
                Spacer(minLength: 0)
                Text(L10n.text("今天"))
                    .font(.system(size: 10.5 * Lumen.scale))
                    .foregroundStyle(Lumen.Palette.textFaint)
            }
            .padding(.horizontal, 2)
            VStack(spacing: 0) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 2) {
                    ForEach(AIBehaviorKind.allCases) { kind in
                        BehaviorTile(kind: kind, count: counts[kind] ?? 0) { AIActivityNavigation.showBehavior(kind) }
                    }
                }
                .padding(6)
                VStack(spacing: 0) {
                    if recent.isEmpty {
                        Text(L10n.text(hooks.detected.contains(where: { hooks.isConnected($0) })
                                       ? "今天 AI 还没有操作" : "接入 AI 工具后，这里会记录它读写了哪些文件、运行了哪些命令"))
                            .font(.system(size: 11 * Lumen.scale))
                            .foregroundStyle(Lumen.Palette.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                    } else {
                        ForEach(Array(recent.enumerated()), id: \.element.id) { index, event in
                            BehaviorRow(event: event) { AIActivityNavigation.showBehavior(nil, focus: event.id) }
                                .overlay(alignment: .top) { if index > 0 { divider.padding(.leading, 34) } }
                        }
                        if events.count > recent.count {
                            Button { AIActivityNavigation.showBehavior(nil) } label: {
                                HStack(spacing: 2) {
                                    Text(L10n.format("查看全部 %{0} 条", arguments: [String(events.count)]))
                                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                                    Spacer(minLength: 0)
                                }
                                .font(.system(size: 10.5 * Lumen.scale))
                                .foregroundStyle(Lumen.Palette.textMuted)
                                .padding(.leading, 34)
                                .frame(height: 26)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .overlay(alignment: .top) { divider.padding(.leading, 34) }
                        }
                    }
                }
                .overlay(alignment: .top) { divider }
                AgentHookConnectPrompt(compact: true)
                    .overlay(alignment: .top) { divider }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .lumenPanel(radius: 10)
        }
        .onAppear { log.acquire("overview") }
        .onDisappear { log.release("overview") }
    }

    private var divider: some View {
        Rectangle().fill(Lumen.Palette.hairlineSoft).frame(height: 1)
    }
}

private struct BehaviorTile: View {
    let kind: AIBehaviorKind
    let count: Int
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: kind.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(count > 0 ? kind.ink : Lumen.Palette.textGhost)
                    .frame(width: 24, height: 24)
                    .background(count > 0 ? kind.wash : Lumen.Palette.fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 0) {
                    Text(String(count))
                        .font(.system(size: 14 * Lumen.scale, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(count > 0 ? (kind == .upload ? Lumen.Palette.cautionInk : Lumen.Palette.text) : Lumen.Palette.textFaint)
                    Text(L10n.text(kind.title))
                        .font(.system(size: 10 * Lumen.scale))
                        .foregroundStyle(Lumen.Palette.textMuted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(hovering ? Lumen.Palette.fill : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(L10n.text("查看明细"))
    }
}

private struct BehaviorRow: View {
    let event: AIBehaviorEvent
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: event.kind.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(event.kind.ink)
                    .frame(width: 16)
                Text(event.tool)
                    .fontWeight(.semibold)
                    .fixedSize()
                Text(event.shortSubject)
                    .foregroundStyle(Lumen.Palette.textMuted)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if !event.outcome.isEmpty { Pill(event.outcome, tone: event.outcomeTone) }
                Text(event.date.formatted(.dateTime.hour().minute().locale(Locale(identifier: L10n.isEnglish ? "en_US" : "zh_CN"))))
                    .font(Lumen.Typo.mono(10))
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .fixedSize()
            }
            .font(.system(size: 11.5 * Lumen.scale))
            .foregroundStyle(Lumen.Palette.text)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(hovering ? Lumen.Palette.fill : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(L10n.text(event.kind.title) + (L10n.isEnglish ? ": " : "：") + event.subject)
    }
}

// ============================================================================
// MARK: - 功能卡片
// ============================================================================

private struct FeatureCard: View {
    let module: DashboardWindow.Module
    let status: (text: String, tone: PillTone)
    /// 非 nil 时卡片是开关，点一下切换；nil 时点一下打开对应页面。
    let isOn: Bool?
    let badge: String?
    let action: () -> Void

    @State private var hovering = false

    private var colors: (ink: Color, wash: Color) {
        switch status.tone {
        case .active: return (Lumen.Palette.activeInk, Lumen.Palette.activeWash)
        case .caution: return (Lumen.Palette.cautionInk, Lumen.Palette.cautionWash)
        case .danger: return (Lumen.Palette.dangerInk, Lumen.Palette.dangerWash)
        case .neutral: return (Lumen.Palette.textMuted, Lumen.Palette.fill)
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: ModuleCatalog.symbol(module))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(colors.ink)
                    .frame(width: 30, height: 30)
                    .background(colors.wash, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text(ModuleCatalog.shortTitle(module)))
                        .font(.system(size: 12 * Lumen.scale, weight: .medium))
                        .foregroundStyle(Lumen.Palette.text)
                    Text(L10n.text(status.text))
                        .font(.system(size: 10 * Lumen.scale))
                        .foregroundStyle(status.tone == .neutral ? Lumen.Palette.textFaint : colors.ink)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                Spacer(minLength: 0)
                if let isOn {
                    MiniSwitch(isOn: isOn)
                } else {
                    if let badge {
                        MonoText(text: badge, size: 9, color: Lumen.Palette.textFaint)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Lumen.Palette.textGhost)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(hovering ? Lumen.Palette.fill : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .lumenPanel(radius: 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(L10n.text(module.displayTitle))
    }
}

/// 只做显示的小开关；点击由整张卡片处理，避免开关和卡片各响应一次。
private struct MiniSwitch: View {
    let isOn: Bool

    var body: some View {
        Capsule()
            .fill(isOn ? Lumen.Palette.active : Lumen.Palette.hairlineHard)
            .frame(width: 26, height: 15)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle()
                    .fill(.white)
                    .frame(width: 11, height: 11)
                    .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
                    .padding(2)
            }
            .animation(.easeOut(duration: 0.15), value: isOn)
    }
}

// ============================================================================
// MARK: - 拖拽排序
// ============================================================================

private struct ModuleDropDelegate: DropDelegate {
    let target: String
    @Binding var dragging: String?
    let order: [String]
    let commit: ([String]) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != target,
              let from = order.firstIndex(of: dragging),
              let to = order.firstIndex(of: target) else { return }
        var updated = order
        updated.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        commit(updated)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }
}

struct AuditSummaryCard: View {
    @ObservedObject private var audit = AuditExtensionClient.shared

    var body: some View {
        let stats = AuditThreatStats(audit.incidents)
        let protecting = audit.active && audit.protection.mode != .off
        Button {
            _ = DashboardWindow.open(.files)
        } label: {
            VStack(spacing: 9) {
                HStack {
                    Label(L10n.text("AI 活动"), systemImage: "sparkles.rectangle.stack")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    StatusDot(tone: protecting ? .active : (audit.active ? .caution : .danger), size: 6)
                    Text(L10n.text(protecting ? "防护中" : (audit.active ? "防护已关闭" : "未运行")))
                    Image(systemName: "chevron.right")
                }
                HStack(spacing: 4) {
                    count("今日危险操作", stats.today.total, Lumen.Palette.dangerInk)
                    count("今日已拦截", stats.today.blocked, Lumen.Palette.activeInk)
                    count("今日已放行", stats.today.allowed, Lumen.Palette.cautionInk)
                    count("近 7 天", stats.week.total, Lumen.Palette.text)
                }
                if !stats.tools.isEmpty {
                    HStack(spacing: 8) {
                        Text(L10n.text("AI 风险来源"))
                            .foregroundStyle(Lumen.Palette.textMuted)
                        ForEach(stats.tools.prefix(3), id: \.name) { tool in
                            Text("\(tool.name) · \(tool.count)")
                                .foregroundStyle(Lumen.Palette.cautionInk)
                                .lineLimit(1)
                        }
                    }
                    .font(.system(size: 10, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(Lumen.Palette.text)
            .padding(10)
            .lumenPanel(radius: 8, fill: Lumen.Palette.sunken)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func count(_ title: String, _ value: Int, _ tone: Color) -> some View {
        VStack(spacing: 3) {
            Text(String(value)).font(.system(size: 16, weight: .semibold)).monospacedDigit()
                .foregroundStyle(value > 0 ? tone : Lumen.Palette.text)
            Text(L10n.text(title)).foregroundStyle(Lumen.Palette.textMuted)
                .lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity)
    }
}
