import Foundation
import EndpointSecurity
import os

final class AuditIPCSession: NSObject, AILockAuditIPC {
    fileprivate var uid: uid_t = .max
    weak var service: AuditIPCService?
    let events = AuditEventBuffer(capacity: 5000)
    fileprivate var root: String?
    fileprivate var telemetry = false
    fileprivate var generation = UUID()
    fileprivate var filtered: UInt64 = 0
    fileprivate var protection: AuditProtectionPolicy?
    fileprivate var protectionStamp: UInt64 = 0
    func configure(root: String?, reply: @escaping (Bool, String) -> Void) { service?.configure(self, root: root, reply: reply) }
    func configureProtection(_ policy: Data, reply: @escaping (Bool, String) -> Void) { service?.configureProtection(self, data: policy, reply: reply) }
    func fetch(after cursor: String, reply: @escaping (Data?, String?) -> Void) {
        guard let cursor = UInt64(cursor) else { reply(nil, "事件游标无效"); return }
        let filtered = service?.takeFiltered(self) ?? 0
        do { reply(try events.snapshot(after: cursor, limit: 500, extra: ["filtered": String(filtered)]), nil) } catch { reply(nil, error.localizedDescription) }
    }
    func configureTelemetry(_ enabled: Bool, reply: @escaping (Bool, String) -> Void) { service?.configureTelemetry(self, enabled: enabled, reply: reply) }
    func processSnapshot(reply: @escaping (Data?, String?) -> Void) { service?.processSnapshot(self, reply: reply) }
    func connectionSnapshot(reply: @escaping (Data?, String?) -> Void) { service?.connectionSnapshot(self, reply: reply) }
    func uploadEvidence(_ pid: Int32, start: Int64, before: Double, reply: @escaping (Data?) -> Void) {
        reply(service?.uploadEvidence(self, pid: pid, start: start, before: before))
    }
    func answerPrompt(_ id: String, allow: Bool, remember: Bool, reply: @escaping (Bool, String) -> Void) {
        guard let service else { reply(false, "审计服务不可用"); return }
        service.prompts.answer(id, allow: allow, remember: remember, reply: reply)
    }
}

/// AUTH requests waiting for the user in "ask" mode. Every message is retained and answered from here no later than
/// shortly before its kernel deadline: one AUTH event left unanswered past its deadline kills the whole extension.
/// Requests from one AI process under one rule (a recursive copy of ~/.ssh opens many files) share one prompt.
final class AuditPromptBroker {
    private final class Prompt {
        let id = UUID().uuidString
        let key: String
        let client: OpaquePointer
        let payload: [String: Any]
        let paths: [String]
        var messages: [UnsafePointer<es_message_t>] = []
        var respondAt: DispatchTime
        let timer: DispatchSourceTimer
        init(key: String, client: OpaquePointer, payload: [String: Any], paths: [String], respondAt: DispatchTime, queue: DispatchQueue) {
            self.key = key; self.client = client; self.payload = payload; self.paths = paths; self.respondAt = respondAt
            timer = DispatchSource.makeTimerSource(queue: queue)
        }
    }
    /// Answer this long before the deadline; deadlines vary per message and some are short.
    private static let margin: UInt64 = 2_000_000_000
    private static let shortest: UInt64 = 3_000_000_000
    /// The requesting process is blocked meanwhile; nobody should wait longer than this for an absent user.
    private static let longest: UInt64 = 45_000_000_000
    private let queue = DispatchQueue(label: "com.laogu.ailock.audit-prompts")
    private let lock = NSLock()
    // Guarded by `lock`: read on the ES handler thread for every protected request.
    private var grants: [String: Bool] = [:]
    /// The AUTH client whose requests may still be held. Checked and enqueued under `lock`, so a request either
    /// reaches `queue` before `flush` drains it or is answered at once, never held for a client about to be deleted.
    private var activeClient: OpaquePointer?
    /// What an unanswered request gets under the active policy; guarded by `lock`.
    private var timeoutBlocks = false
    // Touched only on `queue`.
    private var prompts: [String: Prompt] = [:]
    private var byKey: [String: String] = [:]
    /// Set once by the service before its listener starts, so before any prompt exists.
    var publish: ([String: Any], [String]) -> Void = { _, _ in }

    /// Call before subscribing a new AUTH client.
    func activate(_ client: OpaquePointer, timeoutBlocks: Bool) { lock.lock(); activeClient = client; self.timeoutBlocks = timeoutBlocks; lock.unlock() }

    func remembered(_ key: String) -> Bool? { lock.lock(); defer { lock.unlock() }; return grants[key] }

    /// Called on the ES handler thread and returns at once; the message is answered later from `queue`.
    func ask(client: OpaquePointer, message: UnsafePointer<es_message_t>, key: String, payload: [String: Any], paths: [String]) {
        lock.lock()
        let current = client == activeClient
        let blocks = current && timeoutBlocks
        let timeout = blocks ? "timeout-denied" : "timeout-allowed"
        guard current, let respondAt = Self.respondAt(deadline: message.pointee.deadline) else {
            lock.unlock()
            respondProtection(client, message, allow: !blocks)
            publish(Self.outcome(payload, decision: timeout, detail: current ? "系统截止时间过短，未弹出询问" : "保护策略已变更"), paths)
            return
        }
        es_retain_message(message)
        defer { lock.unlock() }
        queue.async { [self] in
            if let id = byKey[key], let prompt = prompts[id] {
                prompt.messages.append(message)
                if respondAt < prompt.respondAt { prompt.respondAt = respondAt; prompt.timer.schedule(deadline: respondAt) }
                return
            }
            let prompt = Prompt(key: key, client: client, payload: payload, paths: paths, respondAt: respondAt, queue: queue)
            prompt.messages = [message]
            prompt.timer.setEventHandler { [weak self, weak prompt] in
                guard let self, let prompt else { return }
                self.finish(prompt, allow: !blocks, decision: timeout, detail: nil)
            }
            prompt.timer.schedule(deadline: respondAt)
            prompt.timer.resume()
            prompts[prompt.id] = prompt
            byKey[key] = prompt.id
            var announcement = payload
            announcement["kind"] = "auth-prompt"
            announcement["promptID"] = prompt.id
            let remaining = Double(respondAt.uptimeNanoseconds &- min(respondAt.uptimeNanoseconds, DispatchTime.now().uptimeNanoseconds)) / 1_000_000_000
            announcement["respondBy"] = Date().timeIntervalSince1970 + remaining
            publish(announcement, paths)
        }
    }

