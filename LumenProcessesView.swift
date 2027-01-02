import AppKit
import Darwin
import SwiftUI
import UserNotifications

// ============================================================================
//  AI 进程
//  后台常驻：按审计扩展给出的 AI 归属，每 5 秒采样 AI 进程树和未正式签名的程序。
//  结果显示在「AI 活动」首页和「全部记录 › 运行中的进程」；AI 退出后留下程序、
//  或 AI 启动的程序长时间占满处理器时发通知。一般进程交给系统的活动监视器。
// ============================================================================

extension Notification.Name {
    static let showAIProcesses = Notification.Name("ailock.ai-activity.show-processes")
    static let showAIIncident = Notification.Name("ailock.ai-activity.show-incident")
    static let showAIBehavior = Notification.Name("ailock.ai-activity.show-behavior")
}

enum AIActivityNavigation {
    /// Kept until the AI 活动 page reads it: a page created by this open appears after the notification is posted.
    static var pendingIncident: UUID?
    /// The behaviour kind to filter by (nil = all) and the event to expand, kept the same way.
    static var pendingBehavior: (kind: AIBehaviorKind?, focus: String?)?

    static func showProcesses() {
        _ = DashboardWindow.open(.files)
        NotificationCenter.default.post(name: .showAIProcesses, object: nil)
    }

    static func showIncident(_ id: UUID) {
        pendingIncident = id
        _ = DashboardWindow.open(.files)
        NotificationCenter.default.post(name: .showAIIncident, object: nil)
    }

    static func showBehavior(_ kind: AIBehaviorKind?, focus: String? = nil) {
        pendingBehavior = (kind, focus)
        _ = DashboardWindow.open(.files)
        NotificationCenter.default.post(name: .showAIBehavior, object: nil)
    }
}

/// One AI tool's processes: still running, or left behind after the tool exited.
struct AIProcessGroup: Identifiable {
    let tool: String
    let exited: Bool
    var icon: NSImage?
    var processes: [MonitoredProcess] = []
    var id: String { tool + (exited ? "|exited" : "") }
    var cpu: Double { processes.reduce(0) { $0 + $1.cpuPercent } }
    var memory: UInt64 { processes.reduce(0) { $0 + $1.memoryBytes } }
}

@MainActor
final class AIProcessWatcher: ObservableObject {
    static let shared = AIProcessWatcher()
    /// AI process trees plus programs without a real signing identity, current user only.
    @Published private(set) var entries: [MonitoredProcess] = []
    /// Instance keys of programs still running after the AI tool that started them exited.
    @Published private(set) var leftovers: Set<String> = []
    /// Instance keys of AI-started programs that kept a core busy for `busyDuration`.
    @Published private(set) var busy: Set<String> = []
    @Published private(set) var available = false

    static let leftoverMuteTitle = "留下后台程序"
    static let busyMuteTitle = "长时间占满处理器"
    private static let interval: TimeInterval = 5
    private static let busyPercent: Double = 80
    private static let busyDuration: TimeInterval = 120
    /// Children usually exit within seconds of their parent; only what outlives this is reported.
    private static let leftoverGrace: TimeInterval = 60
    private static let busyRepeatInterval: TimeInterval = 600

    private let telemetry = ProcessTelemetryClient.shared
    private let monitor = ProcessMonitor()
    private let queue = DispatchQueue(label: "com.laogu.ailock.ai-processes", qos: .utility)
    private var timer: Timer?
    private var sampling = false
    private var busySince: [String: Date] = [:]
    private var rootGoneSince: [Int32: Date] = [:]
    private var alertedRoots = Set<Int32>()
    private var alertedBusy = Set<String>()
    private var lastBusyAlert: [String: Date] = [:]
    private static var icons: [String: NSImage] = [:]

    static func key(_ process: MonitoredProcess) -> String {
        "\(process.pid)@\(process.startTime?.timeIntervalSinceReferenceDate ?? 0)"
    }

    static func tool(_ identity: AuditProcessDescriptor) -> String {
        AuditAIRules.displayName(executable: identity.aiRootExecutable ?? identity.executable, lineage: identity.lineage ?? [])
    }

