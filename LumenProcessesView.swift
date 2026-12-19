import AppKit
import Darwin
import SwiftUI

// ============================================================================
//  AI 进程
//  通用的资源占用交给系统的活动监视器；这里默认只列 AI 进程树和未正式签名的程序，
//  身份信息全部来自审计扩展，扩展未连接时不展示进程表。
// ============================================================================

@MainActor
final class ProcessesModel: ObservableObject {
    @Published private(set) var entries: [MonitoredProcess] = []
    @Published private(set) var status: String = "正在读取进程…"
    @Published var search = ""
    @Published var scope: Scope = .attention
    @Published var sortKey: ProcessSort = .cpu
    @Published var ascending = false
    @Published var selection: pid_t?
    @Published var busyClosing = false

    enum Scope: String, CaseIterable {
        case attention, all
        var title: String { self == .attention ? "需关注" : "全部" }
    }

    enum ProcessSort: String, CaseIterable {
        case cpu, memory, network
        var title: String {
            switch self {
            case .cpu: return "处理器"
            case .memory: return "内存"
            case .network: return "网络"
            }
        }
    }

    private let monitor = ProcessMonitor()
    private let netMonitor = ProcessNetworkMonitor()
    private var timer: Timer?
    private var generation = 0
    private var sampling = false
    private let queue = DispatchQueue(label: "com.laogu.ailock.process-page", qos: .utility)
    private let telemetry = ProcessTelemetryClient.shared
    var telemetryStatus: String { telemetry.status }
    var telemetryConnected: Bool { telemetry.connected && telemetry.snapshot != nil }
    var aiAttributedCount: Int { entries.filter { $0.identity?.isAttributedToAI == true }.count }
    var attentionCount: Int { entries.filter(\.needsAttention).count }

    // ---------------------------------------------------------------- 生命周期

    func start() {
        stop()
        netMonitor.start()
        telemetry.acquire("processes")
        refresh()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        generation += 1
        timer?.invalidate()
        timer = nil
        netMonitor.stop()
        telemetry.release("processes")
        sampling = false
    }

    // ---------------------------------------------------------------- 采样

