import Foundation
import Combine

/// System-wide security events (logins, sudo, screen sharing, profiles, startup items, XProtect…) merged from
/// every extension session and kept on disk for 7 days. Not tied to the AI focus of the file audit.
final class SecurityTimeline: ObservableObject {
    static let shared = SecurityTimeline()
    static let limit = 3000
    @Published private(set) var events: [FileAuditRecord] = []
    @Published private(set) var status = "本地安全事件：最近 7 天"
    private let url: URL
    private let queue = DispatchQueue(label: "com.laogu.ailock.security-timeline")
    private var known = Set<UUID>()
    private var persistScheduled = false
    init(url: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AILock/security-timeline.json")) {
        self.url = url
        if FileManager.default.fileExists(atPath: url.path), let data = try? Data(contentsOf: url), data.count <= 16 * 1024 * 1024,
           let stored = try? JSONDecoder().decode([FileAuditRecord].self, from: data) {
            events = Self.retained(stored)
            known = Set(events.map(\.id))
        }
    }
    private static func retained(_ records: [FileAuditRecord]) -> [FileAuditRecord] {
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        return Array(records.filter { $0.date > cutoff }.sorted { $0.date > $1.date }.prefix(limit))
    }
    /// Newest first; duplicates from the audit and telemetry sessions share the extension's event ID.
    func ingest(_ records: [FileAuditRecord]) {
        let fresh = records.filter { $0.isSecurity && known.insert($0.id).inserted }
        guard !fresh.isEmpty else { return }
        events = Self.retained(fresh + events)
        schedulePersist()
    }
    func clear() { events = []; known = []; persist() }
    private func schedulePersist() {
        guard !persistScheduled else { return }
        persistScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.persistScheduled = false; self?.persist() }
    }
    private func persist() {
        let snapshot = events, url = url
        queue.async { [weak self] in
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                DispatchQueue.main.async { self?.status = "本地安全事件：最近 7 天" }
            } catch { DispatchQueue.main.async { self?.status = "安全事件保存失败：" + error.localizedDescription } }
        }
    }
}

/// Lightweight telemetry session with the audit extension: process identity for the process page and the
/// security timeline, without file auditing. Optional: when the extension is not installed or approved the
/// pages keep their local sampling, and this client backs off instead of retrying hard. Owners are page names;
/// the connection lives while at least one owner holds it.
final class ProcessTelemetryClient: ObservableObject {
    static let shared = ProcessTelemetryClient()
    @Published private(set) var snapshot: AuditProcessSnapshot?
    @Published private(set) var status = "未连接审计扩展；使用本地采样"
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    private var connection: NSXPCConnection?
    private var generation = UUID()
    private var owners = Set<String>()
    private var timer: Timer?
    private var fetching = false
    private var lastSnapshotFetch: TimeInterval = -.infinity
    private var fetchingEvents = false
    private var fetchingConnections = false
    private var lastConnectionsFetch: TimeInterval = -.infinity
    private var cursor = "0"
    private var retryAt: TimeInterval = 0
    private let retryInterval: TimeInterval = 60
    private var wantsSnapshot: Bool { owners.contains("processes") }
    private var wantsConnections: Bool { owners.contains("network") }
    /// Latest socket table from the extension; guarded because the observation service reads it from its own queue.
    private let connectionsLock = NSLock()
    private var latestConnections: (at: TimeInterval, snapshot: AuditConnectionSnapshot)?

    /// The extension's socket table when it is fresh; nil tells the observation service to use lsof.
    func freshConnectionSnapshot(maxAge: TimeInterval = 8) -> AuditConnectionSnapshot? {
        connectionsLock.lock(); defer { connectionsLock.unlock() }
        guard let latestConnections, ProcessInfo.processInfo.systemUptime - latestConnections.at <= maxAge else { return nil }
        return latestConnections.snapshot
    }

    func acquire(_ owner: String) {
        owners.insert(owner)
        if timer == nil {
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
            self.timer = timer; RunLoop.main.add(timer, forMode: .common)
        }
        tick()
    }

    func release(_ owner: String) {
        owners.remove(owner)
        if owner == "processes" { snapshot = nil }
        if owner == "network" { connectionsLock.lock(); latestConnections = nil; connectionsLock.unlock() }
        guard owners.isEmpty else { return }
        timer?.invalidate(); timer = nil
        disconnect(status: "进程遥测已停止")
    }

    /// Kept for callers that drive their own refresh loop; equivalent to one timer tick.
    func refresh() { tick() }