    static func icon(_ rootExecutable: String?) -> NSImage? {
        guard let root = rootExecutable, let range = root.range(of: ".app/") else { return nil }
        return icon(bundle: String(root[..<range.lowerBound]) + ".app")
    }

    static func icon(bundle: String) -> NSImage {
        if let cached = icons[bundle] { return cached }
        let image = NSWorkspace.shared.icon(forFile: bundle)
        icons[bundle] = image
        return image
    }

    private static func isWatched(_ identity: AuditProcessDescriptor) -> Bool {
        identity.isAttributedToAI || (identity.platformBinary != true && (identity.isUnsigned || identity.isAdHoc))
    }

    func start() {
        guard timer == nil else { return }
        telemetry.acquire("processes")
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        refresh()
    }

    func refresh() {
        guard telemetry.connected, let snapshot = telemetry.snapshot else {
            // What was already reported is kept, so a reconnect does not announce the same leftovers again.
            if available { available = false; entries = []; leftovers = []; busy = [] }
            return
        }
        available = true
        guard !sampling else { return }
        sampling = true
        let user = getuid()
        let watched = snapshot.processes.filter { $0.uid == user && Self.isWatched($0) }
        let byPID = Dictionary(watched.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        // exec keeps the PID inside the same tree, so a root is alive while its PID still names itself as root.
        let liveRoots = Set(snapshot.processes.compactMap { $0.aiRootPID == $0.pid ? $0.pid : nil })
        let monitor = monitor
        queue.async { [weak self] in
            let sampled: [MonitoredProcess] = monitor.sample(only: Set(byPID.keys)).compactMap { process in
                guard let descriptor = byPID[process.pid], let start = process.startTime,
                      abs(descriptor.start - Int64((start.timeIntervalSince1970 * 1_000_000).rounded())) <= 1_000 else { return nil }
                var matched = process
                if process.executablePath.isEmpty, !descriptor.executable.isEmpty {
                    matched = MonitoredProcess(pid: process.pid, name: process.name, executablePath: descriptor.executable,
                                               cpuPercent: process.cpuPercent, memoryBytes: process.memoryBytes, startTime: process.startTime,
                                               isProtected: process.isProtected, userID: process.userID)
                }
                matched.identity = descriptor
                matched.ports = descriptor.listeningPorts ?? []
                return matched
            }
            DispatchQueue.main.async { self?.update(sampled, liveRoots: liveRoots) }
        }
    }

    private func update(_ sampled: [MonitoredProcess], liveRoots: Set<Int32>) {
        sampling = false
        let now = Date()
        var leftovers = Set<String>(), busy = Set<String>(), goneRoots = Set<Int32>()
        for process in sampled {
            guard let identity = process.identity, let root = identity.aiRootPID else { continue }
            let key = Self.key(process)
            // Only forked descendants count: an app the AI opened through Launch Services is meant to stay open.
            if identity.attribution == "descendant" || identity.attribution == "baseline", !liveRoots.contains(root) {
                goneRoots.insert(root)
                let since = rootGoneSince[root] ?? now
                rootGoneSince[root] = since
                if now.timeIntervalSince(since) >= Self.leftoverGrace { leftovers.insert(key) }
            }
            // The AI tool's own processes, such as a local model answering, may stay busy.
            if identity.attribution != "self", process.cpuPercent >= Self.busyPercent {
                let since = busySince[key] ?? now
                busySince[key] = since
                if now.timeIntervalSince(since) >= Self.busyDuration { busy.insert(key) }
            } else {
                busySince.removeValue(forKey: key)
            }
        }
        let keys = Set(sampled.map(Self.key))
        busySince = busySince.filter { keys.contains($0.key) }
        rootGoneSince = rootGoneSince.filter { goneRoots.contains($0.key) }
        entries = sampled
        self.leftovers = leftovers
        self.busy = busy
        alert(sampled, keys: keys)
    }

    var groups: [AIProcessGroup] {
        var result: [String: AIProcessGroup] = [:]
        for process in entries {
            guard let identity = process.identity, identity.isAttributedToAI else { continue }
            let tool = Self.tool(identity)
            let exited = leftovers.contains(Self.key(process))
            let id = tool + (exited ? "|exited" : "")
            if result[id] == nil { result[id] = AIProcessGroup(tool: tool, exited: exited, icon: Self.icon(identity.aiRootExecutable)) }
            result[id]?.processes.append(process)
        }
        let busy = busy
        func urgent(_ group: AIProcessGroup) -> Bool { group.exited || group.processes.contains { busy.contains(Self.key($0)) } }
        return result.values.sorted {
            urgent($0) != urgent($1) ? urgent($0) : $0.cpu > $1.cpu
        }
    }

    func needsAction(_ process: MonitoredProcess) -> Bool {
        let key = Self.key(process)
        return leftovers.contains(key) || busy.contains(key)
    }

    // ---------------------------------------------------------------- 通知

    private func alert(_ sampled: [MonitoredProcess], keys: Set<String>) {
        let byKey = Dictionary(sampled.map { (Self.key($0), $0) }, uniquingKeysWith: { first, _ in first })
        var byRoot: [Int32: [MonitoredProcess]] = [:]
        for key in leftovers {
            if let process = byKey[key], let root = process.identity?.aiRootPID { byRoot[root, default: []].append(process) }
        }
        alertedRoots.formIntersection(byRoot.keys)
        for (root, processes) in byRoot where alertedRoots.insert(root).inserted {
            let tool = processes[0].identity.map(Self.tool) ?? processes[0].name
            post(title: L10n.text("AI 退出后留下了程序"),
                 subtitle: L10n.format("%{0} · %{1} 个程序仍在运行", arguments: [tool, String(processes.count)]),
                 body: L10n.format("%{0} 在 %{1} 退出后还在后台运行，可能是没关掉的开发服务器或后台任务。不需要的话可以直接结束。",
                                   arguments: [Self.names(processes), tool]),
                 tool: tool, muteTitle: Self.leftoverMuteTitle, targets: processes)
        }

        alertedBusy.formIntersection(keys)
        let fresh = busy.subtracting(alertedBusy).compactMap { byKey[$0] }
        alertedBusy.formUnion(busy)
        let now = Date()
        for (tool, processes) in Dictionary(grouping: fresh, by: { $0.identity.map(Self.tool) ?? $0.name }) {
            if let last = lastBusyAlert[tool], now.timeIntervalSince(last) < Self.busyRepeatInterval { continue }
            lastBusyAlert[tool] = now
            let ranked = processes.sorted { $0.cpuPercent > $1.cpuPercent }
            post(title: L10n.text("AI 启动的程序长时间占满处理器"),
                 subtitle: tool + " · " + Self.names(ranked),
                 body: L10n.text("已连续 2 分钟以上占用大量处理器，可能卡在死循环，也可能在编译或做大量计算。不需要的话可以直接结束。"),
                 tool: tool, muteTitle: Self.busyMuteTitle, targets: ranked)
        }
    }

    private static func names(_ processes: [MonitoredProcess]) -> String {
        var seen = Set<String>()
        let unique = processes.map(\.name).filter { seen.insert($0).inserted }
        let shown = unique.prefix(3).joined(separator: L10n.isEnglish ? ", " : "、")
        return unique.count > 3 ? L10n.format("%{0} 等", arguments: [shown]) : shown
    }

    private func post(title: String, subtitle: String, body: String, tool: String, muteTitle: String, targets: [MonitoredProcess]) {
        guard NotificationManager.shared.auditEnabled,
              !AuditExtensionClient.shared.notificationsMuted(tool: tool, title: muteTitle) else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.sound = .default
        content.categoryIdentifier = NotificationManager.processCategory
        content.userInfo = ["tool": tool, "threat": muteTitle, "targets": targets.map(Self.encode)]
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "ailock.process.\(UUID().uuidString)", content: content, trigger: nil
        )) { error in
            if let error { log("AI 进程通知失败：\(error.localizedDescription)") }
        }
    }

    /// The reference-date interval round-trips exactly, so the identity check before ending still matches.
    private static func encode(_ process: MonitoredProcess) -> [String: Any] {
        ["pid": Int(process.pid), "start": process.startTime?.timeIntervalSinceReferenceDate ?? 0,
         "path": process.executablePath, "name": process.name]
    }

    private static func targets(from userInfo: [AnyHashable: Any]) -> [MonitoredProcess] {
        (userInfo["targets"] as? [[String: Any]] ?? []).compactMap { item in
            guard let pid = item["pid"] as? Int, let start = item["start"] as? Double, start != 0,
                  let path = item["path"] as? String else { return nil }
            return MonitoredProcess(pid: pid_t(pid), name: item["name"] as? String ?? "", executablePath: path,
                                    cpuPercent: 0, memoryBytes: 0, startTime: Date(timeIntervalSinceReferenceDate: start),
                                    isProtected: false, userID: getuid())
        }
    }

    // ---------------------------------------------------------------- 结束进程

    /// Asks each program to quit and force-ends whatever is still running three seconds later. Every signal is sent only
    /// after the PID, start time and path still match, so a reused PID is never hit.
    func end(_ targets: [MonitoredProcess], completion: @escaping (_ failed: Int, _ summary: String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let failed = ProcessBulkCloser.close(targets).filter { !$0.exited }.count
            DispatchQueue.main.async { [weak self] in
                self?.refresh()
                completion(failed, failed == 0
                    ? L10n.format("已结束 %{0} 个程序。", arguments: [String(targets.count)])
                    : L10n.format("有 %{0} 个程序没能结束：可能受系统保护，或已经换成了别的程序。", arguments: [String(failed)]))
            }
        }
    }

    func endFromNotification(_ userInfo: [AnyHashable: Any]) {
        end(Self.targets(from: userInfo)) { failed, summary in
            guard failed > 0 else { return }
            let content = UNMutableNotificationContent()
            content.title = L10n.text("没能结束程序")
            content.body = summary
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "ailock.process-result.\(UUID().uuidString)", content: content, trigger: nil))
        }
    }
}