    func refresh() {
        guard telemetryConnected else {
            ModuleBadgeCenter.shared.report(.processes, nil)
            return
        }
        guard !sampling else { return }
        sampling = true
        let request = generation
        let processMonitor = monitor
        let processNetworkMonitor = netMonitor
        // The extension snapshot is read on the main actor and merged off it; rows match by PID and start time.
        let descriptors = telemetry.snapshot?.processes ?? []
        let portsFromExtension = telemetry.snapshot?.portsScannedAt != nil
        queue.async { [weak self, processMonitor, processNetworkMonitor] in
            var result = processMonitor.sample()
            var portFailure: String?
            var ports: [pid_t: [Int]] = [:]
            if !portsFromExtension {
                do {
                    ports = try NetworkObservationService.shared.observation(maxAge: 15).listeningPorts(for: result)
                } catch {
                    portFailure = error.localizedDescription
                }
            }
            let byPID = Dictionary(descriptors.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
            let rates = processNetworkMonitor.currentRates()
            for index in result.indices {
                let pid = result[index].pid
                if let descriptor = byPID[pid], let start = result[index].startTime,
                   abs(descriptor.start - Int64((start.timeIntervalSince1970 * 1_000_000).rounded())) <= 1_000 {
                    result[index].identity = descriptor
                    if portsFromExtension { result[index].ports = descriptor.listeningPorts ?? [] }
                    if result[index].executablePath.isEmpty, !descriptor.executable.isEmpty {
                        result[index] = MonitoredProcess(pid: pid, name: result[index].name, executablePath: descriptor.executable,
                                                         cpuPercent: result[index].cpuPercent, memoryBytes: result[index].memoryBytes,
                                                         startTime: result[index].startTime, isProtected: result[index].isProtected,
                                                         userID: result[index].userID, ports: result[index].ports, identity: descriptor)
                    }
                }
                if !portsFromExtension { result[index].ports = ports[pid] ?? [] }
                if let rate = rates[pid] {
                    result[index].networkDown = rate.down
                    result[index].networkUp = rate.up
                }
            }
            let updated = result
            let failure = portFailure
            DispatchQueue.main.async { [weak self] in
                guard let self, request == self.generation else { return }
                self.sampling = false
                self.entries = updated
                self.reportBadge()
                if !self.busyClosing {
                    self.status = UnitFormat.joined([
                        L10n.format("%{0} 个可见进程", arguments: [String(describing: updated.count)]),
                        failure.map { L10n.format("端口采样失败：%{0}", arguments: [String(describing: $0)]) } ?? ""
                    ])
                }
            }
        }
    }

    private func reportBadge() {
        ModuleBadgeCenter.shared.report(.processes, attentionCount)
    }

    // ---------------------------------------------------------------- 过滤排序

    var visible: [MonitoredProcess] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped = scope == .all ? entries : entries.filter(\.needsAttention)
        let filtered = query.isEmpty ? scoped : scoped.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.executablePath.localizedCaseInsensitiveContains(query)
                || $0.ports.contains { String($0).contains(query) }
                || ($0.identity.map { [$0.signingID ?? "", $0.teamID ?? "", ($0.lineage ?? []).joined(separator: " ")].joined(separator: " ") }?
                    .localizedCaseInsensitiveContains(query) ?? false)
        }
        switch sortKey {
        case .cpu:
            return filtered.sorted { ascending ? $0.cpuPercent < $1.cpuPercent : $0.cpuPercent > $1.cpuPercent }
        case .memory:
            return filtered.sorted { ascending ? $0.memoryBytes < $1.memoryBytes : $0.memoryBytes > $1.memoryBytes }
        case .network:
            return filtered.sorted {
                let left = $0.networkDown + $0.networkUp
                let right = $1.networkDown + $1.networkUp
                return ascending ? left < right : left > right
            }
        }
    }

    var selected: MonitoredProcess? {
        guard let selection else { return nil }
        return entries.first { $0.pid == selection }
    }

    var cpuTotal: Double { entries.reduce(0) { $0 + $1.cpuPercent } }
    var memoryTotal: UInt64 { entries.reduce(0) { $0 + $1.memoryBytes } }

    // ---------------------------------------------------------------- 操作

    func terminateSelected() {
        guard let process = selected, ProcessMonitor.canSignal(process) else {
            status = "进程身份已改变、已结束或受到保护，请刷新后重试。"
            return
        }
        guard let app = NSRunningApplication(processIdentifier: process.pid) else {
            status = "无法向该进程发送正常退出请求；可能是后台进程或进程已结束。"
            return
        }
        if app.terminate() {
            status = "已向 \(process.name) 发送正常退出请求。"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refresh() }
        } else {
            status = "正常退出请求未被接受。若确需结束，请单独确认强制结束。"
        }
    }

    /// 强制结束前必须再次核对进程身份，避免 PID 复用导致误杀。
    func confirmForceTerminate() {
        guard let process = selected, ProcessMonitor.canSignal(process) else {
            status = "进程身份已改变、已结束或受到保护，请刷新后重试。"
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L10n.format("强制结束 %{0}？", arguments: [String(describing: process.name)])
        alert.informativeText = L10n.format(
            "PID %{0} 将被立即终止。未保存的数据可能丢失；系统服务或其他用户进程也可能无法由当前用户结束。",
            arguments: [String(describing: process.pid)])
        alert.addButton(withTitle: L10n.text("取消"))
        alert.addButton(withTitle: L10n.text("强制结束"))
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            guard ProcessMonitor.canSignal(process) else {
                self?.status = "进程身份已改变、已结束或受到保护，未发送信号。"
                return
            }
            guard kill(process.pid, SIGKILL) == 0 else {
                self?.status = "强制结束失败：\(String(cString: strerror(errno)))"
                return
            }
            self?.status = "已向 \(process.name)（PID \(process.pid)）发送强制终止信号。"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self?.refresh() }
        }
    }

    /// 批量结束：先列出清单让用户确认，再请求终止、3 秒后强制结束残留。
    func requestCloseUserProcesses() {
        guard !busyClosing else { return }
        busyClosing = true
        status = "正在读取将关闭的进程…"
        queue.async { [weak self] in
            let targets = ProcessBulkCloser.targets(in: ProcessMonitor().sample())
            DispatchQueue.main.async { [weak self] in
                self?.confirmClose(targets)
            }
        }
    }

    private func confirmClose(_ targets: [MonitoredProcess]) {
        guard !targets.isEmpty else {
            busyClosing = false
            status = "没有可关闭的非系统进程。"
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L10n.format("关闭这 %{0} 个非系统进程？", arguments: [String(describing: targets.count)])
        alert.informativeText = L10n.text("将关闭下列当前账户的应用、后台进程、辅助进程及命令行任务。请先保存工作，未保存的数据可能丢失。先请求终止，3 秒后强制结束仍在运行的进程。系统进程、其他账户进程及 AI Lock 自身会保留；部分服务可能自动重启。只关闭本次清单中的进程。")
        alert.accessoryView = Self.listView(targets.map(describe).joined(separator: "\n\n"))
        alert.addButton(withTitle: L10n.text("取消"))
        alert.addButton(withTitle: L10n.text("确认关闭"))
        alert.buttons.last?.hasDestructiveAction = true
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) else {
            busyClosing = false
            return
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .alertSecondButtonReturn else {
                self.busyClosing = false
                self.status = "已取消，未关闭任何进程。"
                return
            }
            self.closeUserProcesses(targets)
        }
    }

    private func closeUserProcesses(_ targets: [MonitoredProcess]) {
        status = "正在关闭 \(targets.count) 个非系统进程…"
        netMonitor.stop()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let results = ProcessBulkCloser.close(targets)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.busyClosing = false
                if self.timer != nil { self.netMonitor.start() }
                self.refresh()
                let closed = results.filter { $0.exited }.count
                let summary = "已结束 \(closed) 个，未关闭或无法核实 \(results.count - closed) 个。"
                self.status = summary
                let alert = NSAlert()
                alert.messageText = L10n.text("进程关闭结果")
                alert.informativeText = L10n.text(summary + L10n.text(" 系统可能重新启动部分后台服务。"))
                alert.accessoryView = Self.listView(results.map {
                    "\($0.message) · \(self.describe($0.process))"
                }.joined(separator: "\n\n"))
                alert.addButton(withTitle: L10n.text("完成"))
                if let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
                    alert.beginSheetModal(for: window)
                }
            }
        }
    }

    private func describe(_ process: MonitoredProcess) -> String {
        let appName = NSRunningApplication(processIdentifier: process.pid)?.localizedName
        let name = appName.map { $0 == process.name ? $0 : "\($0) · \(process.name)" } ?? process.name
        return "\(name)  ·  PID \(process.pid)\n\(process.executablePath)"
    }

    static func listView(_ content: String) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.font = .systemFont(ofSize: 12)
        text.textContainerInset = NSSize(width: 8, height: 8)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: scroll.bounds.width, height: .greatestFiniteMagnitude)
        text.string = content
        scroll.documentView = text
        return scroll
    }

    func revealInFinder() {
        guard let process = selected, !process.executablePath.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: process.executablePath)])
    }
}

