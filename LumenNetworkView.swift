import AppKit
import SwiftUI
import Darwin

// ============================================================================
//  网络活动
//  后台持续记录所有程序的联网情况：一个程序一条记录，同一地址只记一次。
//  AI 启动的程序短时间内大量上传时弹窗询问；其他程序只记录。
// ============================================================================

struct NetworkRate: Equatable {
    var down: Double
    var up: Double
}

/// A program started by an AI tool that is sending a lot of data. The program is paused while the prompt waits, so
/// nothing more goes out; blocking ends it, and what was already sent stays sent.
struct NetworkUploadPrompt: Identifiable, Equatable {
    /// The burst this prompt is about.
    let id: UUID
    let pid: pid_t
    let start: Date?
    let programID: String
    let program: String
    let executable: String?
    let aiTool: String
    let bytes: Int64
    let seconds: Int
    let destinations: [String]
    var rule: String { "bulk-upload:" + program }
    var askedAt = Date()
    /// Stopped with SIGSTOP until answered; apps are left running, since a paused app hangs its windows.
    var paused = false
    var evidence: AuditUploadEvidence?
}

enum NetworkUploadAnswer { case block, allow, allowAlways }

final class NetworkActivityRecorder: ObservableObject {
    static let shared = NetworkActivityRecorder()
    static let uploadThreshold: Int64 = 20 * 1024 * 1024
    static let uploadWindow: TimeInterval = 60
    static let allowTitle = "大量上传数据"

    @Published private(set) var programs: [NetworkProgram] = []
    @Published private(set) var live = Set<String>()
    @Published private(set) var connected = Set<String>()
    @Published private(set) var rates: [String: NetworkRate] = [:]
    @Published private(set) var total: NetworkRate?
    @Published private(set) var status = "正在读取连接…"
    @Published private(set) var sampledAt: Date?
    @Published private(set) var paused = false
    @Published private(set) var uploadPrompts: [NetworkUploadPrompt] = []
    /// Program ids whose processes are being ended right now.
    @Published private(set) var ending = Set<String>()

    private struct ProcessIdentity {
        let programID: String
        let executable: String?
        let start: Date?
        var aiTool: String?
        var aiSelf = false
        var proxyPorts = Set<Int>()
    }

    private var ledger = NetworkActivityLedger()
    /// Bytes between two programs on this Mac are set aside unless the peer is a proxy.
    private let traffic = ProcessNetworkMonitor(interval: 2) { flow in
        NetworkProxyService.shared.isLocal(protocolName: flow.protocolName, local: flow.local, remote: flow.remote, interface: flow.interface)
    }
    private let queue = DispatchQueue(label: "com.laogu.ailock.network-recorder", qos: .utility)
    private let storeQueue = DispatchQueue(label: "com.laogu.ailock.network-store", qos: .utility)
    private let url: URL
    private var timer: Timer?
    private var started = false
    private var sampling = false
    private var lastSample = Date.distantPast
    private var lastSampleFromExtension = false
    /// From the latest socket snapshot, which carries full paths and AI attribution.
    private var snapshotProcesses: [pid_t: ProcessIdentity] = [:]
    /// Processes that only showed up in the traffic counters.
    private var resolvedProcesses: [pid_t: ProcessIdentity] = [:]
    /// Per process instance: when, how much went onto the network, and how much of it went where.
    private struct UploadSlice {
        let date: Date
        var bytes: Int64 = 0
        var destinations: [String: Int64] = [:]
        var proxyBytes: [Int: Int64] = [:]
    }
    private var windows: [String: [UploadSlice]] = [:]
    private var clientUploads: [Int: Date] = [:]
    private var reported = Set<String>()
    private var dirty = false
    private var savedAt = Date()
    /// Internet addresses each AI tool's programs have reached, kept beyond the records so "new" stays new.
    private var knownAIHosts: [String: Set<String>] = [:]
    private static let knownHostsKey = "network.aiKnownHosts.v1"
    private static let knownHostsLimit = 5000
    /// When real destinations behind proxies were first recorded; for three days after, they are only learned.
    private static let proxyLearningKey = "network.proxyDestinationsSince"
    private static let proxyLearningPeriod: TimeInterval = 3 * 86400
    private let proxyDestinationsSince: Date
    private var novelReportedAt: [String: Date] = [:]
    static let novelTitle = "连接以前没连过的地址"

    init(url: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AILock/network-activity.json")) {
        self.url = url
        let since = UserDefaults.standard.object(forKey: Self.proxyLearningKey) as? Date ?? Date()
        UserDefaults.standard.set(since, forKey: Self.proxyLearningKey)
        proxyDestinationsSince = since
        if let data = try? Data(contentsOf: url), data.count <= 32 * 1024 * 1024,
           let stored = try? JSONDecoder().decode([NetworkProgram].self, from: data) {
            ledger = NetworkActivityLedger(programs: stored)
            // A prompt cannot survive a restart; its burst stays in the record as answered by nobody.
            for program in stored {
                for burst in program.bursts where burst.outcome == "等待你的选择" { ledger.update(burst: burst.id, id: program.id, outcome: "未回答") }
            }
            ledger.trim(now: Date())
            programs = ledger.programs.values.sorted { $0.lastSeen > $1.lastSeen }
        }
        // The first run with novelty tracking takes everything already recorded as known.
        if let stored = UserDefaults.standard.dictionary(forKey: Self.knownHostsKey) as? [String: [String]] {
            knownAIHosts = stored.mapValues(Set.init)
        } else {
            knownAIHosts = ledger.knownAIHosts()
            saveKnownHosts()
        }
    }

    private func saveKnownHosts() {
        let trimmed = knownAIHosts.mapValues { Array($0.prefix(Self.knownHostsLimit)) }
        UserDefaults.standard.set(trimmed, forKey: Self.knownHostsKey)
    }

    /// One notification per AI tool and hour at most; the addresses are marked on the network page either way.
    private func reportNovel(_ novel: [(tool: String, program: String, endpoint: String)]) {
        saveKnownHosts()
        let now = Date()
        for (tool, items) in Dictionary(grouping: novel, by: { $0.tool }) {
            guard now.timeIntervalSince(novelReportedAt[tool] ?? .distantPast) >= 3600,
                  !AuditExtensionClient.shared.notificationsMuted(tool: tool, title: Self.novelTitle) else { continue }
            novelReportedAt[tool] = now
            NotificationManager.shared.reportNovelDestinations(tool: tool, lines: items.prefix(3).map { $0.program + " → " + $0.endpoint }, count: items.count)
        }
    }