// ============================================================================
// MARK: - AI 活动首页：正在运行的 AI
// ============================================================================

struct AIRunningPanel: View {
    var embedded = false
    @ObservedObject private var watcher = AIProcessWatcher.shared
    @State private var expanded: String?
    @State private var pending: [MonitoredProcess] = []
    @State private var confirming = false
    @State private var message: String?
    private static let shownPerGroup = 8

    var body: some View {
        Group {
            if embedded {
                VStack(alignment: .leading, spacing: 0) {
                    sectionHeader("正在运行的 AI", code: "RUNNING", trailing: AnyView(
                        Button(L10n.text("全部进程")) { AIActivityNavigation.showProcesses() }
                            .lumenButton(.plain, compact: true)
                            .disabled(!watcher.available)
                    ))
                    runningContent
                }
            } else {
                LumenPanel("正在运行的 AI", code: "RUNNING", trailing: AnyView(
                    Button(L10n.text("全部进程")) { AIActivityNavigation.showProcesses() }
                        .lumenButton(.plain, compact: true)
                        .disabled(!watcher.available)
                )) { runningContent }
            }
        }
        .alert(confirmTitle, isPresented: $confirming) {
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("结束"), role: .destructive) { end(pending) }
        } message: {
            Text(L10n.text("会先请求正常退出，3 秒后仍在运行的会被强制结束。未保存的内容可能丢失。"))
        }
    }

    private var runningContent: some View {
        let groups = watcher.groups
        return VStack(alignment: .leading, spacing: 2) {
            if !watcher.available {
                note(L10n.text("连接审计扩展后，这里会显示正在运行的 AI，以及它们启动的程序。"))
            } else if groups.isEmpty {
                note(L10n.text("现在没有 AI 在运行。"))
            } else {
                ForEach(groups) { group in
                    row(group)
                    if expanded == group.id { details(group) }
                }
            }
            if let message { note(message).padding(.top, 4) }
        }
    }

    private func sectionHeader(_ title: String, code: String, trailing: AnyView?) -> some View {
        HStack(spacing: Lumen.Metrics.s2) {
            Rectangle().fill(Lumen.Palette.active).frame(width: 3, height: 12).clipShape(RoundedRectangle(cornerRadius: 1.5))
            Text(L10n.text(title)).font(Lumen.Typo.heading()).foregroundStyle(Lumen.Palette.text)
            MonoText(text: code, size: 9, weight: .semibold, color: Lumen.Palette.textGhost).tracking(1.1).padding(.leading, 2)
            Spacer(minLength: Lumen.Metrics.s2)
            if let trailing { trailing }
        }
        .padding(.bottom, 9)
    }

    private var confirmTitle: String {
        pending.count == 1
            ? L10n.format("结束 %{0}？", arguments: [pending[0].name])
            : L10n.format("结束这 %{0} 个程序？", arguments: [String(pending.count)])
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(Lumen.Typo.caption())
            .foregroundStyle(Lumen.Palette.textFaint)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
    }

    private func row(_ group: AIProcessGroup) -> some View {
        let open = expanded == group.id
        let busyCount = group.processes.filter { watcher.busy.contains(AIProcessWatcher.key($0)) }.count
        return Button { expanded = open ? nil : group.id } label: {
            HStack(spacing: 10) {
                AppGlyph(name: group.tool, image: group.icon, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.tool)
                        .font(Lumen.Typo.dense())
                        .fontWeight(.semibold)
                        .foregroundStyle(Lumen.Palette.text)
                        .lineLimit(1)
                    Text(group.exited
                         ? L10n.format("已退出，留下 %{0} 个程序还在运行", arguments: [String(group.processes.count)])
                         : L10n.format("运行中 · %{0} 个程序", arguments: [String(group.processes.count)]))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(group.exited ? Lumen.Palette.cautionInk : Lumen.Palette.textMuted)
                }
                Spacer(minLength: 8)
                if busyCount > 0 { Pill("占用过高", tone: .caution) }
                Text(L10n.format("处理器 %{0}", arguments: [String(format: "%.0f%%", group.cpu)]))
                    .font(Lumen.Typo.caption()).monospacedDigit()
                    .foregroundStyle(Lumen.Palette.textMuted)
                Text(L10n.format("内存 %{0}", arguments: [UnitFormat.bytes(group.memory)]))
                    .font(Lumen.Typo.caption()).monospacedDigit()
                    .foregroundStyle(Lumen.Palette.textMuted)
                    .frame(minWidth: 84, alignment: .trailing)
                Image(systemName: open ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Lumen.Palette.textFaint)
            }
            .padding(.vertical, 7)
            .padding(.horizontal, 6)
            .background(open ? Lumen.Palette.rowSelected : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func details(_ group: AIProcessGroup) -> some View {
        let ranked = group.processes.sorted {
            let left = watcher.needsAction($0), right = watcher.needsAction($1)
            return left != right ? left : $0.cpuPercent > $1.cpuPercent
        }
        let shown = Array(ranked.prefix(Self.shownPerGroup))
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(shown) { process in
                HStack(spacing: 8) {
                    Text(process.name)
                        .font(Lumen.Typo.dense())
                        .foregroundStyle(Lumen.Palette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if watcher.leftovers.contains(AIProcessWatcher.key(process)) { Pill("AI 已退出", tone: .caution) }
                    if watcher.busy.contains(AIProcessWatcher.key(process)) { Pill("占用过高", tone: .caution) }
                    Spacer(minLength: 8)
                    MonoText(text: String(format: "%.1f%%", process.cpuPercent), size: 10.5, color: Lumen.Palette.textMuted)
                    MonoText(text: UnitFormat.bytes(process.memoryBytes), size: 10.5, color: Lumen.Palette.textMuted)
                        .frame(minWidth: 70, alignment: .trailing)
                    if watcher.needsAction(process) {
                        Button(L10n.text("结束")) { ask([process]) }
                            .lumenButton(.secondary, compact: true)
                            .disabled(process.isProtected)
                    }
                }
                .padding(.vertical, 4)
                .help(process.executablePath)
            }
            HStack(spacing: 8) {
                if group.processes.count > shown.count {
                    Text(L10n.format("另有 %{0} 个程序，可在「全部进程」中查看", arguments: [String(group.processes.count - shown.count)]))
                        .font(Lumen.Typo.caption())
                        .foregroundStyle(Lumen.Palette.textFaint)
                }
                Spacer(minLength: 0)
                if group.exited {
                    Button(L10n.text("全部结束")) { ask(group.processes) }
                        .lumenButton(.secondary, compact: true)
                }
            }
            .padding(.top, 4)
            Rectangle().fill(Lumen.Palette.hairline).frame(height: 1).padding(.vertical, 7)
            AgentConfigPanel(embedded: true, toolFilter: group.tool)
        }
        .padding(.leading, 40)
        .padding(.trailing, 6)
        .padding(.bottom, 8)
    }

    private func ask(_ targets: [MonitoredProcess]) {
        pending = targets.filter { !$0.isProtected }
        confirming = !pending.isEmpty
    }

    private func end(_ targets: [MonitoredProcess]) {
        message = L10n.text("正在结束…")
        AIProcessWatcher.shared.end(targets) { _, summary in message = summary }
    }
}

// ============================================================================
// MARK: - 全部记录：运行中的进程
// ============================================================================

struct AIProcessTable: View {
    @ObservedObject private var watcher = AIProcessWatcher.shared
    @State private var search = ""
    @State private var sortKey: SortKey = .cpu
    @State private var ascending = false
    @State private var selection: String?
    @State private var pending: MonitoredProcess?
    @State private var confirming = false
    @State private var message: String?

    enum SortKey: String, CaseIterable {
        case cpu, memory
        var title: String { self == .cpu ? "处理器" : "内存" }
    }

    private static let columns: [ColumnSpec] = [
        .flex("进程", min: 150, ideal: 190),
        .fixed("PID", 66, alignment: .trailing, numeric: true),
        .fixed("处理器", 78, alignment: .trailing, numeric: true),
        .fixed("内存", 92, alignment: .trailing, numeric: true),
        .flex("端口", min: 90, ideal: 110),
        .flex("身份", min: 130, ideal: 170),
        .flex("可执行文件", min: 160, ideal: 300),
        .fixed("状态", 92)
    ]

    var body: some View {
        LumenPanel("运行中的进程", code: "PROCESSES", trailing: AnyView(
            Button(L10n.text("打开活动监视器")) { Self.openActivityMonitor() }
                .lumenButton(.plain, compact: true)
        )) {
            VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
                Text(L10n.text("只列出 AI 启动的程序，以及没有正式签名的程序；签名身份和派生链来自审计扩展。其他进程请用系统自带的活动监视器查看。"))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                if watcher.available { table } else {
                    EmptyState(symbol: "cpu", title: "需要审计扩展", detail: "安装并在系统设置中批准审计扩展后，这里会列出 AI 启动的程序。")
                        .frame(height: 180)
                }
                if let message {
                    Text(message).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
                }
            }
        }
        .alert(L10n.format("结束 %{0}？", arguments: [pending?.name ?? ""]), isPresented: $confirming) {
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("结束"), role: .destructive) {
                guard let pending else { return }
                message = L10n.text("正在结束…")
                watcher.end([pending]) { _, summary in message = summary }
            }
        } message: {
            Text(L10n.text("会先请求正常退出，3 秒后仍在运行的会被强制结束。未保存的内容可能丢失。"))
        }
    }

    private static func openActivityMonitor() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    private var visible: [MonitoredProcess] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = query.isEmpty ? watcher.entries : watcher.entries.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.executablePath.localizedCaseInsensitiveContains(query)
                || $0.ports.contains { String($0).contains(query) }
                || ($0.identity.map { [$0.signingID ?? "", $0.teamID ?? "", ($0.lineage ?? []).joined(separator: " ")].joined(separator: " ") }?
                    .localizedCaseInsensitiveContains(query) ?? false)
        }
        return filtered.sorted {
            switch sortKey {
            case .cpu: return ascending ? $0.cpuPercent < $1.cpuPercent : $0.cpuPercent > $1.cpuPercent
            case .memory: return ascending ? $0.memoryBytes < $1.memoryBytes : $0.memoryBytes > $1.memoryBytes
            }
        }
    }

    private var selected: MonitoredProcess? {
        guard let selection else { return nil }
        return watcher.entries.first { AIProcessWatcher.key($0) == selection }
    }

    private var table: some View {
        let rows = visible
        return VStack(alignment: .leading, spacing: Lumen.Metrics.s2) {
            HStack(spacing: Lumen.Metrics.s2) {
                SearchBox(placeholder: "进程 / 路径 / 端口", text: $search, width: 220)
                SegmentedBar(
                    options: SortKey.allCases.map { ($0.title, $0) },
                    selection: Binding(
                        get: { sortKey },
                        set: { newValue in
                            if sortKey == newValue { ascending.toggle() } else { sortKey = newValue; ascending = false }
                        }
                    )
                )
                Spacer(minLength: 8)
                Text(UnitFormat.joined([
                    L10n.format("%{0} 个进程", arguments: [String(watcher.entries.count)]),
                    L10n.format("AI 进程树 %{0} 个", arguments: [String(watcher.entries.filter { $0.identity?.isAttributedToAI == true }.count)])
                ]))
                .font(Lumen.Typo.caption())
                .foregroundStyle(Lumen.Palette.textFaint)
                IconAction(symbol: "arrow.clockwise", help: "立即刷新") { watcher.refresh() }
            }
            VStack(spacing: 0) {
                GridHeaderRow(columns: Self.columns)
                ForEach(rows) { process in
                    let key = AIProcessWatcher.key(process)
                    ProcessRow(
                        process: process,
                        columns: Self.columns,
                        status: status(process),
                        selected: selection == key,
                        onSelect: { selection = key },
                        onOpen: { reveal(process) },
                        onEnd: { pending = process; confirming = true }
                    )
                }
                if rows.isEmpty {
                    EmptyState(symbol: "checkmark.shield",
                               title: search.isEmpty ? "没有 AI 启动的程序在运行" : "没有匹配的进程",
                               detail: search.isEmpty ? "也没有未正式签名的程序在运行。" : "换个关键词，或清空搜索条件。")
                        .frame(height: 160)
                }
            }
            if let selected {
                ProcessDetail(process: selected)
                    .padding(12)
                    .background(Lumen.Palette.sunken, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func status(_ process: MonitoredProcess) -> (text: String, tone: PillTone) {
        let key = AIProcessWatcher.key(process)
        if watcher.leftovers.contains(key) { return ("AI 已退出", .caution) }
        if watcher.busy.contains(key) { return ("占用过高", .caution) }
        if process.isProtected { return ("受保护", .neutral) }
        return ("运行中", .active)
    }

    private func reveal(_ process: MonitoredProcess) {
        guard !process.executablePath.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: process.executablePath)])
    }
}