    func answer(_ id: String, allow: Bool, remember: Bool, reply: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            guard let prompt = prompts[id] else { reply(false, "请求已结束：已超时处理或策略已变更"); return }
            if remember {
                lock.lock()
                if grants.count >= 512 { grants.removeAll() }
                grants[prompt.key] = allow
                lock.unlock()
            }
            finish(prompt, allow: allow, decision: allow ? "user-allowed" : "user-denied", detail: remember ? "本会话记住此选择" : nil)
            reply(true, allow ? "已允许" : "已拒绝")
        }
    }

    /// Answers everything still waiting before the AUTH client goes away; responses need a live client.
    /// Remembered answers belong to the old policy's rules and are dropped with it.
    func flush(reason: String) {
        lock.lock(); activeClient = nil; grants = [:]; lock.unlock()
        queue.sync { for prompt in Array(prompts.values) { finish(prompt, allow: true, decision: "timeout-allowed", detail: reason) } }
    }

    private func finish(_ prompt: Prompt, allow: Bool, decision: String, detail: String?) {
        guard prompts.removeValue(forKey: prompt.id) != nil else { return }
        if byKey[prompt.key] == prompt.id { byKey.removeValue(forKey: prompt.key) }
        prompt.timer.cancel()
        for message in prompt.messages {
            respondProtection(prompt.client, message, allow: allow)
            es_release_message(message)
        }
        let parts = [detail, prompt.messages.count > 1 ? "合并 \(prompt.messages.count) 次请求" : nil].compactMap { $0 }
        publish(Self.outcome(prompt.payload, decision: decision, detail: parts.isEmpty ? nil : parts.joined(separator: " · ")), prompt.paths)
        publish(["schemaVersion": 2, "kind": "auth-prompt-closed", "promptID": prompt.id, "receivedAt": Date().timeIntervalSince1970], prompt.paths)
    }

    private static func outcome(_ payload: [String: Any], decision: String, detail: String?) -> [String: Any] {
        var record = payload
        record["eventID"] = UUID().uuidString
        record["decision"] = decision
        if let detail { record["detail"] = detail }
        return record
    }

    /// ES deadlines are mach absolute times; DispatchTime counts the same clock in nanoseconds.
    private static func respondAt(deadline: UInt64) -> DispatchTime? {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let deadlineNanoseconds = deadline.multipliedReportingOverflow(by: UInt64(timebase.numer)).partialValue / UInt64(max(timebase.denom, 1))
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadlineNanoseconds > now + margin + shortest else { return nil }
        return DispatchTime(uptimeNanoseconds: now + min(deadlineNanoseconds - now - margin, longest))
    }
}

/// Short-lived hints for AI processes. Ordinary opens do not enter the persistent file audit.
private final class UploadEvidenceCache {
    private struct Entry {
        let uid: uid_t
        let start: Int64
        let version: UInt32
        let executable: String
        var command: AuditUploadEvidence?
        var opens: [AuditUploadEvidence.File] = []
        var updated = Date()
    }
    private let lock = NSLock()
    private var entries: [Int32: Entry] = [:]

    // An exec can reuse both the PID and start time, even when launching the same binary again.
    func didExec(_ key: AuditProcessKey) {
        lock.lock(); defer { lock.unlock() }
        if entries[key.pid]?.version != key.version { entries.removeValue(forKey: key.pid) }
    }

    func remember(_ facts: AuditProcessFacts, uid: uid_t, path: String? = nil, command: AuditUpload? = nil) {
        guard facts.start > 0 else { return }
        let now = Date()
        lock.lock(); defer { lock.unlock() }
        let pid = facts.key.pid
        if entries[pid]?.version != facts.key.version || entries[pid]?.start != facts.start || entries[pid]?.uid != uid {
            if entries.count >= 256, let oldest = entries.min(by: { $0.value.updated < $1.value.updated }) {
                entries.removeValue(forKey: oldest.key)
            }
            entries[pid] = Entry(uid: uid, start: facts.start, version: facts.key.version, executable: facts.executable)
        }
        entries[pid]?.updated = now
        if let command {
            let files = command.files.filter { $0.hasPrefix("/") && $0.utf8.count <= 1024 }.prefix(5)
            guard !files.isEmpty else { return }
            entries[pid]?.command = AuditUploadEvidence(executable: facts.executable, commandHost: String(command.host.prefix(255)),
                                                       files: files.map { .init(path: $0, date: now) })
        } else if let path {
            entries[pid]?.opens.removeAll { $0.path == path }
            entries[pid]?.opens.insert(.init(path: path, date: now), at: 0)
            if (entries[pid]?.opens.count ?? 0) > 8 { entries[pid]?.opens.removeLast() }
        }
    }

    func prune(activeUsers: Set<uid_t>) {
        let cutoff = Date().addingTimeInterval(-90)
        lock.lock(); defer { lock.unlock() }
        entries = entries.filter { activeUsers.contains($0.value.uid) && $0.value.updated >= cutoff }
        for pid in Array(entries.keys) {
            entries[pid]?.opens.removeAll { $0.date < cutoff }
            if let date = entries[pid]?.command?.files.first?.date, date < cutoff { entries[pid]?.command = nil }
        }
    }