    func stop() { release("processes") }

    private func tick() {
        guard !owners.isEmpty else { return }
        if connection == nil {
            guard ProcessInfo.processInfo.systemUptime >= retryAt else { return }
            connect()
            return
        }
        if wantsSnapshot { fetch() }
        if wantsConnections { fetchConnections() }
        fetchEvents()
    }

    private func fetchConnections() {
        // The network recorder holds this all the time; a full socket scan every few seconds is enough for it.
        let now = ProcessInfo.processInfo.systemUptime
        guard connected, !fetchingConnections, now - lastConnectionsFetch >= 4.5, let connection else { return }
        lastConnectionsFetch = now
        let current = generation; fetchingConnections = true
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] error in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }
            self.disconnect(status: "进程遥测中断：" + error.localizedDescription)
            self.retryAt = ProcessInfo.processInfo.systemUptime + self.retryInterval
        } }) as? AILockAuditIPC else { return }
        proxy.connectionSnapshot { [weak self] data, _ in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }
            self.fetchingConnections = false
            guard let data, data.count <= 32 * 1024 * 1024, let snapshot = try? JSONDecoder().decode(AuditConnectionSnapshot.self, from: data) else { return }
            self.connectionsLock.lock(); self.latestConnections = (ProcessInfo.processInfo.systemUptime, snapshot); self.connectionsLock.unlock()
        } }
    }

    /// Rows are matched by PID and start time so a reused PID never inherits another process's identity.
    func descriptor(for pid: pid_t, start: Date?) -> AuditProcessDescriptor? {
        guard let descriptor = snapshot?.processes.first(where: { $0.pid == pid }), let start else { return nil }
        let expected = Int64((start.timeIntervalSince1970 * 1_000_000).rounded())
        return abs(descriptor.start - expected) <= 1_000 ? descriptor : nil
    }

    private func connect() {
        guard let team = AuditIPCIdentity.team() else { status = "进程遥测需要有效团队签名"; retryAt = .infinity; return }
        let current = UUID(); generation = current
        let connection = NSXPCConnection(machServiceName: team + "." + AuditIPCIdentity.bundleID, options: .privileged)
        connection.setCodeSigningRequirement(AuditIPCIdentity.requirement(bundleID: AuditIPCIdentity.bundleID, team: team))
        connection.remoteObjectInterface = NSXPCInterface(with: AILockAuditIPC.self)
        let failed: (String) -> Void = { [weak self] message in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }
            self.disconnect(status: message)
            self.retryAt = ProcessInfo.processInfo.systemUptime + self.retryInterval
        } }
        connection.interruptionHandler = { failed("进程遥测连接中断；使用本地采样") }
        connection.invalidationHandler = { failed("未连接审计扩展；使用本地采样") }
        self.connection = connection; connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ failed("未连接审计扩展；使用本地采样（\($0.localizedDescription)）") }) as? AILockAuditIPC else { failed("审计服务不可用"); return }
        status = "正在连接审计扩展…"; connecting = true
        proxy.configureTelemetry(true) { [weak self] success, message in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }
            guard success else { failed(message); return }
            self.connected = true; self.connecting = false; self.status = message; self.cursor = "0"
            if self.wantsSnapshot { self.fetch() }
            if self.wantsConnections { self.fetchConnections() }
            self.fetchEvents()
        } }
    }

    /// Security events delivered to this telemetry session; file events never arrive here.
    private func fetchEvents() {
        guard connected, !fetchingEvents, let connection else { return }
        let current = generation; fetchingEvents = true
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] error in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }
            self.disconnect(status: "进程遥测中断：" + error.localizedDescription)
            self.retryAt = ProcessInfo.processInfo.systemUptime + self.retryInterval
        } }) as? AILockAuditIPC else { return }
        proxy.fetch(after: cursor) { [weak self] data, _ in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }
            self.fetchingEvents = false
            guard let data, data.count <= 16 * 1024 * 1024, let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cursor = payload["cursor"] as? String, let events = payload["events"] as? [[String: Any]] else { return }
            self.cursor = cursor
            SecurityTimeline.shared.ingest(events.compactMap { FileAuditRecord($0) })
            if events.count == 500 { DispatchQueue.main.async { [weak self] in self?.fetchEvents() } }
        } }
    }

    private func fetch() {
        // The AI process watcher holds this for the app's lifetime; the extension rebuilds the whole table per call.
        let now = ProcessInfo.processInfo.systemUptime
        guard connected, !fetching, now - lastSnapshotFetch >= 3.5, let connection else { return }
        lastSnapshotFetch = now
        let current = generation; fetching = true
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] error in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }
            self.disconnect(status: "进程遥测中断：" + error.localizedDescription)
            self.retryAt = ProcessInfo.processInfo.systemUptime + self.retryInterval
        } }) as? AILockAuditIPC else { return }
        proxy.processSnapshot { [weak self] data, failure in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }
            self.fetching = false
            guard let data, data.count <= 32 * 1024 * 1024, let snapshot = try? JSONDecoder().decode(AuditProcessSnapshot.self, from: data) else {
                self.status = failure ?? "进程遥测返回的数据无效"; return
            }
            self.snapshot = snapshot
            self.status = "审计扩展提供签名身份与 AI 归属"
        } }
    }

    private func disconnect(status: String) {
        generation = UUID(); fetching = false; fetchingEvents = false; fetchingConnections = false; connected = false; connecting = false
        connectionsLock.lock(); latestConnections = nil; connectionsLock.unlock()
        connection?.invalidationHandler = nil; connection?.interruptionHandler = nil; connection?.invalidate(); connection = nil
        self.status = status
    }
}