// ============================================================================
// MARK: - 详情
// ============================================================================

/// Identity and lineage from the extension; local sampling only knows PID, path and user.
private struct ProcessDetail: View {
    let process: MonitoredProcess

    var body: some View {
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
            }
        }
        .textSelection(.enabled)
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
    }
}

private extension ColumnSpec {
    var isFlexible: Bool { if case .flexible = width { return true }; return false }
    var fixedWidth: CGFloat? { if case .fixed(let w) = width { return w }; return nil }
}

private struct ProcessRow: View {
    let process: MonitoredProcess
    let columns: [ColumnSpec]
    let status: (text: String, tone: PillTone)
    let selected: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onEnd: () -> Void

    var body: some View {
        // Selection is drawn below with a stronger tint than the shared GridRow highlight,
        // so the shared highlight stays off here to avoid stacking two backgrounds.
        GridRow(selected: false, onTap: onSelect, onDoubleTap: onOpen, fixedHeight: 42) {
            HStack(spacing: 0) {
                HStack(spacing: 9) {
                    AppGlyph(name: process.name, image: ApplicationArtwork.process(pid: process.pid, path: process.executablePath), size: 30)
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

                Text(process.executablePath.isEmpty ? "—" : process.executablePath)
                    .font(Lumen.Typo.mono(10))
                    .foregroundStyle(process.executablePath.isEmpty ? Lumen.Palette.textGhost : Lumen.Palette.textFaint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Pill(status.text, tone: status.tone)
                    .frame(width: 92, alignment: .leading)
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
            Button(L10n.text("结束…")) { onEnd() }.disabled(process.isProtected)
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
}
