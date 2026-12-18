import Foundation
import Combine

/// Connects only after an explicit UI action. Both peers require the same Team ID.
final class AuditExtensionClient: ObservableObject {
    static let shared = AuditExtensionClient()
    static let eventLimit = 10000
    static let networkLimit = 5000
    @Published private(set) var status = "文件审计尚未连接"
    @Published private(set) var active = false
    @Published private(set) var busy = false
    @Published private(set) var lines: [String] = []
    @Published private(set) var events: [FileAuditRecord] = []
    @Published private(set) var network: [NetworkAuditRecord] = []
    @Published private(set) var correlated: Set<UUID> = []
    @Published private(set) var gaps: [String] = []
    @Published private(set) var reviewed: Set<UUID> = []
    @Published private(set) var filtered: UInt64 = 0
    /// Recomputed only when events or review marks change; the page must not rescan events per render.
    struct Summary: Equatable {
        var aiSensitive = 0
        var denied = 0
        var unreviewed = 0
        var executables: [String] = []
    }
    @Published private(set) var summary = Summary()
    @Published private(set) var historyStatus = "本地历史加载中"
    @Published private(set) var protection: AuditProtectionSettings
    @Published private(set) var protectionStatus = "敏感目录保护未启用"
    private static let protectionKey = "audit.protection.v1"
    private let historyQueue = DispatchQueue(label: "com.laogu.ailock.audit-history")
    private let historyURL: URL
    private let defaults: UserDefaults
    private var clearedAt: Date?
    private var persistScheduled = false
    private struct History: Codable { let events: [FileAuditRecord]; let gaps: [String]; let reviewed: Set<UUID>; let clearedAt: Date?; let network: [NetworkAuditRecord]? }
    init(historyURL: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AILock/file-audit-history.json"),
         defaults: UserDefaults = .standard) {
        self.historyURL = historyURL
        self.defaults = defaults
        protection = defaults.data(forKey: Self.protectionKey).flatMap { try? JSONDecoder().decode(AuditProtectionSettings.self, from: $0) } ?? AuditProtectionSettings()
        protectionStatus = protection.mode == .off ? "敏感目录保护未启用" : "文件审计未连接；保护未生效"
        do {
            if FileManager.default.fileExists(atPath: historyURL.path) {
                let size = (try FileManager.default.attributesOfItem(atPath: historyURL.path)[.size] as? NSNumber)?.intValue ?? 0
                guard size <= 32 * 1024 * 1024 else { historyStatus = "本地历史超过大小限制，未加载"; return }
                let history = try JSONDecoder().decode(History.self, from: Data(contentsOf: historyURL))
                events = AuditRetention.trim(history.events, limit: Self.eventLimit)
                network = Self.retainedNetwork(history.network ?? [])
                clearedAt = history.clearedAt
                gaps = Array(history.gaps.suffix(20)); reviewed = history.reviewed.intersection(Set(events.map(\.id)))
                correlated = AuditCorrelation.correlatedIDs(files: events, network: network)
                summarize()
                if events.count != history.events.count || network.count != (history.network ?? []).count || reviewed.count != history.reviewed.count { persist() }
            }
            historyStatus = "本地历史：最近 7 天，最多 10000 条"
        } catch { historyStatus = "本地历史加载失败：" + error.localizedDescription }
        let retention = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            let retained = AuditRetention.trim(self.events, limit: Self.eventLimit), retainedNetwork = Self.retainedNetwork(self.network)
            guard retained.count != self.events.count || retainedNetwork.count != self.network.count else { return }
            self.events = retained; self.network = retainedNetwork
            self.correlated = AuditCorrelation.correlatedIDs(files: retained, network: retainedNetwork); self.summarize(); self.persist()
        }
        retentionTimer = retention; RunLoop.main.add(retention, forMode: .common)
    }
    private static func retainedNetwork(_ records: [NetworkAuditRecord]) -> [NetworkAuditRecord] {
        Array(records.filter { $0.date > Date().addingTimeInterval(-7 * 86400) }.prefix(networkLimit))
    }
    private func summarize() {
        var next = Summary()
        var executables = Set<String>()
        for record in events {
            if record.isAI && record.sensitiveReason != nil { next.aiSensitive += 1 }
            if record.decision == "denied" { next.denied += 1 }
            if !reviewed.contains(record.id) { next.unreviewed += 1 }
            executables.insert(record.executable)
        }
        next.executables = executables.sorted()
        if next != summary { summary = next }
    }
    func clearHistory() { clearedAt = Date(); events = []; network = []; correlated = []; gaps = []; reviewed = []; filtered = 0; pendingFiltered = 0; summarize(); persist() }
    func markReviewed(_ record: FileAuditRecord) { reviewed.insert(record.id); summarize(); persist() }
    /// Bursts of extension events are written at most every few seconds instead of once per fetch.
    private func schedulePersist() {
        guard !persistScheduled else { return }
        persistScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.persistScheduled = false; self?.persist() }
    }
    private func persist() {
        reviewed.formIntersection(Set(events.map(\.id)))
        let history = History(events: events, gaps: gaps, reviewed: reviewed, clearedAt: clearedAt, network: network)
        let url = historyURL
        historyQueue.async { [weak self] in
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let data = try JSONEncoder().encode(history)
                try data.write(to: url, options: [.atomic])
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                DispatchQueue.main.async { self?.historyStatus = "本地历史：最近 7 天，最多 10000 条" }
            } catch { DispatchQueue.main.async { self?.historyStatus = "本地历史保存失败：" + error.localizedDescription } }
        }
    }

    // MARK: Protection policy

    private static var home: String { FilesystemPath.canonical(URL(fileURLWithPath: NSHomeDirectory())).path }
    func updateProtection(_ settings: AuditProtectionSettings) {
        do { _ = try settings.policy(home: Self.home).validated() } catch { protectionStatus = error.localizedDescription; return }
        protection = settings
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.protectionKey) }
        if active { sendProtection() }
        else { protectionStatus = settings.mode == .off ? "敏感目录保护未启用" : "保护策略已保存；开始文件审计后生效" }
    }
    private func sendProtection() {
        guard let connection, let data = try? JSONEncoder().encode(protection.policy(home: Self.home)) else { return }
        let current = generation
        let report: (String) -> Void = { [weak self] message in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }; self.protectionStatus = message
        } }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ report("保护策略未能下发：" + $0.localizedDescription) }) as? AILockAuditIPC else { return }
        protectionStatus = "正在下发保护策略…"
        proxy.configureProtection(data) { _, message in report(message) }
    }

    // MARK: Connection

    private var connection: NSXPCConnection?
    private var timer: Timer?
    private var retentionTimer: Timer?
    private var cursor = "0"
    private var generation = UUID()
    private var fetching = false
    private var pendingFiltered: UInt64 = 0
    func start(root: URL) {
        guard !busy else { return }
        disconnect(); lines = []; cursor = "0"
        guard let team = AuditIPCIdentity.team() else { status = "文件审计需要有效团队签名"; return }
        let current = UUID(); generation = current
        let connection = NSXPCConnection(machServiceName: team + "." + AuditIPCIdentity.bundleID, options: .privileged)
        connection.setCodeSigningRequirement(AuditIPCIdentity.requirement(bundleID: AuditIPCIdentity.bundleID, team: team))
        connection.remoteObjectInterface = NSXPCInterface(with: AILockAuditIPC.self)
        let failed: (String) -> Void = { [weak self] message in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }; self.disconnect(); self.status = message
        } }
        connection.interruptionHandler = { failed("审计连接中断；请重新开始文件审计") }
        connection.invalidationHandler = { failed("审计连接已失效；采集已停止") }
        self.connection = connection; busy = true; status = "正在配置审计范围…"; connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ failed($0.localizedDescription) }) as? AILockAuditIPC else { failed("审计服务不可用"); return }
        proxy.configure(root: root.path) { [weak self] success, message in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }
            self.busy = false; self.status = message; self.active = success
            guard success else { self.disconnect(); self.status = message; return }
            if self.protection.mode != .off { self.sendProtection() }
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.fetch() }
            self.timer = timer; RunLoop.main.add(timer, forMode: .common); self.fetch()
        } }
    }
    func stop() { disconnect(); status = "审计连接已停止；扩展在连接失效后停止此会话采集" }
    private func disconnect() {
        generation = UUID(); timer?.invalidate(); timer = nil; active = false; busy = false; fetching = false
        connection?.invalidationHandler = nil; connection?.interruptionHandler = nil; connection?.invalidate(); connection = nil
        protectionStatus = protection.mode == .off ? "敏感目录保护未启用" : "文件审计未连接；保护未生效"
    }
    private func fetch() {
        guard active, !fetching, let connection else { return }
        let current = generation; fetching = true
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] error in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }; self.disconnect(); self.status = error.localizedDescription
        } }) as? AILockAuditIPC else { disconnect(); status = "审计服务不可用"; return }
        proxy.fetch(after: cursor) { [weak self] data, failure in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }; self.fetching = false
            guard let data, data.count <= 16 * 1024 * 1024, let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cursor = payload["cursor"] as? String, UInt64(cursor) != nil,
                  let events = payload["events"] as? [[String: Any]], events.count <= 500 else { self.disconnect(); self.status = failure ?? "审计返回的数据无效"; return }
            self.apply(payload, events: events, cursor: cursor)
            // A full page means the extension still holds a backlog; drain it without waiting for the timer.
            if events.count == 500 { DispatchQueue.main.async { [weak self] in self?.fetch() } }
        } }
    }
    private func apply(_ payload: [String: Any], events: [[String: Any]], cursor: String) {
        self.cursor = cursor
        var changed = false
        if payload["reset"] as? Bool == true { lines.insert("扩展交付窗口已重置", at: 0); gaps.append("扩展交付窗口已重置"); changed = true }
        if let gap = payload["deliveryGap"] as? String, gap != "0" { lines.insert("交付窗口遗漏 \(gap) 条；不是完整审计日志", at: 0); gaps.append("交付遗漏 \(gap) 条"); changed = true }
        if let value = payload["filtered"] as? String, let count = UInt64(value) { pendingFiltered &+= count }
        // An empty page must not publish anything: every published change re-renders the activity page.
        guard !events.isEmpty || changed else { return }
        var knownFiles = Set(self.events.map(\.id)), knownNetwork = Set(network.map(\.id))
        var newFiles: [FileAuditRecord] = [], newNetwork: [NetworkAuditRecord] = [], newLines: [String] = []
        let accepted: (Date) -> Bool = { [clearedAt] date in clearedAt.map { date > $0 } ?? true }
        for event in events {
            let kind = event["kind"] as? String ?? "未知事件"
            switch kind {
            case "kernel-events-dropped":
                gaps.append("系统事件存在序列缺口"); changed = true
                newLines.append("ES 客户端序列缺口：\(event["count"] ?? "未知")")
            case "network":
                if let record = NetworkAuditRecord(event), accepted(record.date), knownNetwork.insert(record.id).inserted { newNetwork.append(record) }
                newLines.append("network · PID \(event["pid"] ?? "?") · \(event["protocol"] ?? "") \(event["remote"] ?? "")")
            default:
                if let record = FileAuditRecord(event), accepted(record.date), knownFiles.insert(record.id).inserted { newFiles.append(record) }
                newLines.append("\(kind) · PID \(event["pid"] ?? "?") · \(event["path"] ?? "")" + (event["destinationPath"].map { " → \($0)" } ?? ""))
            }
        }
        if !newLines.isEmpty { lines = Array((newLines.reversed() + lines).prefix(500)) }
        if gaps.count > 20 { gaps = Array(gaps.suffix(20)) }
        if pendingFiltered > 0 { filtered &+= pendingFiltered; pendingFiltered = 0 }
        if !newFiles.isEmpty { self.events = AuditRetention.trim(newFiles.reversed() + self.events, limit: Self.eventLimit) }
        if !newNetwork.isEmpty { network = Self.retainedNetwork(newNetwork.reversed() + network) }
        if !newFiles.isEmpty || !newNetwork.isEmpty { correlated = AuditCorrelation.correlatedIDs(files: self.events, network: network); summarize(); changed = true }
        if changed { schedulePersist() }
    }
    deinit { timer?.invalidate(); retentionTimer?.invalidate(); connection?.invalidate() }
}