    /// Runs for the life of the app, whether or not the page is open.
    func start() {
        guard !started else { return }
        started = true
        ProcessTelemetryClient.shared.acquire("network")
        // The extension's root-level socket table replaces lsof whenever it is fresh.
        NetworkObservationService.shared.alternateSource = { ProcessTelemetryClient.shared.freshConnectionSnapshot().map(NetworkConnection.from) }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.resumeAll(); self?.save(wait: true)
        }
        resume()
    }

    func setPaused(_ value: Bool) {
        paused = value
        if value {
            timer?.invalidate(); timer = nil; traffic.stop()
            rates = [:]; total = nil
            resetWindows()
            status = "已暂停记录"
        } else {
            resume()
        }
    }

    private func resume() {
        guard started, !paused, timer == nil else { return }
        traffic.start()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        tick()
    }

    func clear() {
        ledger.clear()
        resetWindows()
        publish()
        save()
    }

    func program(_ id: String) -> NetworkProgram? { ledger.programs[id] }

    private func tick() {
        let now = Date()
        applyTraffic(traffic.drainBytes(), rates: traffic.currentRates(), at: now)
        // lsof is heavier than the extension's socket table, so the fallback samples less often.
        if !sampling, now.timeIntervalSince(lastSample) >= (lastSampleFromExtension ? 5 : 15) { sample() }
        expirePrompts()
        if dirty, now.timeIntervalSince(savedAt) >= 30 { save() }
    }

    private func sample() {
        sampling = true
        queue.async { [weak self] in
            // Proxied sockets are resolved here, where asking the proxy may block for a moment.
            let result = Result { try NetworkObservationService.shared.observation(maxAge: 3) }.map { observation in
                NetworkObservation(connections: NetworkProxyService.shared.annotate(observation.connections), sampledAt: observation.sampledAt,
                                   age: observation.age, coverage: observation.coverage, fromExtension: observation.fromExtension)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.sampling = false
                self.lastSample = Date()
                guard !self.paused else { return }
                switch result {
                case .success(let observation): self.ingest(observation)
                case .failure(let error): self.status = "读取连接失败，保留已有记录：\(error.localizedDescription)"
                }
            }
        }
    }

    private func ingest(_ observation: NetworkObservation) {
        lastSampleFromExtension = observation.fromExtension
        ledger.ingest(observation.connections, at: observation.sampledAt)
        let novel = ledger.takeNovel(known: &knownAIHosts, learningProxied: Date().timeIntervalSince(proxyDestinationsSince) < Self.proxyLearningPeriod)
        if !novel.isEmpty { reportNovel(novel) }
        var processes: [pid_t: ProcessIdentity] = [:]
        let proxyPorts = NetworkProxyService.shared.currentTable.inboundPorts
        for connection in observation.connections where connection.pid > 0 {
            let id = NetworkActivityLedger.id(executable: connection.executable, process: connection.process)
            var identity = processes[connection.pid] ?? ProcessIdentity(programID: id, executable: connection.executable, start: connection.processStartTime)
            if let root = connection.aiRootExecutable {
                identity.aiTool = AuditAIRules.displayName(executable: root)
                identity.aiSelf = connection.attribution == "self"
            }
            if connection.state == "LISTEN", let port = ProxyTable.split(connection.local)?.port, proxyPorts.contains(port) {
                identity.proxyPorts.insert(port)
            }
            processes[connection.pid] = identity
        }
        snapshotProcesses = processes
        sampledAt = observation.sampledAt
        status = observation.fromExtension
            ? "记录所有程序的联网情况 · 每 5 秒一次 · 保留 7 天"
            : "记录所有程序的联网情况 · 每 15 秒一次（审计扩展未连接，可能漏记很短的连接） · 保留 7 天"
        ledger.trim(now: Date())
        dirty = true
        publish()
    }

    private func publish() {
        programs = ledger.programs.values.sorted { $0.lastSeen > $1.lastSeen }
        live = ledger.live
        connected = ledger.connected
        ModuleBadgeCenter.shared.report(.network, programs.reduce(0) { $0 + $1.bursts.filter(\.countsToday).count })
    }

    // MARK: Traffic and large uploads

    private func identity(_ pid: pid_t) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { resolvedProcesses.removeValue(forKey: pid); return nil }
        let start = Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
        if let identity = snapshotProcesses[pid], identity.start == start { return identity }
        if let descriptor = ProcessTelemetryClient.shared.descriptor(for: pid, start: start),
           descriptor.start == Int64((start.timeIntervalSince1970 * 1_000_000).rounded()),
           !descriptor.executable.isEmpty, let root = descriptor.aiRootExecutable {
            return ProcessIdentity(programID: NetworkActivityLedger.id(executable: descriptor.executable, process: ""),
                                   executable: descriptor.executable, start: start, aiTool: AuditAIRules.displayName(executable: root),
                                   aiSelf: descriptor.attribution == "self")
        }
        if let cached = resolvedProcesses[pid], cached.start == start { return cached }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let path = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
        let name = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard path != nil || !name.isEmpty else { return nil }
        if resolvedProcesses.count > 2000 { resolvedProcesses = [:] }
        let identity = ProcessIdentity(programID: NetworkActivityLedger.id(executable: path, process: name), executable: path, start: start)
        resolvedProcesses[pid] = identity
        return identity
    }

    private func applyTraffic(_ bytes: [pid_t: NetTopParser.Sample], rates processRates: [pid_t: ProcessNetworkMonitor.Rate], at now: Date) {
        var programRates: [String: NetworkRate] = [:]
        for (pid, rate) in processRates where rate.down > 0 || rate.up > 0 {
            guard let identity = identity(pid) else { continue }
            programRates[identity.programID, default: NetworkRate(down: 0, up: 0)].down += max(0, rate.down)
            programRates[identity.programID, default: NetworkRate(down: 0, up: 0)].up += max(0, rate.up)
        }
        if programRates != rates { rates = programRates }
        let nextTotal = traffic.networkRate().map { NetworkRate(down: $0.down, up: $0.up) }
        if nextTotal != total { total = nextTotal }
        windows = windows.compactMapValues { window in
            let recent = window.filter { now.timeIntervalSince($0.date) < Self.uploadWindow }
            return recent.isEmpty ? nil : recent
        }
        reported.formIntersection(windows.keys)
        clientUploads = clientUploads.filter { now.timeIntervalSince($0.value) < Self.uploadWindow }
        var pending: [(pid_t, ProcessIdentity, [UploadSlice], Int64)] = []
        let proxyPorts = NetworkProxyService.shared.currentTable.inboundPorts
        for (pid, sample) in bytes {
            guard let identity = identity(pid) else { continue }
            ledger.addTraffic(id: identity.programID, executable: identity.executable, received: sample.bytesIn, sent: sample.bytesOut, local: sample.localBytes, at: now)
            dirty = true
            // Process totals without a socket can include local IPC. Only attributed flows can trigger a prompt.
            guard let start = identity.start, sample.bytesOut > 0 else { continue }
            var slice = UploadSlice(date: now)
            for flow in sample.flows where flow.bytesOut > 0 {
                guard let peer = ProxyTable.split(flow.remote), peer.port > 0, !["", "*", "0.0.0.0", "::"].contains(peer.host),
                      case .network(let target, let via) = NetworkProxyService.shared.route(protocolName: flow.protocolName,
                          local: flow.local, remote: flow.remote, interface: flow.interface) else { continue }
                let count = Int64(clamping: flow.bytesOut)
                slice.bytes += count
                slice.destinations[Self.label(target: target, remote: flow.remote, via: via), default: 0] += count
                if ProxyTable.isLoopback(host: peer.host), proxyPorts.contains(peer.port) {
                    slice.proxyBytes[peer.port, default: 0] += count
                }
            }
            guard slice.bytes > 0 else { continue }
            let instance = "\(pid)@\(start.timeIntervalSince1970):" + (identity.executable ?? identity.programID)
            windows[instance, default: []].append(slice)
            let window = windows[instance] ?? []
            let sent = window.reduce(0) { $0 + $1.bytes }
            guard sent >= Self.uploadThreshold else { continue }
            for port in proxyPorts where window.reduce(0, { $0 + ($1.proxyBytes[port] ?? 0) }) >= Self.uploadThreshold {
                clientUploads[port] = now
            }
            if reported.insert(instance).inserted { pending.append((pid, identity, window, sent)) }
        }
        // Re-arm after a quiet window, including ticks with no outgoing bytes.
        reported = reported.filter { (windows[$0]?.reduce(0) { $0 + $1.bytes } ?? 0) >= Self.uploadThreshold }
        for (pid, identity, window, sent) in pending {
            var byDestination: [String: Int64] = [:]
            for entry in window { for (label, bytes) in entry.destinations { byDestination[label, default: 0] += bytes } }
            let named = byDestination.sorted { $0.value > $1.value }.prefix(5).map { UnitFormat.bytes(UInt64(max(0, $0.value))) + " → " + $0.key }
            let relay = identity.aiTool == nil && identity.proxyPorts.contains { clientUploads[$0] != nil }
            report(pid: pid, identity: identity, bytes: sent, seconds: min(60, max(2, Int(now.timeIntervalSince(window[0].date)) + 2)),
                   destinations: named, relay: relay, at: now)
        }
    }

    private func resetWindows() {
        windows = [:]
        reported = []
        clientUploads = [:]
    }

    /// "app.devin.ai:443 (Clash Verge)" when the proxy named the destination, "127.0.0.1:7890 (Clash Verge)" when it did not.
    private static func label(target: String?, remote: String, via: String?) -> String {
        guard let via else { return remote }
        return (target ?? remote) + " (" + via + ")"
    }

    private func report(pid: pid_t, identity: ProcessIdentity, bytes: Int64, seconds: Int, destinations: [String], relay: Bool, at now: Date) {
        var burst = NetworkUploadBurst(id: UUID(), date: now, bytes: bytes, seconds: seconds, destinations: destinations, outcome: "仅记录",
                                       pid: pid, processStart: identity.start, executable: identity.executable,
                                       aiTool: identity.aiTool, aiSelf: identity.aiSelf, relay: relay)
        // The AI tool's own traffic is its service talking to its vendor; programs it starts are what it does on your machine.
        if let tool = identity.aiTool, !identity.aiSelf, !uploadPrompts.contains(where: { $0.pid == pid && $0.start == identity.start }) {
            let name = NetworkActivityLedger.name(id: identity.programID)
            var prompt = NetworkUploadPrompt(id: burst.id, pid: pid, start: identity.start, programID: identity.programID, program: name,
                                             executable: identity.executable, aiTool: tool, bytes: bytes, seconds: seconds, destinations: burst.destinations)
            if AuditExtensionClient.shared.allowsAlways(tool: tool, rule: prompt.rule) {
                burst.outcome = "总是允许"
            } else {
                burst.outcome = "等待你的选择"
                prompt.paused = !(identity.executable ?? "").contains(".app/") && Self.signal(SIGSTOP, pid: pid, start: identity.start)
                uploadPrompts.append(prompt)
            }
        }
        ledger.record(burst, id: identity.programID, executable: identity.executable)
        dirty = true
        publish()
        guard !relay, let start = identity.start else { return }
        let id = burst.id, programID = identity.programID
        ProcessTelemetryClient.shared.uploadEvidence(pid: pid, start: start, before: now) { [weak self] evidence in
            guard let self, self.ledger.attach(evidence, burst: id, id: programID) else { return }
            if let index = self.uploadPrompts.firstIndex(where: { $0.id == id }) { self.uploadPrompts[index].evidence = evidence }
            self.dirty = true
            self.publish()
        }
    }

    func answer(_ prompt: NetworkUploadPrompt, _ answer: NetworkUploadAnswer) {
        uploadPrompts.removeAll { $0.id == prompt.id }
        let outcome: String
        switch answer {
        case .block: outcome = Self.terminate(pid: prompt.pid, start: prompt.start) ? "你已拦截" : "未回答，程序已结束"
        case .allow:
            resume(prompt)
            outcome = "你已放行"
        case .allowAlways:
            resume(prompt)
            let rule = AuditAllowRule(tool: prompt.aiTool, rule: prompt.rule, title: Self.allowTitle)
            // Allowed now; the standing rule waits for the owner's confirmation.
            outcome = AuditExtensionClient.shared.allowsAlways(tool: rule.tool, rule: rule.rule) ? "总是允许" : "你已放行"
            AuditExtensionClient.shared.addAlwaysAllow(rule) { [weak self] in
                guard let self else { return }
                for queued in self.uploadPrompts where queued.aiTool == prompt.aiTool && queued.rule == prompt.rule { self.answer(queued, .allowAlways) }
            }
        }
        ledger.update(burst: prompt.id, id: prompt.programID, outcome: outcome)
        dirty = true
        publish()
    }

    /// A prompt about a program that has already exited has nothing left to decide. One that paused its program waits
    /// a minute at most, then follows the timeout setting of AI protection, so an AI task is never left frozen.
    private func expirePrompts() {
        for prompt in uploadPrompts where !Self.alive(pid: prompt.pid, start: prompt.start) {
            uploadPrompts.removeAll { $0.id == prompt.id }
            ledger.update(burst: prompt.id, id: prompt.programID, outcome: "未回答，程序已结束")
            dirty = true
            publish()
        }
        for prompt in uploadPrompts where prompt.paused && Date().timeIntervalSince(prompt.askedAt) >= Self.pauseLimit {
            uploadPrompts.removeAll { $0.id == prompt.id }
            let blocks = AuditExtensionClient.shared.protection.timeoutBlocks
            if blocks { _ = Self.terminate(pid: prompt.pid, start: prompt.start) } else { resume(prompt) }
            ledger.update(burst: prompt.id, id: prompt.programID, outcome: blocks ? "超时拦截" : "超时放行")
            dirty = true
            publish()
        }
    }
    static let pauseLimit: TimeInterval = 60

    private func resume(_ prompt: NetworkUploadPrompt) {
        if prompt.paused { _ = Self.signal(SIGCONT, pid: prompt.pid, start: prompt.start) }
    }

    /// Nothing stays paused once AI Lock is gone.
    private func resumeAll() { for prompt in uploadPrompts { resume(prompt) } }

    /// The PID is checked against its start time first, so a reused PID is never signalled.
    private static func signal(_ signal: Int32, pid: pid_t, start: Date?) -> Bool {
        guard start != nil, alive(pid: pid, start: start) else { return false }
        return kill(pid, signal) == 0
    }

    private static func alive(pid: pid_t, start: Date?) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        guard let start else { return true }
        let actual = TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
        return abs(actual - start.timeIntervalSince1970) < 0.001
    }

    /// The PID is checked against its start time first, so a reused PID is never killed.
    private static func terminate(pid: pid_t, start: Date?) -> Bool {
        guard start != nil, alive(pid: pid, start: start) else { return false }
        return kill(pid, SIGKILL) == 0
    }

    // MARK: Ending programs

    func isRunning(_ programID: String) -> Bool { live.contains(programID) || rates[programID] != nil }

    /// What ending a row hits right now. An app loses every process in its bundle, because a helper ended alone is
    /// simply restarted by its app; anything else loses only the instances seen on the network.
    func runningProcesses(of programID: String) -> [MonitoredProcess] {
        let belongs = { (process: MonitoredProcess) in
            NetworkActivityLedger.id(executable: process.executablePath.isEmpty ? nil : process.executablePath, process: process.name) == programID
        }
        if programID.lowercased().hasSuffix(".app") { return ProcessMonitor().sample().filter(belongs) }
        var starts: [pid_t: Date?] = [:]
        for (pid, identity) in resolvedProcesses where identity.programID == programID { starts[pid] = identity.start }
        for (pid, identity) in snapshotProcesses where identity.programID == programID { starts[pid] = identity.start }
        guard !starts.isEmpty else { return [] }
        return ProcessMonitor().sample(only: Set(starts.keys)).filter { process in
            if let expected = starts[process.pid] ?? nil, let actual = process.startTime { return abs(expected.timeIntervalSince(actual)) < 0.001 }
            return belongs(process)
        }
    }

    func end(programID: String, targets: [MonitoredProcess], failed: @escaping (String) -> Void) {
        guard ending.insert(programID).inserted else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let count = ProcessBulkCloser.close(targets).filter { !$0.exited }.count
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.ending.remove(programID)
                self.lastSample = .distantPast
                if count > 0 { failed(L10n.format("有 %{0} 个程序没能结束：可能受系统保护，或已经换成了别的程序。", arguments: [String(count)])) }
            }
        }
    }

    private func save(wait: Bool = false) {
        dirty = false
        savedAt = Date()
        let snapshot = Array(ledger.programs.values), url = url
        let write = {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch { log("网络活动记录保存失败：\(error.localizedDescription)") }
        }
        if wait { storeQueue.sync(execute: write) } else { storeQueue.async(execute: write) }
    }
}