// ============================================================================
// MARK: - 视图
// ============================================================================

struct LumenProcessesView: View {
    @ObservedObject private var localizationState = LumenLanguageState.shared
    @ObservedObject private var telemetry = ProcessTelemetryClient.shared
    @ObservedObject private var extensions = SystemExtensionController.shared
    @StateObject private var model = ProcessesModel()

    private static let columns: [ColumnSpec] = [
        .flex("进程", min: 150, ideal: 190),
        .fixed("PID", 66, alignment: .trailing, numeric: true),
        .fixed("处理器", 78, alignment: .trailing, numeric: true),
        .fixed("内存", 92, alignment: .trailing, numeric: true),
        .fixed("网络", 128, alignment: .trailing, numeric: true),
        .flex("端口", min: 100, ideal: 130),
        .flex("身份", min: 130, ideal: 170),
        .flex("可执行文件", min: 160, ideal: 300),
        .fixed("状态", 76)
    ]

    var body: some View {
        let _ = localizationState.revision
        ModulePage(
            module: .processes,
            subtitle: subtitle,
            trailing: { headerActions },
            footer: { footer },
            content: {
                if model.telemetryConnected { table } else { unavailable }
            }
        )
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .onChange(of: model.telemetryConnected) { _, connected in
            if connected { model.refresh() } else { ModuleBadgeCenter.shared.report(.processes, nil) }
        }
        .moduleActivity(module: .processes,
                        onResume: { model.start() },
                        onSuspend: { model.stop() })
    }

