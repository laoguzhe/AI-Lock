import Foundation
import EndpointSecurity

final class AuditIPCSession: NSObject, AILockAuditIPC {
    weak var service: AuditIPCService?
    let events = AuditEventBuffer(capacity: 5000)
    fileprivate var root: String?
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
}

/// Signed host connections own independent roots and bounded in-memory windows. One NOTIFY client feeds the
/// process tree for every session; an optional AUTH client only sees protected paths via inverted target muting.
final class AuditIPCService: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let team: String
    private let queue = DispatchQueue(label: "com.laogu.ailock.audit-configuration")
    private let samplerQueue = DispatchQueue(label: "com.laogu.ailock.audit-network", qos: .utility)
    private let lock = NSLock()
    private let tree = AuditProcessTree()
    private let repeats = AuditRepeatFilter()
    private var sessions: [UUID: AuditIPCSession] = [:]
    private var stamp: UInt64 = 0
    // Touched only on `queue`.
    private var client: OpaquePointer?
    private var protectionClient: OpaquePointer?
    private var activeProtection: AuditProtectionPolicy?
    private var sampler: DispatchSourceTimer?
    // Touched only on `samplerQueue`.
    private var knownSockets: [String: Set<String>] = [:]

    init(team: String, serviceName: String) { self.team = team; listener = NSXPCListener(machServiceName: serviceName); super.init(); listener.delegate = self }
    func start() { listener.resume() }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        lock.lock()
        guard sessions.count < 16 else { lock.unlock(); return false }
        let id = UUID(), session = AuditIPCSession(); session.service = self; sessions[id] = session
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
            let protectionFailure = refreshProtection()
            let message = root == nil ? "已停止采集" : root == "/" ? "全机审计已开始：保留敏感路径访问与 AI 进程树活动" : "已配置目录；NOTIFY 元数据审计已开始"
            reply(true, protectionFailure.map { message + "；" + $0 } ?? message)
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
            case .enforce: reply(true, "拦截已开启：AI 进程树访问受保护位置将被拒绝")
            }
        }
    }

    func takeFiltered(_ session: AuditIPCSession) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        let count = session.filtered; session.filtered = 0
        return count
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
        var types = auditEventTypes
        guard es_subscribe(created, &types, UInt32(types.count)) == ES_RETURN_SUCCESS else { es_delete_client(created); return "ES 订阅失败；未开始采集" }
        client = created
        let timer = DispatchSource.makeTimerSource(queue: samplerQueue)
        timer.schedule(deadline: .now(), repeating: 2, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.sampleNetwork() }
        sampler = timer; timer.resume()
        return nil
    }

    private func stopIfUnused() {
        lock.lock(); let active = sessions.values.contains { $0.root != nil }; lock.unlock()
        guard !active else { return }
        if let protectionClient { es_delete_client(protectionClient); self.protectionClient = nil; activeProtection = nil }
        if let client { es_delete_client(client); self.client = nil }
        sampler?.cancel(); sampler = nil
        samplerQueue.async { [weak self] in self?.knownSockets = [:] }
    }

    private func handleNotify(_ message: UnsafePointer<es_message_t>, tracker: AuditSequenceTracker) {
        let msg = message.pointee
        let gap = msg.version >= 2 ? tracker.observe(type: msg.event_type.rawValue, sequence: msg.seq_num) : 0
        if gap > 0 { broadcast(["kind": "kernel-events-dropped", "eventType": msg.event_type.rawValue, "count": String(gap)]) }
        if applyLifecycle(message, to: tree) { return }
        guard let file = auditFileFacts(message) else { return }
        let facts = processFacts(msg.process, version: msg.version)
        let node = tree.resolve(facts)
        let targets = activeTargets()
        guard !targets.isEmpty else { return }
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
    private func broadcast(_ payload: [String: Any], paths: [String] = []) {
        lock.lock(); defer { lock.unlock() }
        for session in sessions.values {
            guard let root = session.root, root == "/" || paths.isEmpty || paths.contains(where: { auditPathMatches($0, nil, root: root) }) else { continue }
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
        let desired = sessions.values.filter { $0.root != nil && $0.protection != nil }.max { $0.protectionStamp < $1.protectionStamp }?.protection
        lock.unlock()
        let effective = client == nil ? nil : desired
        if effective == activeProtection, (protectionClient != nil) == (effective != nil) { return nil }
        if let protectionClient { es_delete_client(protectionClient); self.protectionClient = nil }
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
        for directory in effective.directories {
            for volume in volumes where es_mute_path(created, volume + directory + "/", ES_MUTE_PATH_TYPE_TARGET_PREFIX) != ES_RETURN_SUCCESS {
                return fail("ES 保护范围设置失败；未启用拦截")
            }
        }
        for file in effective.files {
            for volume in volumes where es_mute_path(created, volume + file, ES_MUTE_PATH_TYPE_TARGET_LITERAL) != ES_RETURN_SUCCESS {
                return fail("ES 保护范围设置失败；未启用拦截")
            }
        }
        if var token = AuditSystemProbe.selfAuditToken() { _ = es_mute_process(created, &token) }
        var types = protectionEventTypes
        guard es_subscribe(created, &types, UInt32(types.count)) == ES_RETURN_SUCCESS else { return fail("ES 保护订阅失败；未启用拦截") }
        protectionClient = created
        activeProtection = effective
        return nil
    }

    private func authorize(_ client: OpaquePointer, _ message: UnsafePointer<es_message_t>, policy: AuditProtectionPolicy) {
        guard let target = protectionTarget(message) else { respondProtection(client, message, allow: true); return }
        let facts = processFacts(message.pointee.process, version: message.pointee.version)
        let node = tree.resolve(facts)
        let decision = policy.decision(paths: target.paths, executable: facts.executable, attributedToAI: node.root != nil)
        respondProtection(client, message, allow: decision != .deny)
        guard decision != .allow else { return }
        var payload = auditPayload(message, kind: "auth", path: target.paths.first ?? "", destination: target.paths.dropFirst().first,
                                   facts: facts, node: node)
        payload["authEvent"] = target.action
        payload["decision"] = decision == .deny ? "denied" : "would-deny"
        broadcast(payload, paths: target.paths)
    }
}