// ============================================================================
// MARK: - 页面
// ============================================================================

private struct ProgramSelection: Identifiable { let id: String }

struct LumenNetworkView: View {
    @ObservedObject private var localizationState = LumenLanguageState.shared
    @ObservedObject private var recorder = NetworkActivityRecorder.shared
    @State private var search = ""
    @State private var period = "今天"
    @State private var scope = "所有范围"
    @State private var onlyAI = false
    @State private var sort = "最近活动"
    @State private var selection: ProgramSelection?
    @State private var confirmClear = false
    @State private var endDialog: NetworkEndDialog?

    private static let periods = ["正在联网", "今天", "全部记录"]
    private static let scopes = ["所有范围", "外网", "经代理", "局域网", "本机", "监听"]
    private static let sorts = ["最近活动", "上传最多", "地址最多", "名称"]

    private static let columns: [ColumnSpec] = [
        .flex("程序", min: 200, ideal: 260),
        .fixed("最近活动", 96),
        .fixed("地址数", 48, alignment: .trailing, numeric: true),
        .fixed("范围", 118),
        .fixed("已上传", 78, alignment: .trailing, numeric: true),
        .fixed("已下载", 78, alignment: .trailing, numeric: true),
        .fixed("首次出现", 96, alignment: .trailing)
    ]