    private var subtitle: String {
        guard model.telemetryConnected else { return L10n.text("需要审计扩展才能识别 AI 进程") }
        return UnitFormat.joined([
            L10n.text(model.status),
            L10n.text(telemetry.status),
            L10n.format("已按%{0} · %{1}排序", arguments: [
                L10n.text(model.sortKey.title),
                L10n.text(model.ascending ? "升序" : "降序")
            ])
        ])
    }

    @ViewBuilder
    private var headerActions: some View {
        Button(L10n.text("结束所选")) { model.terminateSelected() }
            .lumenButton(.secondary, icon: "xmark.octagon")
            .disabled(model.selected == nil || model.selected?.isProtected == true)
        Button(L10n.text("关闭非系统进程")) { model.requestCloseUserProcesses() }
            .lumenButton(.secondary, icon: "power")
            .disabled(model.busyClosing)
    }

    @ViewBuilder
    private var unavailable: some View {
        if telemetry.connecting || telemetry.connected {
            EmptyState(symbol: "hourglass", title: "正在连接审计扩展…", detail: telemetry.connected ? telemetry.status : nil)
        } else {
            VStack(spacing: Lumen.Metrics.s3) {
                Image(systemName: "cpu")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(Lumen.Palette.textGhost)
                Text(L10n.text("需要审计扩展"))
                    .font(Lumen.Typo.heading())
                    .foregroundStyle(Lumen.Palette.textMuted)
                Text(L10n.text("这一页列出 AI 启动的进程和未正式签名的程序，以及它们的签名身份与派生链，这些信息都来自审计扩展。查看一般进程的处理器、内存和能耗，请用系统自带的活动监视器。"))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                HStack(spacing: Lumen.Metrics.s2) {
                    Button(L10n.text("安装 / 更新审计扩展")) { extensions.activateAudit() }
                        .lumenButton(.primary, compact: true)
                        .disabled(extensions.busy)
                    Button(L10n.text("打开活动监视器")) { Self.openActivityMonitor() }
                        .lumenButton(.secondary, compact: true)
                }
                .padding(.top, 2)
                if extensions.status != "尚未查询系统扩展" {
                    Text(L10n.text(extensions.status))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textFaint)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(Lumen.Metrics.s8)
        }
    }

    private static func openActivityMonitor() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    private var toolbar: some View {
        ModuleToolbar {
            SearchBox(placeholder: "进程 / 路径 / 端口", text: $model.search, width: 220)
            SegmentedBar(options: ProcessesModel.Scope.allCases.map { ($0.title, $0) }, selection: $model.scope)
                .help(L10n.text("「需关注」只列出 AI 进程树中的进程，以及未签名或 ad-hoc 签名的程序。"))
            SegmentedBar(
                options: ProcessesModel.ProcessSort.allCases.map { ($0.title, $0) },
                selection: Binding(
                    get: { model.sortKey },
                    set: { newValue in
                        if model.sortKey == newValue { model.ascending.toggle() } else { model.sortKey = newValue; model.ascending = false }
                    }
                )
            )
            Spacer(minLength: 8)
            if let selected = model.selected {
                Text(L10n.format("已选 %{0}", arguments: [selected.name]))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textFaint)
            }
            IconAction(symbol: "arrow.clockwise", help: "立即刷新") { model.refresh() }
        }
    }