/// A standing "always allow" answer for one AI tool and one protection rule. It lives in the app, not in the policy:
/// the extension still asks, and the app answers at once without showing the prompt.
struct AuditAllowRule: Codable, Equatable, Identifiable {
    let tool: String
    /// The protection rule a prompt was answered under; empty for an after-the-fact notification the user silenced.
    let rule: String
    /// The plain-language action shown in Settings ("访问你的 SSH 密钥").
    let title: String
    var id: String { tool + "\n" + rule + "\n" + title }
}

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
        var executables: [String] = []
    }
    @Published private(set) var summary = Summary()
    /// AI risky actions merged into incidents, newest first; rebuilt with the summary, never per render.
    @Published private(set) var incidents: [AuditThreatIncident] = []
    @Published private(set) var historyStatus = "本地历史加载中"
    @Published private(set) var protection: AuditProtectionSettings
    @Published private(set) var protectionStatus = "敏感目录保护未启用"
    /// "Ask" mode requests waiting for an answer, oldest first; the extension answers on its own at `respondBy`.
    @Published private(set) var prompts: [AuditPrompt] = []
    @Published private(set) var alwaysAllowed: [AuditAllowRule] = []
    private static let protectionKey = "audit.protection.v1"
    private static let alwaysAllowKey = "audit.alwaysAllow.v1"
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
        alwaysAllowed = defaults.data(forKey: Self.alwaysAllowKey).flatMap { try? JSONDecoder().decode([AuditAllowRule].self, from: $0) } ?? []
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
            executables.insert(record.executable)
        }
        next.executables = executables.sorted()
        if next != summary { summary = next }
        incidents = AuditThreatDigest.incidents(events)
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
    private static var appBundle: String { FilesystemPath.canonical(Bundle.main.bundleURL).path }
    func updateProtection(_ settings: AuditProtectionSettings) {
        do { _ = try settings.policy(home: Self.home, appBundle: Self.appBundle).validated() } catch { protectionStatus = error.localizedDescription; return }
        protection = settings
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.protectionKey) }
        if active { sendProtection() }
        else { protectionStatus = settings.mode == .off ? "敏感目录保护未启用" : "保护策略已保存；开始文件审计后生效" }
    }
    private func sendProtection() {
        guard let connection, let data = try? JSONEncoder().encode(protection.policy(home: Self.home, appBundle: Self.appBundle)) else { return }
        let current = generation
        let report: (String) -> Void = { [weak self] message in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }; self.protectionStatus = message
        } }
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ report("保护策略未能下发：" + $0.localizedDescription) }) as? AILockAuditIPC else { return }
        protectionStatus = "正在下发保护策略…"
        proxy.configureProtection(data) { _, message in report(message) }
    }

    /// The prompt leaves the queue at once; a late answer is refused by the extension, which has already allowed it.
    func answer(_ prompt: AuditPrompt, allow: Bool, remember: Bool) {
        prompts.removeAll { $0.id == prompt.id }
        guard let connection, let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in }) as? AILockAuditIPC else { return }
        proxy.answerPrompt(prompt.id, allow: allow, remember: remember) { _, _ in }
    }

    /// Allows this request and every later one from the same AI tool under the same rule, across restarts. Queued
    /// requests that the new rule covers are answered too.
    func alwaysAllow(_ prompt: AuditPrompt) {
        let rule = AuditAllowRule(tool: prompt.application, rule: prompt.rule, title: prompt.threat.title)
        if !alwaysAllowed.contains(rule) { alwaysAllowed.append(rule); saveAlwaysAllowed() }
        for queued in [prompt] + prompts.filter({ $0.id != prompt.id }) where allowsAlways(queued) { answer(queued, allow: true, remember: true) }
    }

    func removeAlwaysAllow(_ rule: AuditAllowRule) {
        alwaysAllowed.removeAll { $0 == rule }
        saveAlwaysAllowed()
    }

    private func allowsAlways(_ prompt: AuditPrompt) -> Bool {
        alwaysAllowed.contains { $0.tool == prompt.application && $0.rule == prompt.rule }
    }

    /// Actions that only reach the user after the fact cannot be allowed or blocked; the user can only stop hearing about them.
    func muteNotifications(tool: String, title: String) {
        let rule = AuditAllowRule(tool: tool, rule: "", title: title)
        if !alwaysAllowed.contains(rule) { alwaysAllowed.append(rule); saveAlwaysAllowed() }
    }

    func notificationsMuted(tool: String, title: String) -> Bool {
        alwaysAllowed.contains { $0.tool == tool && $0.rule.isEmpty && $0.title == title }
    }

    /// Standing answers for prompts the app raises itself (an AI-started program uploading a lot), listed and revoked
    /// in the same place as the extension's.
    func allowsAlways(tool: String, rule: String) -> Bool {
        alwaysAllowed.contains { $0.tool == tool && $0.rule == rule }
    }

    func addAlwaysAllow(_ rule: AuditAllowRule) {
        if !alwaysAllowed.contains(rule) { alwaysAllowed.append(rule); saveAlwaysAllowed() }
    }

    private func saveAlwaysAllowed() {
        if let data = try? JSONEncoder().encode(alwaysAllowed) { defaults.set(data, forKey: Self.alwaysAllowKey) }
    }

    // MARK: Connection

    private var connection: NSXPCConnection?
    private var timer: Timer?
    private var retentionTimer: Timer?
    private var cursor = "0"
    private var generation = UUID()
    private var fetching = false
    private var pendingFiltered: UInt64 = 0
    private var auditStartedAt = Date()
    /// The root the app wants audited. The page has no start button: the audit must survive the extension
    /// restarting (update, crash, reboot of sysextd) on its own, so failures reconnect until `stop()`.
    private var desiredRoot: URL?
    private var retryDelay: TimeInterval = 3
    private var retryWork: DispatchWorkItem?
    func start(root: URL) {
        guard !busy else { return }
        desiredRoot = root
        retryDelay = 3
        connect(root: root)
    }
    private func connect(root: URL) {
        retryWork?.cancel(); retryWork = nil
        auditStartedAt = Date()
        disconnect(); lines = []; cursor = "0"
        // Unsigned development builds can never reach the extension; retrying would only repeat the message.
        guard let team = AuditIPCIdentity.team() else { desiredRoot = nil; status = "文件审计需要有效团队签名"; return }
        let current = UUID(); generation = current
        let connection = NSXPCConnection(machServiceName: team + "." + AuditIPCIdentity.bundleID, options: .privileged)
        connection.setCodeSigningRequirement(AuditIPCIdentity.requirement(bundleID: AuditIPCIdentity.bundleID, team: team))
        connection.remoteObjectInterface = NSXPCInterface(with: AILockAuditIPC.self)
        let failed: (Bool, String) -> Void = { [weak self] interrupted, message in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }
            self.disconnect(); self.scheduleReconnect(interrupted: interrupted, reason: message)
        } }
        connection.interruptionHandler = { failed(true, "审计连接中断") }
        connection.invalidationHandler = { failed(false, "审计连接已失效") }
        self.connection = connection; busy = true; status = "正在配置审计范围…"; connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ failed(false, $0.localizedDescription) }) as? AILockAuditIPC else { failed(false, "审计服务不可用"); return }
        proxy.configure(root: root.path) { [weak self] success, message in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }
            self.busy = false; self.status = message; self.active = success
            if success && NotificationManager.shared.auditEnabled {
                NotificationManager.shared.requestAuthorization { _ in }
            }
            // A refused configuration (Full Disk Access missing, client limit) keeps its reason visible and retries quietly.
            guard success else { self.disconnect(); self.scheduleReconnect(interrupted: false, reason: message, keepReason: true); return }
            self.retryDelay = 3
            if self.protection.mode != .off { self.sendProtection() }
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.fetch() }
            self.timer = timer; RunLoop.main.add(timer, forMode: .common); self.fetch()
        } }
    }
    /// Backs off 3, 6, 12 … 60 s. The extension is replaced asynchronously after an update, so the first attempts may
    /// still meet the old process or none at all.
    private func scheduleReconnect(interrupted: Bool, reason: String, keepReason: Bool = false) {
        guard let root = desiredRoot else { status = reason; return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 60)
        if keepReason { status = reason }
        else { status = L10n.format(interrupted ? "审计连接中断；%{0} 秒后自动重连" : "审计连接已失效；%{0} 秒后自动重连", arguments: [String(Int(delay))]) }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.desiredRoot == root, !self.active, !self.busy else { return }
            self.connect(root: root)
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    func stop() {
        desiredRoot = nil; retryWork?.cancel(); retryWork = nil
        disconnect(); status = "审计连接已停止；扩展在连接失效后停止此会话采集"
    }
    private func disconnect() {
        generation = UUID(); timer?.invalidate(); timer = nil; active = false; busy = false; fetching = false
        connection?.invalidationHandler = nil; connection?.interruptionHandler = nil; connection?.invalidate(); connection = nil
        // The extension answers pending prompts itself once this session is gone.
        if !prompts.isEmpty { prompts = [] }
        protectionStatus = protection.mode == .off ? "敏感目录保护未启用" : "文件审计未连接；保护未生效"
    }
    private func fetch() {
        guard active, !fetching, let connection else { return }
        let current = generation; fetching = true
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] error in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }; self.disconnect(); self.scheduleReconnect(interrupted: false, reason: error.localizedDescription)
        } }) as? AILockAuditIPC else { disconnect(); scheduleReconnect(interrupted: false, reason: "审计服务不可用"); return }
        proxy.fetch(after: cursor) { [weak self] data, failure in DispatchQueue.main.async {
            guard let self, self.generation == current else { return }; self.fetching = false
            guard let data, data.count <= 16 * 1024 * 1024, let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cursor = payload["cursor"] as? String, UInt64(cursor) != nil,
                  let events = payload["events"] as? [[String: Any]], events.count <= 500 else {
                self.disconnect(); self.scheduleReconnect(interrupted: false, reason: failure ?? "审计返回的数据无效", keepReason: true); return
            }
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
        let expired = prompts.filter { $0.respondBy < Date().addingTimeInterval(-5) }.map(\.id)
        if !expired.isEmpty { prompts.removeAll { expired.contains($0.id) } }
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
            case "auth-prompt":
                if let prompt = AuditPrompt(event), prompt.respondBy > Date(), !prompts.contains(where: { $0.id == prompt.id }) {
                    if allowsAlways(prompt) { answer(prompt, allow: true, remember: true) } else { prompts.append(prompt) }
                }
            case "auth-prompt-closed":
                if let id = event["promptID"] as? String, prompts.contains(where: { $0.id == id }) { prompts.removeAll { $0.id == id } }
            default:
                if let record = FileAuditRecord(event), accepted(record.date), knownFiles.insert(record.id).inserted { newFiles.append(record) }
                newLines.append("\(kind) · PID \(event["pid"] ?? "?") · \(event["path"] ?? "")" + (event["destinationPath"].map { " → \($0)" } ?? ""))
            }
        }
        if !newLines.isEmpty { lines = Array((newLines.reversed() + lines).prefix(500)) }
        SecurityTimeline.shared.ingest(newFiles)
        if gaps.count > 20 { gaps = Array(gaps.suffix(20)) }
        if pendingFiltered > 0 { filtered &+= pendingFiltered; pendingFiltered = 0 }
        if !newFiles.isEmpty {
            self.events = AuditRetention.trim(newFiles.reversed() + self.events, limit: Self.eventLimit)
            NotificationManager.shared.reportAudit(newFiles.filter { $0.date >= auditStartedAt })
        }
        if !newNetwork.isEmpty { network = Self.retainedNetwork(newNetwork.reversed() + network) }
        if !newFiles.isEmpty || !newNetwork.isEmpty { correlated = AuditCorrelation.correlatedIDs(files: self.events, network: network); summarize(); changed = true }
        if changed { schedulePersist() }
    }
    deinit { timer?.invalidate(); retentionTimer?.invalidate(); connection?.invalidate() }
}