    var body: some View {
        let _ = localizationState.revision
        ModulePage(
            module: .network,
            subtitle: L10n.text(recorder.status),
            trailing: { actions },
            footer: { footer },
            content: { content }
        )
        .sheet(item: $selection) { selection in
            NetworkProgramDetailView(programID: selection.id) { self.selection = nil }
        }
        .alert(L10n.text("清空网络记录？"), isPresented: $confirmClear) {
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("清空"), role: .destructive) { recorder.clear() }
        } message: {
            Text(L10n.text("会删除最近 7 天记下的所有程序和地址，之后重新开始记录。"))
        }
    }

    @ViewBuilder
    private var actions: some View {
        Button(L10n.text("网络诊断")) { _ = DashboardWindow.open(.networkDiagnostics) }
            .lumenButton(.secondary, icon: "dot.radiowaves.left.and.right")
        Button(L10n.text(recorder.paused ? "继续记录" : "暂停记录")) { recorder.setPaused(!recorder.paused) }
            .lumenButton(.secondary, icon: recorder.paused ? "play" : "pause")
    }

    private var content: some View {
        VStack(spacing: 0) {
            summaryStrip
            toolbar
            table
        }
    }

    // ---------------------------------------------------------------- 概览

    private var today: Date { Calendar.current.startOfDay(for: Date()) }

    private var summaryStrip: some View {
        let today = self.today
        let seenToday = recorder.programs.filter { $0.lastSeen >= today }
        let bursts = recorder.programs.reduce(0) { $0 + $1.bursts.filter(\.countsToday).count }
        return HStack(spacing: Lumen.Metrics.s3) {
            tile("今天联网的程序", "\(seenToday.count)", symbol: "app.connected.to.app.below.fill")
            tile("正在联网", "\(recorder.connected.count)", symbol: "arrow.left.arrow.right")
            tile("AI 相关程序", "\(seenToday.filter { $0.aiTool != nil }.count)", symbol: "sparkles")
            tile("今天大量上传", "\(bursts)", symbol: "icloud.and.arrow.up", tone: bursts > 0 ? Lumen.Palette.cautionInk : Lumen.Palette.text)
            tile("实时速度", recorder.total.map { "↑ " + UnitFormat.rate($0.up) + "   ↓ " + UnitFormat.rate($0.down) } ?? "—", symbol: "speedometer")
        }
        .padding(.horizontal, Lumen.Metrics.pageInset)
        .padding(.bottom, Lumen.Metrics.s3)
    }

    private func tile(_ label: String, _ value: String, symbol: String, tone: Color = Lumen.Palette.text) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Lumen.Palette.textFaint)
                MicroText(label)
            }
            MonoText(text: value, size: 15, weight: .light, color: tone)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .lumenPanel()
    }

    // ---------------------------------------------------------------- 工具栏

    private var toolbar: some View {
        ModuleToolbar {
            SearchBox(placeholder: "程序 / 地址 / 端口", text: $search, width: 220)
            filterMenu
            Spacer(minLength: 8)
            Button(L10n.text("导出")) { export() }
                .lumenButton(.secondary, icon: "square.and.arrow.up", compact: true)
                .disabled(visible.isEmpty)
            Button(L10n.text("清空记录")) { confirmClear = true }
                .lumenButton(.secondary, icon: "trash", compact: true)
                .disabled(recorder.programs.isEmpty)
        }
    }

    private var activeFilterCount: Int {
        [period != "今天", scope != "所有范围", onlyAI, sort != "最近活动"].filter { $0 }.count
    }

    private var filterMenu: some View {
        Menu {
            Picker(L10n.text("显示"), selection: $period) {
                ForEach(Self.periods, id: \.self) { Text(L10n.text($0)).tag($0) }
            }
            Picker(L10n.text("网络范围"), selection: $scope) {
                ForEach(Self.scopes, id: \.self) { Text(L10n.text($0)).tag($0) }
            }
            Toggle(L10n.text("只看 AI 相关程序"), isOn: $onlyAI)
            Picker(L10n.text("排序方式"), selection: $sort) {
                ForEach(Self.sorts, id: \.self) { Text(L10n.text($0)).tag($0) }
            }
            if activeFilterCount > 0 {
                Divider()
                Button(L10n.text("清除全部筛选")) { period = "今天"; scope = "所有范围"; onlyAI = false; sort = "最近活动" }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 11, weight: .semibold))
                Text(L10n.text("筛选"))
                    .font(.system(size: 11.5 * Lumen.scale))
                if activeFilterCount > 0 {
                    Text("\(activeFilterCount)")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 15, height: 15)
                        .background(Lumen.Palette.active, in: Circle())
                }
            }
            .foregroundStyle(activeFilterCount > 0 ? Lumen.Palette.activeInk : Lumen.Palette.text)
            .padding(.horizontal, 11)
            .frame(height: Lumen.Metrics.hField)
            .background(Lumen.Palette.raised, in: RoundedRectangle(cornerRadius: Lumen.Metrics.rControl, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Lumen.Metrics.rControl, style: .continuous)
                .strokeBorder(activeFilterCount > 0 ? Lumen.Palette.active.opacity(0.35) : Lumen.Palette.hairlineHard, lineWidth: 1))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var visible: [NetworkProgram] { rows(period: period) }

    private func rows(period: String) -> [NetworkProgram] {
        let today = self.today
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = recorder.programs.filter { program in
            switch period {
            case "正在联网": guard recorder.live.contains(program.id) else { return false }
            case "今天": guard program.lastSeen >= today else { return false }
            default: break
            }
            if scope != "所有范围", !program.destinations.contains(where: { $0.scope == scope }) { return false }
            if onlyAI, program.aiTool == nil { return false }
            guard !query.isEmpty else { return true }
            let text = ([program.name, program.executable ?? "", program.aiTool ?? ""] + program.destinations.flatMap { [$0.endpoint, $0.service] }).joined(separator: " ")
            return text.localizedCaseInsensitiveContains(query)
        }
        switch sort {
        case "上传最多": return rows.sorted { $0.uploaded > $1.uploaded }
        case "地址最多": return rows.sorted { $0.destinations.count > $1.destinations.count }
        case "名称": return rows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        default: return rows
        }
    }

    // ---------------------------------------------------------------- 表格

    private var table: some View {
        let rows = visible
        let earlier = period == "今天" ? self.rows(period: "全部记录").count - rows.count : 0
        return ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(spacing: 0) {
                GridHeader(columns: Self.columns)
                ForEach(rows) { program in
                    NetworkProgramRow(program: program,
                                      live: recorder.live.contains(program.id),
                                      connected: recorder.connected.contains(program.id),
                                      rate: recorder.rates[program.id],
                                      ending: recorder.ending.contains(program.id),
                                      selected: selection?.id == program.id,
                                      onTap: { selection = ProgramSelection(id: program.id) },
                                      onEnd: { endDialog = .ending(program) })
                }
                if rows.isEmpty {
                    emptyState(earlier: earlier)
                } else if earlier > 0 {
                    listToggle(L10n.format("查看全部网络活动（之前还有 %{0} 个程序）", arguments: [String(earlier)]), symbol: "chevron.down") { period = "全部记录" }
                } else if period == "全部记录" {
                    listToggle(L10n.text("只看今天"), symbol: "chevron.up") { period = "今天" }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Lumen.Palette.canvas)
        .networkEndDialog($endDialog)
    }

    private func listToggle(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .lumenButton(.plain, icon: symbol, compact: true)
            .frame(maxWidth: .infinity)
            .padding(.vertical, Lumen.Metrics.s3)
    }

    @ViewBuilder
    private func emptyState(earlier: Int) -> some View {
        if !recorder.paused, earlier > 0 {
            let unfiltered = search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && scope == "所有范围" && !onlyAI
            EmptyState(symbol: "network",
                       title: unfiltered ? "今天还没有联网记录" : "今天没有符合条件的程序",
                       detail: L10n.format("今天之前还有 %{0} 个程序的记录。", arguments: [String(earlier)]),
                       action: (label: "查看全部网络活动", run: { period = "全部记录" }))
                .frame(height: 260)
        } else {
            emptyState
        }
    }

    private var emptyState: some View {
        let filtered = !recorder.programs.isEmpty
        return EmptyState(symbol: "network",
                          title: recorder.paused ? "记录已暂停" : (filtered ? "没有符合条件的程序" : "还没有联网记录"),
                          detail: recorder.paused ? "继续记录后会重新读取各程序的连接。" : (filtered ? "调整筛选条件或搜索词。" : "程序联网后会出现在这里，每个程序一行。"),
                          action: recorder.paused ? (label: "继续记录", run: { recorder.setPaused(false) }) : nil)
            .frame(height: 260)
    }

    private var footer: some View {
        PageFooter(
            leading: recorder.paused ? "记录已暂停" : "正在记录",
            tone: recorder.paused ? .caution : .active,
            trailing: [
                L10n.format("%{0} / %{1} 个程序", arguments: [String(visible.count), String(recorder.programs.count)]),
                recorder.sampledAt.map { L10n.format("%{0} 更新", arguments: [$0.formatted(date: .omitted, time: .standard)]) } ?? L10n.text("尚未采样")
            ]
        )
    }

    private func export() {
        let rows = visible
        let panel = NSSavePanel()
        panel.nameFieldStringValue = L10n.text("网络活动.csv")
        panel.allowedContentTypes = [.commaSeparatedText]
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            do { try NetworkActivityExport.csv(rows).write(to: url, atomically: true, encoding: .utf8) }
            catch {
                let alert = NSAlert()
                alert.messageText = L10n.text("导出失败")
                alert.informativeText = error.localizedDescription
                alert.beginSheetModal(for: window)
            }
        }
    }
}