    private var table: some View {
        VStack(spacing: 0) {
            toolbar
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: 0) {
                    GridHeaderRow(columns: Self.columns)
                    ForEach(model.visible) { process in
                        ProcessRow(
                            process: process,
                            columns: Self.columns,
                            selected: model.selection == process.pid,
                            onSelect: { model.selection = process.pid },
                            onOpen: { model.revealInFinder() },
                            onTerminate: { model.selection = process.pid; model.terminateSelected() },
                            onForce: { model.selection = process.pid; model.confirmForceTerminate() }
                        )
                    }
                    if model.visible.isEmpty {
                        Group {
                            if model.entries.isEmpty {
                                EmptyState(symbol: "cpu", title: "正在读取进程…")
                            } else if model.scope == .attention {
                                EmptyState(symbol: "checkmark.shield",
                                           title: model.search.isEmpty ? "没有需关注的进程" : "没有匹配的进程",
                                           detail: "「需关注」只列出 AI 进程树中的进程，以及未签名或 ad-hoc 签名的程序。",
                                           action: (label: "显示全部进程", run: { model.scope = .all }))
                            } else {
                                EmptyState(symbol: "cpu", title: "没有匹配的进程", detail: "换个关键词，或清空搜索条件。")
                            }
                        }
                        .frame(height: 220)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Lumen.Palette.canvas)
            if let selected = model.selected {
                ProcessDetailPanel(process: selected)
                    .padding(.horizontal, Lumen.Metrics.pageInset)
                    .padding(.vertical, Lumen.Metrics.s3)
            }
        }
    }

    private var footer: some View {
        PageFooter(
            leading: model.telemetryConnected ? model.status : L10n.text("未连接审计扩展"),
            tone: model.telemetryConnected ? .active : .caution,
            trailing: model.telemetryConnected ? [
                "\(model.entries.count) 个进程",
                L10n.format("AI 进程树 %{0} 个", arguments: [String(model.aiAttributedCount)]),
                "合计处理器 \(String(format: "%.1f", model.cpuTotal))%",
                "合计内存 \(UnitFormat.bytes(model.memoryTotal))"
            ] : []
        )
    }
}

// ============================================================================
// MARK: - 详情
// ============================================================================

/// Identity and lineage from the extension; local sampling only knows PID, path and user.
private struct ProcessDetailPanel: View {
    let process: MonitoredProcess

    var body: some View {
        LumenPanel("进程身份", code: "IDENTITY") {
            VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
                HStack(spacing: 8) {
                    Text("\(process.name) · PID \(process.pid)").font(.system(size: 12, weight: .semibold))
                    ForEach(ProcessIdentityBadge.badges(for: process), id: \.text) { badge in Pill(badge.text, tone: badge.tone) }
                    Spacer()
                }
                DetailPair(key: "可执行文件", value: process.executablePath.isEmpty ? "—" : process.executablePath, mono: true)
                DetailPair(key: "用户", value: "uid \(process.userID)" + (process.startTime.map { " · " + L10n.text("启动于") + " " + $0.formatted(date: .abbreviated, time: .standard) } ?? ""))
                if let identity = process.identity {
                    DetailPair(key: "签名 ID", value: (identity.signingID ?? "").isEmpty ? L10n.text("无（未签名或未知）") : identity.signingID!, mono: true)
                    DetailPair(key: "Team ID", value: (identity.teamID ?? "").isEmpty ? "—" : identity.teamID!, mono: true)
                    if let flags = identity.codeSigningFlags {
                        DetailPair(key: "签名标志", value: String(format: "0x%08x", flags) + (identity.platformBinary == true ? " · " + L10n.text("平台二进制") : "") + (identity.isAdHoc ? " · ad-hoc" : ""), mono: true)
                    }
                    DetailPair(key: "父进程", value: "PID \(identity.parentPID)", mono: true)
                    if let lineage = identity.lineage, lineage.count > 1 {
                        DetailPair(key: "派生链", value: lineage.joined(separator: " → "), mono: true)
                    }
                    if let root = identity.aiRootExecutable, let pid = identity.aiRootPID {
                        DetailPair(key: "AI 归属", value: L10n.format("%{0}（PID %{1}）· %{2}", arguments: [FileAuditRecord.applicationName(for: root), String(pid), L10n.text(ProcessIdentityBadge.attributionTitle(identity.attribution))]))
                    }
                    if let cwd = identity.cwd, !cwd.isEmpty { DetailPair(key: "工作目录", value: cwd, mono: true) }
                    if let tty = identity.tty, !tty.isEmpty { DetailPair(key: "终端", value: tty, mono: true) }
                    if let arguments = identity.arguments, arguments.count > 1 {
                        DetailPair(key: "命令行", value: arguments.joined(separator: " "), mono: true)
                    }
                    if let source = identity.identitySource {
                        Text(L10n.text(source == "es" ? "签名信息来自 Endpoint Security 在进程启动时的记录。" : "进程早于审计客户端启动，签名信息按运行中的代码读取；父子派生链来自启动时的快照。"))
                            .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                    }
                } else {
                    Text(L10n.text("扩展尚未描述此进程（可能刚启动或已退出）。"))
                        .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                }
            }
        }
    }
}