    func evidence(pid: Int32, start: Int64, uid: uid_t, before: Date) -> AuditUploadEvidence? {
        lock.lock(); let entry = entries[pid]; lock.unlock()
        guard let entry, entry.uid == uid, entry.start == start else { return nil }
        func recent(_ file: AuditUploadEvidence.File) -> Bool { (0...60).contains(before.timeIntervalSince(file.date)) }
        if let command = entry.command, command.files.contains(where: recent) { return command }
        let files = Array(entry.opens.filter(recent).prefix(5))
        return files.isEmpty ? nil : AuditUploadEvidence(executable: entry.executable, commandHost: nil, files: files)
    }
}

/// Signed host connections own independent roots and bounded in-memory windows. One NOTIFY client feeds the
/// process tree for every session; an optional AUTH client only sees protected paths via inverted target muting.
/// Telemetry-only sessions keep the client alive with lifecycle and system events but no file events.
final class AuditIPCService: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let team: String
    private let queue = DispatchQueue(label: "com.laogu.ailock.audit-configuration")
    private let samplerQueue = DispatchQueue(label: "com.laogu.ailock.audit-network", qos: .utility)
    private let snapshotQueue = DispatchQueue(label: "com.laogu.ailock.audit-snapshot", qos: .userInitiated)
    private let lock = NSLock()
    private let tree = AuditProcessTree()
    private let uploadCache = UploadEvidenceCache()
    private let repeats = AuditRepeatFilter()
    private let behaviorRepeats = AuditRepeatFilter(window: 60, capacity: 4096)
    private let rememberedRepeats = AuditRepeatFilter(window: 60, capacity: 1024)
    private let ownerRevocations = AuditMarks()
    /// AI trees that ran a file they had just downloaded; their remembered answers no longer apply.
    private let tainted = AuditMarks()
    private let downloads = AuditDownloadTracker()
    let prompts = AuditPromptBroker()
    private var sessions: [UUID: AuditIPCSession] = [:]
    private var stamp: UInt64 = 0
    // Touched only on `queue`.
    private var client: OpaquePointer?
    /// Receives READDIR of credential folders only, while file events are subscribed.
    private var listingClient: OpaquePointer?
    private var fileEventsSubscribed = false
    /// Raw ES event types the kernel refused when the client was created; reported in configure replies.
    private var refusedEventTypes: [UInt32] = []
    private let log = Logger(subsystem: "com.laogu.ailock.auditprototype", category: "client")
    private var protectionClient: OpaquePointer?
    private var activeProtection: AuditProtectionPolicy?
    private var sampler: DispatchSourceTimer?
    // Touched only on `samplerQueue`.
    private var knownSockets: [String: Set<String>] = [:]
    // Touched only on `snapshotQueue`.
    private var identityCache: [String: AuditSystemProbe.CodeIdentity?] = [:]
    private var portCache: (at: Int64, ports: [String: [Int]])?
    private var lastSnapshot: (at: Int64, data: Data)?
    private var lastConnections: (at: Int64, data: Data)?

    init(team: String, serviceName: String) {
        self.team = team; listener = NSXPCListener(machServiceName: serviceName); super.init(); listener.delegate = self
        prompts.publish = { [weak self] payload, paths in self?.broadcast(payload, paths: paths) }
    }
    func start() { listener.resume() }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        lock.lock()
        guard sessions.count < 16 else { lock.unlock(); return false }
        let id = UUID(), session = AuditIPCSession(); session.service = self; sessions[id] = session
        session.uid = connection.effectiveUserIdentifier
        lock.unlock()
        connection.setCodeSigningRequirement(AuditIPCIdentity.requirement(bundleID: "com.laogu.ailock", team: team))
        connection.exportedInterface = NSXPCInterface(with: AILockAuditIPC.self); connection.exportedObject = session
        connection.invalidationHandler = { [weak self] in self?.queue.async { [weak self] in
            guard let self else { return }; self.lock.lock(); self.sessions.removeValue(forKey: id); self.lock.unlock()
            self.stopIfUnused(); _ = self.refreshProtection()
        } }
        connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
        connection.resume(); return true
    }

    func configure(_ session: AuditIPCSession, root input: String?, reply: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            let root: String?
            if let input {
                guard input.hasPrefix("/"), input.utf8.count <= 4096 else { reply(false, "请选择绝对目录"); return }
                let url = FilesystemPath.canonical(URL(fileURLWithPath: input))
                guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]), values.isDirectory == true else { reply(false, "目录不可访问"); return }
                root = url.path
            } else { root = nil }
            lock.lock()
            let active = sessions.values.filter { $0.root != nil && $0 !== session }.count
            let registered = sessions.values.contains { $0 === session }
            lock.unlock()
            guard registered else { reply(false, "连接已失效"); return }
            guard root == nil || active < 4 else { reply(false, "最多 4 个活动审计会话"); return }
            if root != nil, client == nil, let failure = startClient() { reply(false, failure); return }
            lock.lock(); session.events.clear(); session.generation = UUID(); session.root = root; session.filtered = 0; lock.unlock()
            stopIfUnused()
            updateSubscriptions()
            let protectionFailure = refreshProtection()
            var message = root == nil ? "已停止采集" : root == "/" ? "全机审计已开始：保留敏感路径访问，以及 AI 进程树的文件修改与行为" : "已配置目录；NOTIFY 元数据审计已开始"
            if root != nil, !refusedEventTypes.isEmpty { message += "；系统拒绝了 \(refusedEventTypes.count) 类可选事件（\(refusedEventTypes.map(String.init).joined(separator: ",")))" }
            reply(true, protectionFailure.map { message + "；" + $0 } ?? message)
        }
    }

    func configureTelemetry(_ session: AuditIPCSession, enabled: Bool, reply: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            lock.lock(); let registered = sessions.values.contains { $0 === session }; lock.unlock()
            guard registered else { reply(false, "连接已失效"); return }
            if enabled, client == nil, let failure = startClient() { reply(false, failure); return }
            lock.lock(); session.telemetry = enabled; lock.unlock()
            stopIfUnused()
            updateSubscriptions()
            var message = enabled ? "进程遥测已开始：实时进程树与签名身份" : "进程遥测已停止"
            if enabled, !refusedEventTypes.isEmpty { message += "；系统拒绝了 \(refusedEventTypes.count) 类可选事件" }
            reply(true, message)
        }
    }

    /// Describes every process libproc can see as root, merged with what the tree learned from ES. Snapshots are
    /// shared across sessions for one second; listening ports are rescanned at most every ten seconds.
    func processSnapshot(_ session: AuditIPCSession, reply: @escaping (Data?, String?) -> Void) {
        lock.lock(); let allowed = sessions.values.contains { $0 === session } && (session.telemetry || session.root != nil); lock.unlock()
        guard allowed else { reply(nil, "此连接未开启进程遥测"); return }
        snapshotQueue.async { [self] in
            let now = AuditSystemProbe.now()
            if let lastSnapshot, now - lastSnapshot.at < 1_000_000 { reply(lastSnapshot.data, nil); return }
            let nodes = tree.nodesByPID()
            let scanPorts = portCache.map { now - $0.at >= 10_000_000 } ?? true
            var ports: [String: [Int]] = scanPorts ? [:] : (portCache?.ports ?? [:])
            var lookups = 0
            var alive = Set<String>()
            var processes: [AuditProcessDescriptor] = []
            for pid in AuditSystemProbe.allPIDs() {
                guard let listing = AuditSystemProbe.listing(pid: pid) else { continue }
                let id = "\(pid)@\(listing.start)"
                alive.insert(id)
                let node = nodes[pid].flatMap { $0.start == listing.start ? $0 : nil }
                var descriptor = AuditProcessDescriptor(pid: pid, parentPID: listing.ppid, uid: listing.uid, start: listing.start,
                                                        executable: node?.executable ?? AuditSystemProbe.executable(pid: pid) ?? "")
                descriptor.arguments = AuditSystemProbe.arguments(pid: pid, limit: 16).map { $0.map { String($0.prefix(256)) } }
                if let node {
                    descriptor.attribution = node.kind
                    descriptor.lineage = node.lineage
                    descriptor.cwd = node.cwd
                    descriptor.tty = node.tty
                    if let root = node.root { descriptor.aiRootPID = root.pid; descriptor.aiRootExecutable = root.executable }
                    if node.identityFromES {
                        descriptor.signingID = node.signingID; descriptor.teamID = node.teamID
                        descriptor.platformBinary = node.platformBinary; descriptor.codeSigningFlags = node.codesigningFlags
                        descriptor.identitySource = "es"
                    }
                }
                if descriptor.identitySource == nil {
                    // Bounded per snapshot: Security framework lookups cost milliseconds each; the cache fills over a few rounds.
                    if let cached = identityCache[id] {
                        if let cached { descriptor.signingID = cached.signingID; descriptor.teamID = cached.teamID; descriptor.platformBinary = cached.platformBinary; descriptor.codeSigningFlags = cached.flags; descriptor.identitySource = "security" }
                    } else if lookups < 40 {
                        lookups += 1
                        let identity = AuditSystemProbe.codeIdentity(pid: pid)
                        identityCache[id] = .some(identity)
                        if let identity { descriptor.signingID = identity.signingID; descriptor.teamID = identity.teamID; descriptor.platformBinary = identity.platformBinary; descriptor.codeSigningFlags = identity.flags; descriptor.identitySource = "security" }
                    }
                }
                if scanPorts, let listening = AuditSystemProbe.listeningPorts(pid: pid, start: listing.start), !listening.isEmpty { ports[id] = listening }
                descriptor.listeningPorts = ports[id]
                processes.append(descriptor)
            }
            identityCache = identityCache.filter { alive.contains($0.key) }
            if scanPorts { portCache = (now, ports.filter { alive.contains($0.key) }) }
            let snapshot = AuditProcessSnapshot(generatedAt: Date().timeIntervalSince1970,
                                                portsScannedAt: portCache.map { Double($0.at) / 1_000_000 }, processes: processes)
            do {
                let data = try JSONEncoder().encode(snapshot)
                lastSnapshot = (now, data)
                reply(data, nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }

    func configureProtection(_ session: AuditIPCSession, data: Data, reply: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            guard data.count <= 64 * 1024, let decoded = try? JSONDecoder().decode(AuditProtectionPolicy.self, from: data) else { reply(false, "保护策略格式无效"); return }
            let policy: AuditProtectionPolicy
            do { policy = try decoded.validated() } catch { reply(false, error.localizedDescription); return }
            lock.lock()
            let registered = sessions.values.contains { $0 === session }
            if registered { stamp += 1; session.protection = policy.mode == .off ? nil : policy; session.protectionStamp = stamp }
            lock.unlock()
            guard registered else { reply(false, "连接已失效"); return }
            if let failure = refreshProtection() { reply(false, failure); return }
            switch policy.mode {
            case .off: reply(true, "敏感目录保护已关闭")
            case _ where client == nil: reply(true, "保护策略已保存；开始文件审计后生效")
            case .observe: reply(true, "演练已开启：只记录本应拦截的访问")
            case .ask: reply(true, policy.timeoutBlocks ? "询问已开启：AI 进程树访问受保护位置时先询问，超时拦截并记录"
                                                        : "询问已开启：AI 进程树访问受保护位置时先询问，超时放行并记录")
            case .enforce: reply(true, "拦截已开启：AI 进程树访问受保护位置将被拒绝")
            }
        }
    }

    func takeFiltered(_ session: AuditIPCSession) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        let count = session.filtered; session.filtered = 0
        return count
    }

    /// Every socket of every process, as root. Shared across sessions for two seconds; this is what lsof would
    /// enumerate, without spawning a process and without the per-user visibility limit.
    func connectionSnapshot(_ session: AuditIPCSession, reply: @escaping (Data?, String?) -> Void) {
        lock.lock(); let allowed = sessions.values.contains { $0 === session } && (session.telemetry || session.root != nil); lock.unlock()
        guard allowed else { reply(nil, "此连接未开启进程遥测"); return }
        snapshotQueue.async { [self] in
            let now = AuditSystemProbe.now()
            if let lastConnections, now - lastConnections.at < 2_000_000 { reply(lastConnections.data, nil); return }
            let nodes = tree.nodesByPID()
            var connections: [AuditConnectionDescriptor] = []
            for pid in AuditSystemProbe.allPIDs() {
                guard let listing = AuditSystemProbe.listing(pid: pid), let sockets = AuditSystemProbe.allSockets(pid: pid, start: listing.start), !sockets.isEmpty else { continue }
                let node = nodes[pid].flatMap { $0.start == listing.start ? $0 : nil }
                let executable = node?.executable ?? AuditSystemProbe.executable(pid: pid) ?? ""
                for socket in sockets {
                    connections.append(AuditConnectionDescriptor(pid: pid, start: listing.start, executable: executable, protocolName: socket.protocolName,
                                                                 local: socket.local, remote: socket.remote, state: socket.state, descriptor: socket.descriptor,
                                                                 aiRootExecutable: node?.root?.executable, attribution: node?.root == nil ? nil : node?.kind))
                }
            }
            do {
                let data = try JSONEncoder().encode(AuditConnectionSnapshot(generatedAt: Date().timeIntervalSince1970, connections: connections, supportsUploadEvidence: true))
                lastConnections = (now, data)
                reply(data, nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }

    fileprivate func uploadEvidence(_ session: AuditIPCSession, pid: Int32, start: Int64, before: Double) -> Data? {
        lock.lock(); let allowed = session.telemetry && sessions.values.contains { $0 === session }; lock.unlock()
        guard allowed, (0...15).contains(Date().timeIntervalSince1970 - before),
              activeTargets().contains(where: { $0.root == "/" && $0.session.uid == session.uid }),
              let evidence = uploadCache.evidence(pid: pid, start: start, uid: session.uid, before: Date(timeIntervalSince1970: before))
        else { return nil }
        return try? JSONEncoder().encode(evidence)
    }

    // MARK: NOTIFY client and process tree

    private func startClient() -> String? {
        // Snapshot first: events that arrive after subscribing must not be wiped by the baseline reset.
        tree.reset(baseline: AuditSystemProbe.baseline(), startedAt: AuditSystemProbe.now())
        let tracker = AuditSequenceTracker()
        var created: OpaquePointer?
        let result = es_new_client(&created) { [weak self] _, message in self?.handleNotify(message, tracker: tracker) }
        guard result == ES_NEW_CLIENT_RESULT_SUCCESS, let created else { return auditClientFailure(result) }
        if var token = AuditSystemProbe.selfAuditToken() { _ = es_mute_process(created, &token) }
        // Lifecycle, behaviour and system events always; file events are added by updateSubscriptions when a root is active.
        guard let refused = subscribeAudit(created, fileEvents: false) else { es_delete_client(created); return "ES 订阅失败；未开始采集" }
        refusedEventTypes = refused
        if refused.isEmpty { log.notice("ES client created; all optional event types subscribed") }
        else { log.error("ES client created; event types refused: \(refused, privacy: .public)") }
        client = created
        fileEventsSubscribed = false
        let timer = DispatchSource.makeTimerSource(queue: samplerQueue)
        timer.schedule(deadline: .now(), repeating: 2, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.uploadCache.prune(activeUsers: Set(self.activeTargets().filter { $0.root == "/" }.map { $0.session.uid }))
            self.sampleNetwork()
        }
        sampler = timer; timer.resume()
        return nil
    }

    /// File events are the expensive part of the subscription; a telemetry-only client does not receive them.
    private func updateSubscriptions() {
        guard let client else { return }
        lock.lock(); let wantsFiles = sessions.values.contains { $0.root != nil }; lock.unlock()
        guard wantsFiles != fileEventsSubscribed else { return }
        var types = fileEventTypes
        let result = wantsFiles ? es_subscribe(client, &types, UInt32(types.count)) : es_unsubscribe(client, &types, UInt32(types.count))
        if result == ES_RETURN_SUCCESS { fileEventsSubscribed = wantsFiles; log.notice("file events \(wantsFiles ? "subscribed" : "unsubscribed", privacy: .public)") }
        else { log.error("file event subscription change failed (wanted \(wantsFiles))") }
        if wantsFiles, listingClient == nil { listingClient = startListingClient() }
        if !wantsFiles, let listingClient { es_delete_client(listingClient); self.listingClient = nil }
    }

    /// READDIR happens constantly (Spotlight, Finder, file watchers); a separate client with inverted target muting
    /// is handed listings of credential folders only. Optional: a failure leaves the rest of the audit running.
    private func startListingClient() -> OpaquePointer? {
        var created: OpaquePointer?
        let result = es_new_client(&created) { [weak self] _, message in self?.handleListing(message) }
        guard result == ES_NEW_CLIENT_RESULT_SUCCESS, let created else { log.error("listing client not created: \(result.rawValue)"); return nil }
        var types = [ES_EVENT_TYPE_NOTIFY_READDIR]
        guard es_unmute_all_target_paths(created) == ES_RETURN_SUCCESS, es_invert_muting(created, ES_MUTE_INVERSION_TYPE_TARGET_PATH) == ES_RETURN_SUCCESS,
              credentialListingPrefixes().allSatisfy({ es_mute_path(created, $0, ES_MUTE_PATH_TYPE_TARGET_PREFIX) == ES_RETURN_SUCCESS }),
              es_subscribe(created, &types, UInt32(types.count)) == ES_RETURN_SUCCESS else {
            es_delete_client(created); log.error("listing client setup failed"); return nil
        }
        if var token = AuditSystemProbe.selfAuditToken() { _ = es_mute_process(created, &token) }
        return created
    }

    private func handleListing(_ message: UnsafePointer<es_message_t>) {
        guard let listing = auditListing(message, tree: tree),
              auditBehaviorKeeps(listing.behavior, facts: listing.facts, node: listing.node, repeats: behaviorRepeats) else { return }
        broadcast(auditPayload(message, kind: listing.behavior.kind, path: listing.behavior.path, destination: nil, facts: listing.facts, node: listing.node),
                  paths: [listing.behavior.path])
    }

    private func stopIfUnused() {
        lock.lock(); let active = sessions.values.contains { $0.root != nil || $0.telemetry }; lock.unlock()
        guard !active else { return }
        if let protectionClient { prompts.flush(reason: "审计已停止"); es_delete_client(protectionClient); self.protectionClient = nil; activeProtection = nil }
        if let listingClient { es_delete_client(listingClient); self.listingClient = nil }
        if let client { es_delete_client(client); self.client = nil }
        fileEventsSubscribed = false
        sampler?.cancel(); sampler = nil
        uploadCache.prune(activeUsers: [])
        samplerQueue.async { [weak self] in self?.knownSockets = [:] }
        snapshotQueue.async { [weak self] in self?.identityCache = [:]; self?.portCache = nil; self?.lastSnapshot = nil; self?.lastConnections = nil }
    }

    private func handleNotify(_ message: UnsafePointer<es_message_t>, tracker: AuditSequenceTracker) {
        let msg = message.pointee
        let gap = msg.version >= 2 ? tracker.observe(type: msg.event_type.rawValue, sequence: msg.seq_num) : 0
        if gap > 0 { broadcast(["kind": "kernel-events-dropped", "eventType": msg.event_type.rawValue, "count": String(gap)]) }
        let lifecycle = applyLifecycle(message, to: tree)
        if msg.event_type == ES_EVENT_TYPE_NOTIFY_EXEC {
            let target = msg.event.exec.target
            let uid = target.pointee.audit_token.val.1
            uploadCache.didExec(processKey(target.pointee.audit_token))
            let executable = tokenString(target.pointee.executable.pointee.path)
            if AuditUpload.tools.contains((executable as NSString).lastPathComponent.lowercased()),
               activeTargets().contains(where: { $0.root == "/" && $0.session.uid == uid }),
               let exec = execEvent(message), es_exec_arg_count(exec) <= 64 {
                let facts = processFacts(target, version: msg.version)
                let node = tree.resolve(facts)
                if node.root != nil, let upload = AuditUpload.parse(executable: facts.executable,
                        arguments: execArguments(exec, limit: 64), cwd: node.cwd), !upload.files.isEmpty {
                    uploadCache.remember(facts, uid: uid, command: upload)
                }
            }
        }
        if let behavior = auditBehavior(message, tree: tree, downloads: downloads) {
            if behavior.behavior.kind == "exec-downloaded", let root = behavior.node.root { tainted.mark(root.id) }
            guard auditBehaviorKeeps(behavior.behavior, facts: behavior.facts, node: behavior.node, repeats: behaviorRepeats) else { return }
            var payload = auditPayload(message, kind: behavior.behavior.kind, path: behavior.behavior.path, destination: behavior.behavior.destination,
                                       facts: behavior.facts, node: behavior.node, detail: behavior.behavior.detail)
            let security = systemEventTypes.contains(msg.event_type) || versionedSystemEventTypes.contains(msg.event_type)
            if security { payload["category"] = "security" }
            broadcast(payload, paths: [behavior.behavior.path, behavior.behavior.destination].compactMap { $0 }, telemetry: security)
            return
        }
        if lifecycle { return }
        guard let file = auditFileFacts(message) else { return }
        let facts = processFacts(msg.process, version: msg.version)
        let node = tree.resolve(facts)
        trackDownload(file, facts: facts, node: node, downloads: downloads)
        let targets = activeTargets()
        guard !targets.isEmpty else { return }
        if msg.event_type == ES_EVENT_TYPE_NOTIFY_OPEN, node.root != nil, msg.event.open.fflag & FREAD != 0,
           !msg.event.open.file.pointee.path_truncated,
           msg.event.open.file.pointee.stat.st_mode & S_IFMT == S_IFREG,
           file.path.hasPrefix("/Users/") || file.path.hasPrefix("/Volumes/") || file.path.hasPrefix("/private/tmp/"),
           file.path.utf8.count <= 1024, !file.path.contains("/Library/"), !file.path.contains("/node_modules/"),
           !file.path.contains("/.git/"), !file.path.contains("/.cache/"),
           !AuditPathRules.ownsSecret(executable: facts.executable, path: file.path) {
            let uid = msg.process.pointee.audit_token.val.1
            if targets.contains(where: { $0.root == "/" && $0.session.uid == uid }) {
                uploadCache.remember(facts, uid: uid, path: file.path)
            }
        }
        var focus: Bool?
        let selections = targets.map { target -> Bool in
            guard target.root == "/" else { return auditPathMatches(file.path, file.destination, root: target.root) }
            if focus == nil { focus = auditFocusKeeps(file, facts: facts, node: node, repeats: repeats) }
            return focus ?? false
        }
        let payload = selections.contains(true)
            ? auditPayload(message, kind: file.kind, path: file.path, destination: file.destination, modified: file.modified, facts: facts, node: node) : nil
        lock.lock(); defer { lock.unlock() }
        for (target, selected) in zip(targets, selections) where sessions[target.id] === target.session && target.session.generation == target.generation {
            if let payload, selected { target.session.events.append(payload) }
            else if target.root == "/" { target.session.filtered &+= 1 }
        }
    }

    private func activeTargets() -> [(id: UUID, session: AuditIPCSession, root: String, generation: UUID)] {
        lock.lock(); defer { lock.unlock() }
        return sessions.compactMap { id, session in session.root.map { (id, session, $0, session.generation) } }
    }

    /// Path-scoped sessions only receive events inside their directory; whole-machine sessions receive all.
    /// Security events also reach telemetry-only sessions, which have no root.
    private func broadcast(_ payload: [String: Any], paths: [String] = [], telemetry: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        for session in sessions.values {
            if let root = session.root {
                guard root == "/" || paths.isEmpty || paths.contains(where: { auditPathMatches($0, nil, root: root) }) else { continue }
            } else {
                guard telemetry, session.telemetry else { continue }
            }
            session.events.append(payload)
        }
    }

    // MARK: Network sampling for AI process trees

    private func sampleNetwork() {
        let auditStart = tree.auditStart
        var alive = Set<String>()
        var payloads: [[String: Any]] = []
        for (pid, node) in tree.attributedProcesses() {
            let id = "\(pid)@\(node.start)"
            guard alive.insert(id).inserted, let sockets = AuditSystemProbe.sockets(pid: pid, start: node.start) else { continue }
            let previous = knownSockets[id]
            knownSockets[id] = Set(sockets.map(\.id))
            for socket in sockets where previous?.contains(socket.id) != true {
                var payload: [String: Any] = ["schemaVersion": 2, "eventID": UUID().uuidString, "kind": "network", "pid": pid,
                    "executable": node.executable, "protocol": socket.protocolName, "local": socket.local, "remote": socket.remote,
                    "state": socket.state, "receivedAt": Date().timeIntervalSince1970,
                    "preexisting": previous == nil && node.start < auditStart]
                addAttribution(node, to: &payload)
                payloads.append(payload)
            }
        }
        knownSockets = knownSockets.filter { alive.contains($0.key) }
        for payload in payloads { broadcast(payload) }
    }

    // MARK: AUTH protection

    /// Applies the newest policy among active sessions. Without a NOTIFY client there is no process tree, so no AUTH client.
    private func refreshProtection() -> String? {
        lock.lock()
        var desired = sessions.values.filter { $0.root != nil && $0.protection != nil }.max { $0.protectionStamp < $1.protectionStamp }?.protection
        lock.unlock()
        // Protecting the host also protects this extension, whose path only the extension knows.
        if var policy = desired, !policy.processes.isEmpty, let own = Bundle.main.executablePath, !policy.processes.contains(own) {
            policy.processes.append(own); desired = policy
        }
        let effective = client == nil ? nil : desired
        if effective == activeProtection, (protectionClient != nil) == (effective != nil) { return nil }
        if let protectionClient { prompts.flush(reason: "保护策略已变更"); es_delete_client(protectionClient); self.protectionClient = nil }
        activeProtection = nil
        guard let effective else { return nil }
        var created: OpaquePointer?
        // The handler must always answer; an unanswered AUTH event blocks the caller until the kernel deadline.
        let result = es_new_client(&created) { [weak self] client, message in
            guard let self else { respondProtection(client, message, allow: true); return }
            self.authorize(client, message, policy: effective)
        }
        guard result == ES_NEW_CLIENT_RESULT_SUCCESS, let created else { return auditClientFailure(result) }
        func fail(_ message: String) -> String { es_delete_client(created); return message }
        guard es_unmute_all_target_paths(created) == ES_RETURN_SUCCESS,
              es_invert_muting(created, ES_MUTE_INVERSION_TYPE_TARGET_PATH) == ES_RETURN_SUCCESS else { return fail("ES 保护范围设置失败；未启用拦截") }
        let volumes = ["", AuditProtectionPolicy.dataVolume]
        for directory in effective.directories + effective.writeDirectories {
            for volume in volumes where es_mute_path(created, volume + directory + "/", ES_MUTE_PATH_TYPE_TARGET_PREFIX) != ES_RETURN_SUCCESS {
                return fail("ES 保护范围设置失败；未启用拦截")
            }
        }
        for file in effective.files + effective.writeFiles + effective.toolConfigFiles {
            for volume in volumes where es_mute_path(created, volume + file, ES_MUTE_PATH_TYPE_TARGET_LITERAL) != ES_RETURN_SUCCESS {
                return fail("ES 保护范围设置失败；未启用拦截")
            }
        }
        // The prefixes above end in "/", so an event naming a protected folder itself, or a folder above one, would
        // pass unseen: renaming or cloning ~/.ssh, ~/.config or the home folder moves or copies the keys inside.
        // Folders above are selected for those two events only; files are created and renamed in them all the time.
        // These selections and the ssh one below add to the rules above; one failing must not switch protection off.
        var unselected: [String] = []
        let folderEvents = [ES_EVENT_TYPE_AUTH_RENAME, ES_EVENT_TYPE_AUTH_CLONE, ES_EVENT_TYPE_AUTH_CREATE, ES_EVENT_TYPE_AUTH_LINK, ES_EVENT_TYPE_AUTH_COPYFILE]
        let ancestorEvents = [ES_EVENT_TYPE_AUTH_RENAME, ES_EVENT_TYPE_AUTH_CLONE]
        for (paths, events) in [(effective.protectedFolders, folderEvents), (effective.protectedAncestors, ancestorEvents)] {
            for path in paths {
                for volume in volumes where es_mute_path_events(created, volume + path, ES_MUTE_PATH_TYPE_TARGET_LITERAL, events, events.count) != ES_RETURN_SUCCESS {
                    unselected.append(volume + path)
                }
            }
        }
        // Commands live on the sealed system volume; sockets are matched by prefix because launchd randomises the directory.
        for executable in effective.executables where es_mute_path(created, executable, ES_MUTE_PATH_TYPE_TARGET_LITERAL) != ES_RETURN_SUCCESS {
            return fail("ES 保护范围设置失败；未启用拦截")
        }
        for socket in effective.sockets {
            for volume in volumes where es_mute_path(created, volume + socket.prefix, ES_MUTE_PATH_TYPE_TARGET_PREFIX) != ES_RETURN_SUCCESS {
                return fail("ES 保护范围设置失败；未启用拦截")
            }
        }
        // Signals, suspension and task ports name the target process by its executable.
        for process in effective.processes {
            for volume in volumes where es_mute_path(created, volume + process, ES_MUTE_PATH_TYPE_TARGET_LITERAL) != ES_RETURN_SUCCESS {
                return fail("ES 保护范围设置失败；未启用拦截")
            }
        }
        if !effective.preferenceDomains.isEmpty, es_mute_path(created, AuditPreferenceCommand.executable, ES_MUTE_PATH_TYPE_TARGET_LITERAL) != ES_RETURN_SUCCESS {
            return fail("ES 保护范围设置失败；未启用拦截")
        }
        // Every ssh start is checked for another configuration file; see AuditOwnerRule.revokes.
        if effective.owners.contains(where: { $0.executables.contains(AuditOwnerRule.ssh) }) {
            let execOnly = [ES_EVENT_TYPE_AUTH_EXEC]
            if es_mute_path_events(created, AuditOwnerRule.ssh, ES_MUTE_PATH_TYPE_TARGET_LITERAL, execOnly, execOnly.count) != ES_RETURN_SUCCESS {
                unselected.append(AuditOwnerRule.ssh)
            }
        }
        if !unselected.isEmpty { log.error("Protection selections failed: \(unselected.joined(separator: ", "), privacy: .public)") }
        if effective.uploads {
            for executable in AuditUpload.systemExecutables where es_mute_path(created, executable, ES_MUTE_PATH_TYPE_TARGET_LITERAL) != ES_RETURN_SUCCESS {
                return fail("ES 保护范围设置失败；未启用拦截")
            }
            for prefix in AuditUpload.packagePrefixes {
                for volume in volumes where es_mute_path(created, volume + prefix, ES_MUTE_PATH_TYPE_TARGET_PREFIX) != ES_RETURN_SUCCESS {
                    return fail("ES 保护范围设置失败；未启用拦截")
                }
            }
        }
        if var token = AuditSystemProbe.selfAuditToken() { _ = es_mute_process(created, &token) }
        prompts.activate(created, timeoutBlocks: effective.timeoutBlocks)
        var types = protectionEventTypes + (effective.processes.isEmpty ? [] : tamperEventTypes)
        guard es_subscribe(created, &types, UInt32(types.count)) == ES_RETURN_SUCCESS else { return fail("ES 保护订阅失败；未启用拦截") }
        protectionClient = created
        activeProtection = effective
        return nil
    }

    private func authorize(_ client: OpaquePointer, _ message: UnsafePointer<es_message_t>, policy: AuditProtectionPolicy) {
        guard let target = protectionTarget(message) else { respondProtection(client, message, allow: true); return }
        // AI Lock's agent-hook helper runs the same executable inside the AI tree; the agent must stay able to stop
        // it on timeout. The instance being protected was started outside every AI tree.
        if case .process = target.request, let process = authTargetProcess(message),
           tree.resolve(processFacts(process, version: message.pointee.version)).root != nil {
            respondProtection(client, message, allow: true); return
        }
        let facts = processFacts(authActor(message), version: message.pointee.version)
        if message.pointee.event_type == ES_EVENT_TYPE_AUTH_EXEC { noteRevokedOwner(message) }
        let node = tree.resolve(facts)
        // Events reach this handler in order, so an ssh's exec is seen before any file it opens.
        let ownerRights = facts.platformBinary == true && !ownerRevocations.contains(AuditMarks.process(pid: facts.key.pid, start: facts.start))
        let decision = policy.decision(target.request, executable: facts.executable, ownerRights: ownerRights, aiToolItself: node.kind == "self",
                                       attributedToAI: node.root != nil)
        if decision != .ask { respondProtection(client, message, allow: decision != .deny) }
        guard decision != .allow else { return }
        let paths = target.request.paths
        var payload = auditPayload(message, kind: "auth", path: paths.first ?? "", destination: paths.dropFirst().first, facts: facts, node: node)
        payload["authEvent"] = target.action
        if case .upload(let upload) = target.request { payload["detail"] = upload.summary }
        guard decision == .ask else {
            payload["decision"] = decision == .deny ? "denied" : "would-deny"
            broadcast(payload, paths: paths)
            return
        }
        let rule = policy.rule(for: target.request) ?? paths.first ?? ""
        let key = (node.root?.id ?? "") + "|" + rule
        payload["rule"] = rule
        let tainted = node.root.map { self.tainted.contains($0.id) } ?? false
        if tainted { payload["tainted"] = true }
        // A tree that ran something it had just downloaded is asked again: an earlier "allow" was for what it did before.
        guard let remembered = prompts.remembered(key), !(tainted && remembered) else {
            prompts.ask(client: client, message: message, key: key, payload: payload, paths: paths)
            return
        }
        respondProtection(client, message, allow: remembered)
        // A remembered answer can cover thousands of opens; one record per rule and minute is the fact.
        guard !rememberedRepeats.isRepeat(key, now: Date().timeIntervalSince1970) else { return }
        payload["decision"] = remembered ? "user-allowed" : "user-denied"
        payload["detail"] = "按本会话记住的选择"
        broadcast(payload, paths: paths)
    }

    private func noteRevokedOwner(_ message: UnsafePointer<es_message_t>) {
        let target = message.pointee.event.exec.target
        guard let exec = execEvent(message),
              AuditOwnerRule.revokes(executable: tokenString(target.pointee.executable.pointee.path), arguments: execArguments(exec, limit: 64)) else { return }
        let facts = processFacts(target, version: message.pointee.version)
        ownerRevocations.mark(AuditMarks.process(pid: facts.key.pid, start: facts.start))
    }
}