/// "刚刚" / "5 分钟前" / "14:03" / "12/18 14:03".
enum NetworkActivityTime {
    static func relative(_ date: Date, now: Date = Date()) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return L10n.text("刚刚") }
        if seconds < 3600 { return L10n.format("%{0} 分钟前", arguments: [String(seconds / 60)]) }
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.month(.defaultDigits).day().hour().minute())
    }
}

private struct NetworkProgramRow: View {
    let program: NetworkProgram
    let live: Bool
    let connected: Bool
    let rate: NetworkRate?
    let ending: Bool
    let selected: Bool
    let onTap: () -> Void
    let onEnd: () -> Void

    var body: some View {
        GridRow(selected: selected, onTap: onTap) {
            HStack(spacing: 0) {
                HStack(spacing: 8) {
                    AppGlyph(name: program.name, image: icon, size: 18)
                    Text(program.name)
                        .font(Lumen.Typo.dense())
                        .foregroundStyle(Lumen.Palette.text)
                        .lineLimit(1)
                    if let tool = program.aiTool {
                        Pill(program.aiSelf ? "AI" : L10n.format("曾由 %{0} 启动", arguments: [tool]), tone: .caution)
                            .help(program.aiSelf ? tool : L10n.format("这个程序曾由 %{0} 启动，具体上传来源见记录", arguments: [tool]))
                    }
                    if let burst = program.bursts.last(where: \.countsToday) {
                        Pill("大量上传", tone: .danger, symbol: "icloud.and.arrow.up")
                            .help(L10n.format("约 %{0} 秒内上传了 %{1}", arguments: [String(burst.seconds), UnitFormat.bytes(UInt64(max(0, burst.bytes)))]))
                    }
                    Spacer(minLength: 0)
                }
                .help(program.executable ?? program.name)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 5) {
                    if ending {
                        Text(L10n.text("正在结束…"))
                            .font(Lumen.Typo.dense())
                            .foregroundStyle(Lumen.Palette.dangerInk)
                            .lineLimit(1)
                    } else {
                        if live { StatusDot(tone: connected ? .active : .neutral, size: 6) }
                        Text(live ? L10n.text(connected ? "正在联网" : "监听中") : NetworkActivityTime.relative(program.lastSeen))
                            .font(Lumen.Typo.dense())
                            .foregroundStyle(live ? Lumen.Palette.text : Lumen.Palette.textMuted)
                            .lineLimit(1)
                    }
                }
                .help(rate.map { "↑ " + UnitFormat.rate($0.up) + "   ↓ " + UnitFormat.rate($0.down) } ?? "")
                .frame(width: 96, alignment: .leading)
                .padding(.horizontal, 10)

                MonoText(text: "\(program.destinations.count)", size: 10.5, color: Lumen.Palette.textMuted)
                    .frame(width: 48, alignment: .trailing)
                    .padding(.horizontal, 10)

                Text(program.scopes.map { L10n.text($0) }.joined(separator: " · "))
                    .font(Lumen.Typo.dense())
                    .foregroundStyle(Lumen.Palette.textMuted)
                    .lineLimit(1)
                    .frame(width: 118, alignment: .leading)
                    .padding(.horizontal, 10)

                MonoText(text: program.uploaded > 0 ? UnitFormat.bytes(UInt64(program.uploaded)) : "—", size: 10.5,
                         color: program.bursts.contains(where: \.countsToday) ? Lumen.Palette.dangerInk : Lumen.Palette.textMuted)
                    .frame(width: 78, alignment: .trailing)
                    .padding(.horizontal, 10)
                MonoText(text: program.downloaded > 0 ? UnitFormat.bytes(UInt64(program.downloaded)) : "—", size: 10.5, color: Lumen.Palette.textMuted)
                    .frame(width: 78, alignment: .trailing)
                    .padding(.horizontal, 10)
                MonoText(text: NetworkActivityTime.relative(program.firstSeen), size: 10.5, color: Lumen.Palette.textFaint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(width: 96, alignment: .trailing)
                    .padding(.horizontal, 10)
            }
        }
        .contextMenu {
            Button(L10n.text("查看详情")) { onTap() }
            if let path = program.executable {
                Button(L10n.text("在 Finder 中显示")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            }
            if live || rate != nil {
                Divider()
                Button(L10n.text("结束程序…"), role: .destructive) { onEnd() }
                    .disabled(ending)
            }
        }
    }

    private var icon: NSImage? {
        guard let path = program.executable ?? (program.id.hasPrefix("/") ? program.id : nil) else { return nil }
        return ApplicationArtwork.process(pid: 0, path: path)
    }
}

// ============================================================================
// MARK: - 结束程序
// ============================================================================

/// The confirmation for ending one row, or why there is nothing to confirm (`programID` nil).
private struct NetworkEndDialog {
    let title: String
    let message: String
    var programID: String?
    var targets: [MonitoredProcess] = []