private extension MonitoredProcess {
    /// AI process trees plus programs without a real signing identity; platform binaries never qualify.
    var needsAttention: Bool {
        guard let identity else { return false }
        return identity.isAttributedToAI || (identity.platformBinary != true && (identity.isUnsigned || identity.isAdHoc))
    }
}

enum ProcessIdentityBadge {
    struct Badge { let text: String; let tone: PillTone }
    static func attributionTitle(_ kind: String?) -> String {
        switch kind {
        case "self": return "AI 程序"
        case "descendant": return "AI 子进程"
        case "responsible": return "AI 责任进程"
        case "baseline": return "AI 子进程（启动前快照）"
        default: return "未归属"
        }
    }
    static func badges(for process: MonitoredProcess) -> [Badge] {
        guard let identity = process.identity else { return [] }
        var result: [Badge] = []
        if identity.isAttributedToAI { result.append(Badge(text: attributionTitle(identity.attribution), tone: .caution)) }
        if identity.platformBinary == true { result.append(Badge(text: "系统", tone: .neutral)) }
        else if identity.isUnsigned { result.append(Badge(text: "未签名", tone: .danger)) }
        else if identity.isAdHoc { result.append(Badge(text: "ad-hoc 签名", tone: .caution)) }
        else if let team = identity.teamID, !team.isEmpty { result.append(Badge(text: team, tone: .neutral)) }
        return result
    }
}

// ============================================================================
// MARK: - 行
// ============================================================================

private struct GridHeaderRow: View {
    let columns: [ColumnSpec]
    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                Text(L10n.text(column.title))
                    .microLabel()
                    .frame(maxWidth: column.isFlexible ? .infinity : nil, alignment: column.alignment)
                    .frame(width: column.fixedWidth, alignment: column.alignment)
                    .padding(.horizontal, 10)
            }
        }
        .frame(height: 26)
        .hairlineBottom()
        .background(Lumen.Palette.canvas)
    }
}

private extension ColumnSpec {
    var isFlexible: Bool { if case .flexible = width { return true }; return false }
    var fixedWidth: CGFloat? { if case .fixed(let w) = width { return w }; return nil }
}

private struct ProcessRow: View {
    let process: MonitoredProcess
    let columns: [ColumnSpec]
    let selected: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onTerminate: () -> Void
    let onForce: () -> Void

    private var canAct: Bool { !process.isProtected }
    private var networkTotal: Double { process.networkDown + process.networkUp }

    var body: some View {
        // Selection is drawn below with a stronger tint than the shared GridRow highlight,
        // so the shared highlight stays off here to avoid stacking two backgrounds.
        GridRow(selected: false, onTap: onSelect, onDoubleTap: onOpen, fixedHeight: 42) {
            HStack(spacing: 0) {
                // 进程名 + 图标
                HStack(spacing: 9) {
                    AppGlyph(name: process.name, image: icon, size: 30)
                    Text(process.name)
                        .font(Lumen.Typo.dense())
                        .foregroundStyle(Lumen.Palette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)

                numericCell(String(process.pid), width: 66, tone: Lumen.Palette.textMuted)
                numericCell(String(format: "%.1f%%", process.cpuPercent), width: 78,
                            tone: process.cpuPercent >= 50 ? Lumen.Palette.cautionInk : Lumen.Palette.text)
                numericCell(UnitFormat.bytes(process.memoryBytes), width: 92)

                // 网络列：上下行分别给数值与单位
                HStack(spacing: 0) {
                    if networkTotal > 0 {
                        HStack(spacing: 3) {
                            Text("↓").font(.system(size: 9, weight: .bold)).foregroundStyle(Lumen.Palette.downlink)
                            MonoText(text: UnitFormat.rateParts(process.networkDown).value, size: 10.5)
                            Text("↑").font(.system(size: 9, weight: .bold)).foregroundStyle(Lumen.Palette.activeInk)
                            MonoText(text: UnitFormat.rateParts(process.networkUp).value, size: 10.5)
                        }
                    } else {
                        Text("—").font(Lumen.Typo.dense()).foregroundStyle(Lumen.Palette.textGhost)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(width: 128, alignment: .leading)

                // 端口
                HStack(spacing: 4) {
                    if process.ports.isEmpty {
                        Text("—").font(Lumen.Typo.dense()).foregroundStyle(Lumen.Palette.textGhost)
                    } else {
                        ForEach(process.ports.prefix(2), id: \.self) { port in
                            Text(":\(port)")
                                .font(Lumen.Typo.mono(10))
                                .foregroundStyle(Lumen.Palette.textMuted)
                        }
                        if process.ports.count > 2 {
                            Text("+\(process.ports.count - 2)")
                                .font(Lumen.Typo.mono(9.5))
                                .foregroundStyle(Lumen.Palette.textGhost)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)

                // 身份：AI 归属 + 签名摘要（来自扩展）
                HStack(spacing: 4) {
                    let badges = ProcessIdentityBadge.badges(for: process)
                    if badges.isEmpty {
                        Text(process.identity == nil ? "—" : L10n.text("未知"))
                            .font(Lumen.Typo.dense()).foregroundStyle(Lumen.Palette.textGhost)
                    } else {
                        ForEach(badges.prefix(2), id: \.text) { badge in Pill(badge.text, tone: badge.tone) }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(process.identity.map { [$0.signingID ?? "", $0.teamID ?? ""].filter { !$0.isEmpty }.joined(separator: " · ") } ?? "")

                // 路径
                Text(process.executablePath.isEmpty ? "—" : process.executablePath)
                    .font(Lumen.Typo.mono(10))
                    .foregroundStyle(process.executablePath.isEmpty ? Lumen.Palette.textGhost : Lumen.Palette.textFaint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)

                // 状态
                Group {
                    if process.isProtected {
                        Pill("受保护", tone: .caution)
                    } else {
                        Pill("运行中", tone: .active)
                    }
                }
                .frame(width: 76, alignment: .leading)
                .padding(.horizontal, 10)
            }
        }
        .background(selected ? Lumen.Palette.active.opacity(0.16) : Color.clear)
        .overlay(alignment: .leading) {
            if selected { Rectangle().fill(Lumen.Palette.active).frame(width: 3).allowsHitTesting(false) }
        }
        .contextMenu {
            Button(L10n.text("在 Finder 中显示")) { onOpen() }
                .disabled(process.executablePath.isEmpty)
            Divider()
            Button(L10n.text("正常退出")) { onTerminate() }.disabled(!canAct)
            Button(L10n.text("强制结束…")) { onForce() }.disabled(!canAct)
        }
    }

    private func numericCell(_ text: String, width: CGFloat, tone: Color = Lumen.Palette.text) -> some View {
        HStack {
            Spacer(minLength: 0)
            MonoText(text: text, size: 11.5, color: tone)
        }
        .padding(.horizontal, 10)
        .frame(width: width)
    }

    private var icon: NSImage? {
        ApplicationArtwork.process(pid: process.pid, path: process.executablePath)
    }
}