    /// Built when the button is pressed, so the dialog counts the processes that will really be hit.
    static func ending(_ program: NetworkProgram) -> NetworkEndDialog {
        let processes = NetworkActivityRecorder.shared.runningProcesses(of: program.id)
        let targets = ProcessBulkCloser.targets(in: processes)
        guard !processes.isEmpty else {
            return NetworkEndDialog(title: L10n.text("没有需要结束的进程"), message: L10n.format("%{0} 已经退出或不再联网。", arguments: [program.name]))
        }
        guard !targets.isEmpty else {
            return NetworkEndDialog(title: L10n.format("不能结束 %{0}", arguments: [program.name]), message: L10n.text("它属于系统或其他用户，AI Lock 不能结束它。"))
        }
        var lines = [program.id.lowercased().hasSuffix(".app")
            ? L10n.format("将退出 %{0}，共 %{1} 个进程。", arguments: [program.name, String(targets.count)])
            : L10n.format("将结束它正在联网的 %{0} 个进程。", arguments: [String(targets.count)])]
        if processes.count > targets.count {
            lines.append(L10n.format("另有 %{0} 个属于系统或其他用户的进程不会被结束。", arguments: [String(processes.count - targets.count)]))
        }
        lines.append(L10n.text("会先请求正常退出，3 秒后仍在运行的会被强制结束。未保存的内容可能丢失。"))
        return NetworkEndDialog(title: L10n.format("结束 %{0}？", arguments: [program.name]), message: lines.joined(separator: "\n"),
                                programID: program.id, targets: targets)
    }
}

private extension View {
    func networkEndDialog(_ dialog: Binding<NetworkEndDialog?>) -> some View {
        alert(dialog.wrappedValue?.title ?? "",
              isPresented: Binding(get: { dialog.wrappedValue != nil }, set: { if !$0 { dialog.wrappedValue = nil } }),
              presenting: dialog.wrappedValue) { value in
            if let programID = value.programID {
                Button(L10n.text("取消"), role: .cancel) {}
                Button(L10n.text("结束"), role: .destructive) {
                    NetworkActivityRecorder.shared.end(programID: programID, targets: value.targets) { failure in
                        dialog.wrappedValue = NetworkEndDialog(title: L10n.text("没能结束程序"), message: failure)
                    }
                }
            } else {
                Button(L10n.text("好")) {}
            }
        } message: { value in
            Text(value.message)
        }
    }
}

// ============================================================================
// MARK: - 程序详情
// ============================================================================

private struct UploadAnalysisView: View {
    let burst: NetworkUploadBurst

    private var summary: String {
        if burst.relay == true { return "疑似代理转发" }
        guard let evidence = burst.evidence else { return "内容未知" }
        return evidence.commandHost == nil ? "可能相关的文件" : "上传命令指定的文件"
    }

    private var basis: String {
        if burst.pid == nil { return "旧记录没有保存文件线索，所列地址也可能只是当时的连接。" }
        if burst.relay == true { return "同期有程序向这个代理端口大量发送数据，可能是同一笔传输，未重复计入今日次数。" }
        guard let evidence = burst.evidence else { return "只记录到发送流量，无法确认发送了哪些文件或文字。" }
        return evidence.commandHost == nil
            ? "同一进程在提醒前 60 秒内以可读方式打开过这些文件。打开文件不代表上传。"
            : "同一进程的上传命令指定了以下路径。无法确认实际发送的内容或传输是否完成。"
    }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text(basis)).foregroundStyle(Lumen.Palette.textMuted)
                if let pid = burst.pid {
                    HStack {
                        Text("PID \(String(pid))")
                        if let tool = burst.aiTool {
                            Text(L10n.format(burst.aiSelf == true ? "%{0} 本身" : "由 %{0} 启动", arguments: [tool]))
                        } else { Text(L10n.text("未确认 AI 来源")) }
                    }
                    if let executable = burst.executable {
                        Text(verbatim: executable).font(Lumen.Typo.mono(11)).textSelection(.enabled)
                    }
                }
                if let evidence = burst.evidence {
                    if let host = evidence.commandHost {
                        Text(L10n.format("命令目标 · %{0} → %{1}", arguments: [(evidence.executable as NSString).lastPathComponent, host]))
                            .textSelection(.enabled)
                    }
                    ForEach(Array(evidence.files.enumerated()), id: \.offset) { _, file in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(file.date.formatted(date: .omitted, time: .standard)).foregroundStyle(Lumen.Palette.textFaint)
                            Text(verbatim: file.path).font(Lumen.Typo.mono(11)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button(L10n.text("在访达中显示")) {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
                            }.lumenButton(.plain)
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        } label: {
            Text(L10n.text("上传内容分析") + " · " + L10n.text(summary))
        }
        .font(Lumen.Typo.caption())
        .foregroundStyle(Lumen.Palette.text)
    }
}

private struct NetworkProgramDetailView: View {
    @ObservedObject private var recorder = NetworkActivityRecorder.shared
    let programID: String
    let onClose: () -> Void
    @State private var resolved: [String: String] = [:]
    @State private var endDialog: NetworkEndDialog?

    var body: some View {
        VStack(spacing: 0) {
            if let program = recorder.program(programID) {
                PageHeader(title: program.name, eyebrow: "NET / PROGRAM", subtitle: program.executable) {
                    if let path = program.executable {
                        Button(L10n.text("在 Finder 中显示")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                            .lumenButton(.secondary, compact: true)
                    }
                    if recorder.isRunning(program.id) {
                        let ending = recorder.ending.contains(program.id)
                        Button(L10n.text(ending ? "正在结束…" : "结束程序")) { endDialog = .ending(program) }
                            .lumenButton(.danger, icon: "xmark.octagon", compact: true)
                            .disabled(ending)
                    }
                    Button(L10n.text("关闭")) { onClose() }
                        .lumenButton(.secondary)
                }
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
                        if !program.bursts.isEmpty { bursts(program) }
                        overview(program)
                        destinations(program)
                    }
                    .padding(.horizontal, Lumen.Metrics.pageInset)
                    .padding(.bottom, Lumen.Metrics.s5)
                }
                .scrollContentBackground(.hidden)
            } else {
                EmptyState(symbol: "network", title: "记录已清空", action: (label: "关闭", run: onClose))
            }
        }
        .background(Lumen.Palette.canvas)
        .frame(width: 680, height: 560)
        .networkEndDialog($endDialog)
    }

    private func overview(_ program: NetworkProgram) -> some View {
        LumenPanel("概况", code: "SUMMARY") {
            VStack(alignment: .leading, spacing: 3) {
                DetailPair(key: "首次出现", value: program.firstSeen.formatted(date: .abbreviated, time: .standard))
                DetailPair(key: "最近活动", value: program.lastSeen.formatted(date: .abbreviated, time: .standard))
                DetailPair(key: "累计上传", value: UnitFormat.bytes(UInt64(max(0, program.uploaded))))
                DetailPair(key: "累计下载", value: UnitFormat.bytes(UInt64(max(0, program.downloaded))))
                if program.localTransferred > 0 {
                    DetailPair(key: "本机程序间传输", value: UnitFormat.bytes(UInt64(program.localTransferred)))
                }
                if let tool = program.aiTool {
                    DetailPair(key: "曾关联的 AI", value: program.aiSelf ? L10n.format("%{0} 本身", arguments: [tool]) : L10n.format("由 %{0} 启动", arguments: [tool]))
                }
                Text(L10n.text("流量从记录开始累计，不含和本机其他程序之间的传输；每隔几秒查看一次连接，很短的连接可能没被记下，但它的流量仍计入累计。"))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
        }
    }

    private func bursts(_ program: NetworkProgram) -> some View {
        LumenPanel("大量上传", code: "\(program.bursts.count)") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(program.bursts.reversed()) { burst in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: Lumen.Metrics.s3) {
                            Text(burst.date.formatted(date: .abbreviated, time: .standard))
                                .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                            Text(L10n.format("约 %{0} 秒内上传了 %{1}", arguments: [String(burst.seconds), UnitFormat.bytes(UInt64(max(0, burst.bytes)))]))
                                .font(Lumen.Typo.dense()).foregroundStyle(Lumen.Palette.text)
                            Spacer(minLength: 0)
                            Pill(burst.outcome, tone: burst.outcome == "你已拦截" ? .active : burst.outcome == "仅记录" ? .neutral : .caution)
                        }
                        if !burst.destinations.isEmpty {
                            Text(verbatim: burst.destinations.joined(separator: "  "))
                                .font(Lumen.Typo.mono(11)).foregroundStyle(Lumen.Palette.textMuted)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                        UploadAnalysisView(burst: burst)
                    }.padding(.vertical, 4)
                    Divider()
                }
                Text(L10n.text("按进程统计 60 秒内的发送量，达到 20 MB 时记录。代理未提供去向时显示代理地址。文件线索来自全机审计，不读取文件正文。"))
                    .font(Lumen.Typo.caption())
                    .foregroundStyle(Lumen.Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func destinations(_ program: NetworkProgram) -> some View {
        let rows = program.destinations.sorted { $0.lastSeen > $1.lastSeen }
        return LumenPanel("连接过的地址", code: "\(rows.count)", padding: 0) {
            VStack(spacing: 0) {
                ForEach(rows) { destination in
                    HStack(spacing: Lumen.Metrics.s3) {
                        MonoText(text: destination.protocolName, size: 10, color: Lumen.Palette.textFaint)
                            .frame(width: 34, alignment: .leading)
                        VStack(alignment: .leading, spacing: 1) {
                            MonoText(text: destination.endpoint, size: 11, color: Lumen.Palette.text)
                                .lineLimit(1).truncationMode(.middle)
                            if destination.novel == true {
                                Text(L10n.text("AI 第一次连接的地址")).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.cautionInk).lineLimit(1)
                            }
                            if let via = destination.via {
                                Text(destination.scope == "经代理" ? L10n.format("经 %{0}，代理没有说明去向", arguments: [via])
                                     : L10n.format("经 %{0}", arguments: [via]) + (destination.address.map { " · " + $0 } ?? ""))
                                    .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint).lineLimit(1)
                            }
                            if let name = resolved[destination.endpoint] {
                                Text(name).font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(L10n.text(destination.service))
                            .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                            .frame(width: 96, alignment: .leading)
                        Text(L10n.text(destination.scope))
                            .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textMuted)
                            .frame(width: 48, alignment: .leading)
                        Text(L10n.format("%{0} 次", arguments: [String(destination.connections)]))
                            .font(Lumen.Typo.caption()).monospacedDigit().foregroundStyle(Lumen.Palette.textMuted)
                            .frame(width: 52, alignment: .trailing)
                        Text(NetworkActivityTime.relative(destination.lastSeen))
                            .font(Lumen.Typo.caption()).foregroundStyle(Lumen.Palette.textFaint)
                            .frame(width: 90, alignment: .trailing)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .hairlineBottom()
                    .contextMenu {
                        Button(L10n.text("复制地址")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(destination.endpoint, forType: .string)
                        }
                        // Nothing to look up for a listener, an unexplained proxy hop, or a destination the proxy already named.
                        if destination.scope != "监听", destination.scope != "经代理", (destination.address ?? destination.endpoint) == destination.endpoint,
                           resolved[destination.endpoint] == nil {
                            Button(L10n.text("反向解析主机名")) { resolve(destination.endpoint) }
                        }
                    }
                }
            }
        }
    }

    private func resolve(_ endpoint: String) {
        Task.detached(priority: .utility) {
            let name = NetworkEndpoint.resolve(endpoint) ?? "无反向解析记录"
            await MainActor.run { resolved[endpoint] = name }
        }
    }
}
