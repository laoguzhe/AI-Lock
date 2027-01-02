import Foundation
import Combine
import SQLite3
import CryptoKit
import LocalAuthentication
import Security

/// Touch ID, Apple Watch or the login password before protection is weakened: a program posting clicks for an AI
/// cannot pass it. One success covers the next five minutes, the way sudo remembers a password.
enum OwnerConfirmation {
    private static var confirmedAt: Date?
    static func confirm(_ reason: String, done: @escaping (Bool) -> Void) {
        if let confirmedAt, Date().timeIntervalSince(confirmedAt) < 300 { done(true); return }
        let context = LAContext()
        var error: NSError?
        // An account without a password has nothing to confirm with; locking its owner out would protect no one.
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { done(true); return }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: L10n.text(reason)) { success, _ in
            DispatchQueue.main.async {
                if success { confirmedAt = Date() }
                done(success)
            }
        }
    }
}

/// Protection settings live in the app's preferences, which any program the user runs can rewrite with `defaults`.
/// An HMAC under a key in the login keychain tells the app's own saves from anyone else's; another program reading
/// the key makes macOS ask the user first.
struct ProtectionSeal {
    /// The key, and whether it was made just now, before anything was sealed. Nil when the keychain is unavailable.
    let key: () -> (key: SymmetricKey, new: Bool)?
    static let keychain = ProtectionSeal {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.laogu.ailock.protection-seal",
                                    kSecAttrAccount as String: "hmac"]
        var item: CFTypeRef?
        let found = SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &item)
        if found == errSecSuccess, let data = item as? Data, data.count == 32 { return (SymmetricKey(data: data), false) }
        guard found == errSecItemNotFound else { return nil }
        let made = SymmetricKey(size: .bits256)
        guard SecItemAdd(query.merging([kSecValueData as String: made.withUnsafeBytes { Data($0) }]) { $1 } as CFDictionary, nil) == errSecSuccess else { return nil }
        return (made, true)
    }
    /// Binaries other than the app, such as tests, keep one key per process and leave the keychain alone.
    static let process: ProtectionSeal = {
        let made = SymmetricKey(size: .bits256)
        var first = true
        return ProtectionSeal { defer { first = false }; return (made, first) }
    }()
}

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

    func uploadEvidence(pid: Int32, start: Date, before: Date, completion: @escaping (AuditUploadEvidence) -> Void) {
        guard freshConnectionSnapshot()?.supportsUploadEvidence == true,
              let proxy = connection?.remoteObjectProxyWithErrorHandler({ _ in }) as? AILockAuditIPC else { return }
        let current = generation
        proxy.uploadEvidence?(pid, start: Int64((start.timeIntervalSince1970 * 1_000_000).rounded()),
                              before: before.timeIntervalSince1970) { [weak self] data in
            guard let data, data.count <= 64 * 1024,
                  let evidence = try? JSONDecoder().decode(AuditUploadEvidence.self, from: data) else { return }
            DispatchQueue.main.async {
                guard self?.generation == current else { return }
                completion(evidence)
            }
        }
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
    /// Set for an answer that holds for a while ("1 小时内都放行"); nil holds until withdrawn.
    var until: Date?
    var id: String { tool + "\n" + rule + "\n" + title }
    func holds(at now: Date = Date()) -> Bool { until.map { $0 > now } ?? true }
}

/// File and network audit history in SQLite. A save writes only the rows added or dropped since the last save.
/// With a key, every row carries an HMAC of its content and the set of row IDs one more, so rows rewritten, planted
/// or deleted by anything but this app show up at the next load. Retention drops rows from the middle, so the IDs are
/// sealed as a set rather than chained.
private final class AuditHistoryStore {
    struct Snapshot {
        var events: [FileAuditRecord]
        var network: [NetworkAuditRecord]
        var gaps: [String]
        var reviewed: Set<UUID>
        var clearedAt: Date?
        /// Read from the JSON file of earlier versions; it is removed once a save has copied it into the database.
        var legacy = false
        /// Rows whose seal did not match, plus one when rows were added or removed behind the app's back.
        var tampered = 0
    }
    enum Failure: Error { case tooLarge }
    private struct Meta: Codable, Equatable { let gaps: [String]; let reviewed: Set<UUID>; let clearedAt: Date? }
    private struct LegacyHistory: Codable { let events: [FileAuditRecord]; let gaps: [String]; let reviewed: Set<UUID>; let clearedAt: Date?; let network: [NetworkAuditRecord]? }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let url: URL
    private let key: SymmetricKey?
    private var legacyURL: URL { url.deletingPathExtension().appendingPathExtension("json") }
    private var db: OpaquePointer?
    private var storedFiles = Set<UUID>(), storedNetwork = Set<UUID>()
    private var storedMeta: Data?
    private var storedDigest: Data?

    init(url: URL, key: SymmetricKey? = nil) { self.url = url; self.key = key }
    deinit { if let db { sqlite3_close(db) } }

    private func seal(_ id: UUID, _ record: Data) -> Data? {
        key.map { Data(HMAC<SHA256>.authenticationCode(for: Data(id.uuidString.utf8) + record, using: $0)) }
    }
    private func digest(_ ids: Set<UUID>) -> Data? {
        key.map { Data(HMAC<SHA256>.authenticationCode(for: Data(ids.map(\.uuidString).sorted().joined(separator: "\n").utf8), using: $0)) }
    }

    /// Nil when nothing has been recorded yet. A damaged database is moved aside so later saves start afresh.
    func load() throws -> Snapshot? {
        if FileManager.default.fileExists(atPath: url.path) {
            do { return try loadDatabase() } catch let error as NSError where error.domain == "AILock.AuditHistory" && [SQLITE_CORRUPT, SQLITE_NOTADB].contains(Int32(error.code)) {
                moveAside()
                throw error
            }
        }
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return nil }
        let size = (try FileManager.default.attributesOfItem(atPath: legacyURL.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= 32 * 1024 * 1024 else { throw Failure.tooLarge }
        let history = try JSONDecoder().decode(LegacyHistory.self, from: Data(contentsOf: legacyURL))
        return Snapshot(events: history.events, network: history.network ?? [], gaps: history.gaps, reviewed: history.reviewed, clearedAt: history.clearedAt, legacy: true)
    }

    func save(_ snapshot: Snapshot) throws {
        let db = try open()
        let encoder = JSONEncoder()
        let fileIDs = Set(snapshot.events.map(\.id)), networkIDs = Set(snapshot.network.map(\.id))
        let meta = try encoder.encode(Meta(gaps: snapshot.gaps, reviewed: snapshot.reviewed, clearedAt: snapshot.clearedAt))
        try Self.exec(db, "BEGIN IMMEDIATE")
        do {
            try Self.delete(db, from: "file_events", storedFiles.subtracting(fileIDs))
            try insert(db, into: "file_events", snapshot.events.filter { !storedFiles.contains($0.id) }.map { ($0.id, $0.date, try encoder.encode($0)) })
            try Self.delete(db, from: "network_events", storedNetwork.subtracting(networkIDs))
            try insert(db, into: "network_events", snapshot.network.filter { !storedNetwork.contains($0.id) }.map { ($0.id, $0.date, try encoder.encode($0)) })
            if meta != storedMeta { try Self.putMeta(db, "state", meta) }
            let sealed = digest(fileIDs.union(networkIDs))
            if let sealed, sealed != storedDigest { try Self.putMeta(db, "digest", sealed) }
            try Self.exec(db, "COMMIT")
            storedDigest = sealed ?? storedDigest
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
        storedFiles = fileIDs; storedNetwork = networkIDs; storedMeta = meta
        if FileManager.default.fileExists(atPath: legacyURL.path) { try? FileManager.default.removeItem(at: legacyURL) }
    }

    private static func putMeta(_ db: OpaquePointer, _ key: String, _ value: Data) throws {
        let statement = try prepare(db, "INSERT OR REPLACE INTO history_meta (key, value) VALUES (?, ?)")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, transient)
        _ = value.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), transient) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw error(db) }
    }

    private static func meta(_ db: OpaquePointer, _ key: String) throws -> Data? {
        let statement = try prepare(db, "SELECT value FROM history_meta WHERE key = ?")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
    }

    private func loadDatabase() throws -> Snapshot {
        let db = try open()
        let decoder = JSONDecoder()
        // A database written before rows were sealed is sealed now, as it is; from then on a mismatch is tampering.
        let digestData = try Self.meta(db, "digest")
        let verify = key != nil && digestData != nil
        var tampered = 0, unsealed: [(String, UUID, Data)] = []
        let (fileIDs, events) = try rows(db, from: "file_events", as: FileAuditRecord.self, verify: verify, tampered: &tampered, unsealed: &unsealed)
        let (networkIDs, network) = try rows(db, from: "network_events", as: NetworkAuditRecord.self, verify: verify, tampered: &tampered, unsealed: &unsealed)
        if verify, digest(fileIDs.union(networkIDs)) != digestData { tampered += 1 }
        // Sealed now as found, so a change is reported once rather than at every launch.
        if key != nil, !verify || tampered > 0 {
            try Self.exec(db, "BEGIN IMMEDIATE")
            do {
                for (table, id, record) in unsealed { try updateSeal(db, table: table, id: id, record: record) }
                if let sealed = digest(fileIDs.union(networkIDs)) { try Self.putMeta(db, "digest", sealed) }
                try Self.exec(db, "COMMIT")
            } catch { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw error }
        }
        let metaData = try Self.meta(db, "state")
        let meta = metaData.flatMap { try? decoder.decode(Meta.self, from: $0) }
        storedFiles = fileIDs; storedNetwork = networkIDs; storedMeta = metaData; storedDigest = digest(fileIDs.union(networkIDs))
        return Snapshot(events: events, network: network, gaps: meta?.gaps ?? [], reviewed: meta?.reviewed ?? [], clearedAt: meta?.clearedAt, tampered: tampered)
    }

    private func open() throws -> OpaquePointer {
        if let db { return db }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw NSError(domain: "AILock.AuditHistory", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法打开历史数据库"])
        }
        // The WAL and shared-memory files take the database file's permissions when SQLite creates them.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        sqlite3_busy_timeout(pointer, 3000)
        do {
            try Self.exec(pointer, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; CREATE TABLE IF NOT EXISTS file_events (id TEXT PRIMARY KEY, event_date REAL NOT NULL, record BLOB NOT NULL); CREATE TABLE IF NOT EXISTS network_events (id TEXT PRIMARY KEY, event_date REAL NOT NULL, record BLOB NOT NULL); CREATE TABLE IF NOT EXISTS history_meta (key TEXT PRIMARY KEY, value BLOB NOT NULL);")
            // Databases from before rows were sealed gain the column; on later opens it already exists and this fails harmlessly.
            for table in ["file_events", "network_events"] { sqlite3_exec(pointer, "ALTER TABLE \(table) ADD COLUMN seal BLOB", nil, nil, nil) }
        } catch {
            sqlite3_close(pointer)
            throw error
        }
        for path in [url.path + "-wal", url.path + "-shm"] where FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
        db = pointer
        return pointer
    }

    private func moveAside() {
        if let db { sqlite3_close(db); self.db = nil }
        for suffix in ["", "-wal", "-shm"] {
            let source = URL(fileURLWithPath: url.path + suffix), target = URL(fileURLWithPath: url.path + suffix + ".broken")
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.moveItem(at: source, to: target)
        }
    }

    /// Rows that no longer decode are left out of the result but keep their IDs, so the next save deletes them.
    /// With `verify`, a row whose seal does not match its content counts as tampered; without it, rows lacking a
    /// seal are collected for sealing.
    private func rows<T: Decodable>(_ db: OpaquePointer, from table: String, as type: T.Type, verify: Bool, tampered: inout Int,
                                    unsealed: inout [(String, UUID, Data)]) throws -> (Set<UUID>, [T]) {
        let statement = try Self.prepare(db, "SELECT id, record, seal FROM \(table) ORDER BY event_date DESC")
        defer { sqlite3_finalize(statement) }
        let decoder = JSONDecoder()
        var ids = Set<UUID>(), records: [T] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw Self.error(db) }
            guard let text = sqlite3_column_text(statement, 0), let id = UUID(uuidString: String(cString: text)) else { continue }
            ids.insert(id)
            guard let bytes = sqlite3_column_blob(statement, 1) else { continue }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
            let stored = sqlite3_column_blob(statement, 2).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, 2))) }
            if verify, stored != seal(id, data) { tampered += 1; unsealed.append((table, id, data)) }
            if !verify, stored == nil { unsealed.append((table, id, data)) }
            guard let record = try? decoder.decode(T.self, from: data) else { continue }
            records.append(record)
        }
        return (ids, records)
    }

    private func updateSeal(_ db: OpaquePointer, table: String, id: UUID, record: Data) throws {
        guard let sealed = seal(id, record) else { return }
        let statement = try Self.prepare(db, "UPDATE \(table) SET seal = ? WHERE id = ?")
        defer { sqlite3_finalize(statement) }
        _ = sealed.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count), Self.transient) }
        sqlite3_bind_text(statement, 2, id.uuidString, -1, Self.transient)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.error(db) }
    }

    private func insert(_ db: OpaquePointer, into table: String, _ rows: [(UUID, Date, Data)]) throws {
        guard !rows.isEmpty else { return }
        let statement = try Self.prepare(db, "INSERT OR REPLACE INTO \(table) (id, event_date, record, seal) VALUES (?, ?, ?, ?)")
        defer { sqlite3_finalize(statement) }
        for (id, date, record) in rows {
            sqlite3_reset(statement)
            sqlite3_bind_text(statement, 1, id.uuidString, -1, Self.transient)
            sqlite3_bind_double(statement, 2, date.timeIntervalSince1970)
            _ = record.withUnsafeBytes { sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32($0.count), Self.transient) }
            if let sealed = seal(id, record) {
                _ = sealed.withUnsafeBytes { sqlite3_bind_blob(statement, 4, $0.baseAddress, Int32($0.count), Self.transient) }
            } else { sqlite3_bind_null(statement, 4) }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.error(db) }
        }
    }

    private static func delete(_ db: OpaquePointer, from table: String, _ ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        let statement = try prepare(db, "DELETE FROM \(table) WHERE id = ?")
        defer { sqlite3_finalize(statement) }
        for id in ids {
            sqlite3_reset(statement)
            sqlite3_bind_text(statement, 1, id.uuidString, -1, transient)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw error(db) }
        }
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw error(db) }
        return statement
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error(db) }
    }

    private static func error(_ db: OpaquePointer) -> NSError {
        NSError(domain: "AILock.AuditHistory", code: Int(sqlite3_errcode(db)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }
}

/// Connects only after an explicit UI action. Both peers require the same Team ID.
final class AuditExtensionClient: ObservableObject {
    static let shared = AuditExtensionClient()
    static let eventLimit = 10000
    static let networkLimit = 5000
    @Published private(set) var status = "文件审计尚未连接"
    @Published private(set) var active = false
    @Published private(set) var busy = false
    @Published private(set) var events: [FileAuditRecord] = []
    @Published private(set) var network: [NetworkAuditRecord] = []
    @Published private(set) var correlated: Set<UUID> = []
    /// Secret reads with evidence of what followed: an upload command or a connection to a new address.
    @Published private(set) var escalations: [UUID: AuditEscalation] = [:]
    @Published private(set) var gaps: [String] = []
    @Published private(set) var reviewed: Set<UUID> = []
    @Published private(set) var filtered: UInt64 = 0
    /// Recomputed only when events or review marks change; the page must not rescan events per render.
    struct Summary: Equatable {
        var aiSensitive = 0
        /// Stopped by the policy, by the user's answer or by an unanswered prompt.
        var blocked = 0
        /// Requests allowed because nobody answered in time, until the user has looked at them.
        var unreviewedTimeouts = 0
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
    /// Set at launch when the stored settings were rewritten by something other than this app; they are reset.
    @Published private(set) var settingsTampered = false
    /// Set at launch when rows of the local history were rewritten, planted or deleted outside this app.
    @Published private(set) var historyTampered = false
    /// Asks the person at the Mac before protection is weakened. Tests answer for them.
    var confirmOwner: (_ reason: String, _ done: @escaping (Bool) -> Void) -> Void = OwnerConfirmation.confirm
    private static let protectionKey = "audit.protection.v1"
    private static let alwaysAllowKey = "audit.alwaysAllow.v1"
    /// Internet addresses programs started by each AI tool have reached, kept beyond the records so "new" stays new.
    /// Shares the network page's memory as its seed; from then on this list is the audit's own.
    private static let knownHostsKey = "audit.aiKnownHosts.v1"
    private static let networkKnownHostsKey = "network.aiKnownHosts.v1"
    private static let knownHostsLimit = 5000
    private var knownAIHosts: [String: Set<String>] = [:]
    private let sealKey: SymmetricKey?
    private let historyQueue = DispatchQueue(label: "com.laogu.ailock.audit-history")
    /// Touched only on `historyQueue` once `init` has loaded it.
    private let history: AuditHistoryStore
    private let defaults: UserDefaults
    private var clearedAt: Date?
    private var persistScheduled = false
    init(historyURL: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AILock/file-audit-history.sqlite3"),
         defaults: UserDefaults = .standard, seal: ProtectionSeal? = nil) {
        let sealed = (seal ?? (Bundle.main.bundleIdentifier == "com.laogu.ailock" ? .keychain : .process)).key()
        history = AuditHistoryStore(url: historyURL, key: sealed?.key)
        self.defaults = defaults
        var tampered = false
        // Settings saved before sealing existed are taken as they are, once, and sealed.
        func verified(_ key: String) -> Data? {
            guard let data = defaults.data(forKey: key) else { return nil }
            guard let sealed, !sealed.new else { return data }
            guard let mac = defaults.data(forKey: key + ".seal"), HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: data, using: sealed.key) else {
                tampered = true; return nil
            }
            return data
        }
        protection = verified(Self.protectionKey).flatMap { try? JSONDecoder().decode(AuditProtectionSettings.self, from: $0) } ?? AuditProtectionSettings()
        alwaysAllowed = (verified(Self.alwaysAllowKey).flatMap { try? JSONDecoder().decode([AuditAllowRule].self, from: $0) } ?? []).filter { $0.holds() }
        sealKey = sealed?.key
        settingsTampered = tampered
        protectionStatus = protection.mode == .off ? "敏感目录保护未启用" : "文件审计未连接；保护未生效"
        let unsealed = sealed?.new == true && (defaults.data(forKey: Self.protectionKey) != nil || defaults.data(forKey: Self.alwaysAllowKey) != nil)
        if tampered || unsealed {
            store(try? JSONEncoder().encode(protection), forKey: Self.protectionKey)
            store(try? JSONEncoder().encode(alwaysAllowed), forKey: Self.alwaysAllowKey)
        }
        if tampered { protectionStatus = "保护设置被其他程序改动过，已恢复默认；请检查设置" }
        do {
            var historyTampered = 0
            if let stored = try history.load() {
                events = AuditRetention.trim(stored.events, limit: Self.eventLimit)
                network = Self.retainedNetwork(stored.network)
                clearedAt = stored.clearedAt
                gaps = Array(stored.gaps.suffix(20)); reviewed = stored.reviewed.intersection(Set(events.map(\.id)))
                correlated = AuditCorrelation.correlatedIDs(files: events, network: network)
                escalations = AuditCorrelation.escalations(files: events, network: network)
                summarize()
                if stored.legacy || events.count != stored.events.count || network.count != stored.network.count || reviewed.count != stored.reviewed.count { persist() }
                historyTampered = stored.tampered
            }
            historyStatus = historyTampered > 0 ? "本地历史被其他程序改动过：有记录被改写、删除或塞入，请留意" : "本地历史：最近 7 天，最多 10000 条"
            if historyTampered > 0 { self.historyTampered = true }
        } catch AuditHistoryStore.Failure.tooLarge {
            historyStatus = "本地历史超过大小限制，未加载"
        } catch { historyStatus = "本地历史加载失败：" + error.localizedDescription }
        // The first run with novelty tracking takes everything already recorded as known. What the network page has
        // seen counts at every launch: it named destinations behind proxies before these records did.
        let remembered = (defaults.dictionary(forKey: Self.knownHostsKey) as? [String: [String]])?.mapValues(Set.init)
        knownAIHosts = remembered ?? AuditCorrelation.knownHosts(network)
        for (tool, hosts) in (defaults.dictionary(forKey: Self.networkKnownHostsKey) as? [String: [String]]) ?? [:] {
            knownAIHosts[tool, default: []].formUnion(hosts)
        }
        if knownAIHosts != remembered { saveKnownHosts() }
        let retention = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            let retained = AuditRetention.trim(self.events, limit: Self.eventLimit), retainedNetwork = Self.retainedNetwork(self.network)
            guard retained.count != self.events.count || retainedNetwork.count != self.network.count else { return }
            self.events = retained; self.network = retainedNetwork
            self.correlated = AuditCorrelation.correlatedIDs(files: retained, network: retainedNetwork)
            self.escalations = AuditCorrelation.escalations(files: retained, network: retainedNetwork)
            self.summarize(); self.persist()
        }
        retentionTimer = retention; RunLoop.main.add(retention, forMode: .common)
    }
    private static func retainedNetwork(_ records: [NetworkAuditRecord]) -> [NetworkAuditRecord] {
        AuditRetention.trim(network: records, limit: networkLimit)
    }
    private func summarize() {
        var next = Summary()
        var executables = Set<String>()
        for record in events {
            if record.isAI && record.sensitiveReason != nil { next.aiSensitive += 1 }
            if record.threatOutcome == .blocked { next.blocked += 1 }
            if record.decision == "timeout-allowed" && !reviewed.contains(record.id) { next.unreviewedTimeouts += 1 }
            executables.insert(record.executable)
        }
        next.executables = executables.sorted()
        if next != summary { summary = next }
        incidents = AuditThreatDigest.incidents(events, escalations: escalations)
    }
    private func saveKnownHosts() {
        defaults.set(knownAIHosts.mapValues { Array($0.prefix(Self.knownHostsLimit)) }, forKey: Self.knownHostsKey)
    }
    func clearHistory() { clearedAt = Date(); events = []; network = []; pendingFiles = []; pendingNetwork = []; correlated = []; escalations = [:]; gaps = []; reviewed = []; filtered = 0; pendingFiltered = 0; summarize(); persist() }
    func markReviewed(_ record: FileAuditRecord) { reviewed.insert(record.id); summarize(); persist() }
    func markTimeoutsReviewed() {
        reviewed.formUnion(events.lazy.filter { $0.decision == "timeout-allowed" }.map(\.id))
        summarize(); persist()
    }
    /// Bursts of extension events are written at most every few seconds instead of once per fetch.
    private func schedulePersist() {
        guard !persistScheduled else { return }
        persistScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.persistScheduled = false; self?.persist() }
    }
    private func persist() {
        let kept = reviewed.intersection(Set(events.map(\.id)))
        if kept.count != reviewed.count { reviewed = kept }
        let snapshot = AuditHistoryStore.Snapshot(events: events, network: network, gaps: gaps, reviewed: reviewed, clearedAt: clearedAt)
        historyQueue.async { [weak self, history] in
            let status: String
            do {
                try history.save(snapshot)
                status = "本地历史：最近 7 天，最多 10000 条"
            } catch { status = "本地历史保存失败：" + error.localizedDescription }
            DispatchQueue.main.async { if let self, self.historyStatus != status { self.historyStatus = status } }
        }
    }

    // MARK: Protection policy

    private static var home: String { FilesystemPath.canonical(URL(fileURLWithPath: NSHomeDirectory())).path }
    private static var appBundle: String { FilesystemPath.canonical(Bundle.main.bundleURL).path }
    func updateProtection(_ settings: AuditProtectionSettings) {
        do { _ = try settings.policy(home: Self.home, appBundle: Self.appBundle).validated() } catch { protectionStatus = error.localizedDescription; return }
        guard Self.weakens(settings, from: protection) else { applyProtection(settings); return }
        confirmOwner("降低 AI 防护") { [weak self] confirmed in
            guard let self else { return }
            if confirmed { self.applyProtection(settings) } else { self.protectionStatus = "没有确认身份，防护设置未更改" }
        }
    }
    /// A milder mode, a category turned off or a new exception. Asking is milder than blocking: an unanswered prompt is allowed.
    static func weakens(_ next: AuditProtectionSettings, from current: AuditProtectionSettings) -> Bool {
        let strength: [AuditProtectionMode: Int] = [.enforce: 3, .ask: 2, .observe: 1, .off: 0]
        return strength[next.mode, default: 0] < strength[current.mode, default: 0] || !Set(current.categories).isSubset(of: next.categories)
            || !Set(next.exceptions).isSubset(of: current.exceptions) || (current.timeoutBlocks && !next.timeoutBlocks)
    }
    private func applyProtection(_ settings: AuditProtectionSettings) {
        protection = settings
        store(try? JSONEncoder().encode(settings), forKey: Self.protectionKey)
        if active { sendProtection() }
        else { protectionStatus = settings.mode == .off ? "敏感目录保护未启用" : "保护策略已保存；开始文件审计后生效" }
    }
    private func store(_ data: Data?, forKey key: String) {
        guard let data else { return }
        defaults.set(data, forKey: key)
        if let sealKey { defaults.set(Data(HMAC<SHA256>.authenticationCode(for: data, using: sealKey)), forKey: key + ".seal") }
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

    /// Allows this request now, like 放行; the standing rule for later requests from the same AI tool under the same
    /// rule is kept only once the owner confirms, so a program clicking the button gets one request through, not all.
    /// Queued requests that the new rule covers are answered too. `until` limits the rule to a while.
    func alwaysAllow(_ prompt: AuditPrompt, until: Date? = nil) {
        answer(prompt, allow: true, remember: true)
        addAlwaysAllow(AuditAllowRule(tool: prompt.application, rule: prompt.rule, title: prompt.threat.title, until: until)) { [weak self] in
            guard let self else { return }
            for queued in self.prompts where self.allowsAlways(queued) { self.answer(queued, allow: true, remember: true) }
        }
    }

    func removeAlwaysAllow(_ rule: AuditAllowRule) {
        alwaysAllowed.removeAll { $0 == rule }
        saveAlwaysAllowed()
    }

    private func allowsAlways(_ prompt: AuditPrompt) -> Bool {
        !prompt.tainted && allowsAlways(tool: prompt.application, rule: prompt.rule)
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
        alwaysAllowed.contains { $0.tool == tool && $0.rule == rule && $0.holds() }
    }

    func addAlwaysAllow(_ rule: AuditAllowRule, then added: @escaping () -> Void = {}) {
        // A rule that already holds at least as long covers this one.
        if let current = alwaysAllowed.first(where: { $0.id == rule.id && $0.holds() }),
           current.until == nil || rule.until.map({ $0 <= current.until! }) == true { added(); return }
        confirmOwner(rule.until == nil ? "总是允许这类 AI 操作" : "一小时内放行这类 AI 操作") { [weak self] confirmed in
            guard let self, confirmed else { return }
            self.alwaysAllowed.removeAll { $0.id == rule.id }
            self.alwaysAllowed.append(rule); self.saveAlwaysAllowed()
            added()
        }
    }

    private func saveAlwaysAllowed() { store(try? JSONEncoder().encode(alwaysAllowed), forKey: Self.alwaysAllowKey) }

    // MARK: Connection

    private var connection: NSXPCConnection?
    private var timer: Timer?
    private var retentionTimer: Timer?
    private var cursor = "0"
    private var generation = UUID()
    private var fetching = false
    private var pendingFiltered: UInt64 = 0
    /// Deliveries held until the next `flush()`.
    private var pendingFiles: [FileAuditRecord] = []
    private var pendingNetwork: [NetworkAuditRecord] = []
    private var pendingGapsChanged = false
    private var flushScheduled = false
    private static let publishInterval: TimeInterval = 3
    private var auditStartedAt = Date()
    /// The root the app wants audited. The page has no start button: the audit must survive the extension
    /// restarting (update, crash, reboot of sysextd) on its own, so failures keep reconnecting.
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
        // Held deliveries belong to the previous session and are notified against its start time.
        flush()
        auditStartedAt = Date()
        disconnect(); cursor = "0"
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
    private func disconnect() {
        generation = UUID(); timer?.invalidate(); timer = nil; active = false; busy = false; fetching = false
        connection?.invalidationHandler = nil; connection?.interruptionHandler = nil; connection?.invalidate(); connection = nil
        // The extension answers pending prompts itself once this session is gone.
        if !prompts.isEmpty { prompts = [] }
        protectionStatus = protection.mode == .off ? "敏感目录保护未启用" : "文件审计未连接；保护未生效"
    }
    private func fetch() {
        guard active, !fetching, let connection else { return }
        NetworkProxyService.shared.refresh()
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
        if payload["reset"] as? Bool == true { gaps.append("扩展交付窗口已重置"); changed = true }
        if let gap = payload["deliveryGap"] as? String, gap != "0" { gaps.append("交付遗漏 \(gap) 条"); changed = true }
        if let value = payload["filtered"] as? String, let count = UInt64(value) { pendingFiltered &+= count }
        let expired = prompts.filter { $0.respondBy < Date().addingTimeInterval(-5) }.map(\.id)
        if !expired.isEmpty { prompts.removeAll { expired.contains($0.id) } }
        guard !events.isEmpty || changed else { return }
        let accepted: (Date) -> Bool = { [clearedAt] date in clearedAt.map { date > $0 } ?? true }
        var connections: [NetworkAuditRecord] = []
        for event in events {
            let kind = event["kind"] as? String ?? "未知事件"
            switch kind {
            case "kernel-events-dropped":
                gaps.append("系统事件存在序列缺口"); changed = true
            case "network":
                if let record = NetworkAuditRecord(event), accepted(record.date) { connections.append(record) }
            case "auth-prompt":
                if let prompt = AuditPrompt(event), prompt.respondBy > Date(), !prompts.contains(where: { $0.id == prompt.id }) {
                    if allowsAlways(prompt) { answer(prompt, allow: true, remember: true) } else { prompts.append(prompt) }
                }
            case "auth-prompt-closed":
                if let id = event["promptID"] as? String, prompts.contains(where: { $0.id == id }) { prompts.removeAll { $0.id == id } }
            default:
                if let record = FileAuditRecord(event), accepted(record.date) { pendingFiles.append(record) }
            }
        }
        if gaps.count > 20 { gaps = Array(gaps.suffix(20)) }
        if changed { pendingGapsChanged = true }
        scheduleFlush()
        // Connections are held until a proxy has said where they really go: whether an address is new is decided once,
        // when the record is published, and records are stored as they were then.
        guard !connections.isEmpty else { return }
        NetworkProxyService.shared.resolve(connections) { [weak self] resolved in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingNetwork += resolved.filter { record in self.clearedAt.map { record.date > $0 } ?? true }
                self.scheduleFlush()
            }
        }
    }
    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.publishInterval) { [weak self] in self?.flushScheduled = false; self?.flush() }
    }
    /// Publishes held deliveries together: every published change re-renders each page that shows the audit.
    private func flush() {
        guard !pendingFiles.isEmpty || !pendingNetwork.isEmpty || pendingGapsChanged else { return }
        var knownFiles = Set(events.map(\.id)), knownNetwork = Set(network.map(\.id))
        let newFiles = pendingFiles.filter { knownFiles.insert($0.id).inserted }
        var newNetwork = pendingNetwork.filter { knownNetwork.insert($0.id).inserted }
        let gapsChanged = pendingGapsChanged
        pendingFiles = []; pendingNetwork = []; pendingGapsChanged = false
        if pendingFiltered > 0 { filtered &+= pendingFiltered; pendingFiltered = 0 }
        SecurityTimeline.shared.ingest(newFiles)
        if !newFiles.isEmpty { events = AuditRetention.trim(newFiles.reversed() + events, limit: Self.eventLimit) }
        if !newNetwork.isEmpty {
            // Arrival order, so the first connection to an address is the one marked; the memory outlives the records.
            let remembered = knownAIHosts
            AuditCorrelation.markNovel(&newNetwork, known: &knownAIHosts)
            if knownAIHosts != remembered { saveKnownHosts() }
            network = Self.retainedNetwork(newNetwork.reversed() + network)
        }
        if !newFiles.isEmpty || !newNetwork.isEmpty {
            let before = escalations
            correlated = AuditCorrelation.correlatedIDs(files: events, network: network)
            escalations = AuditCorrelation.escalations(files: events, network: network)
            summarize()
            // The upload or connection can arrive after the read it follows, so the pattern is reported when it completes.
            let completed = events.compactMap { record -> (FileAuditRecord, AuditEscalation)? in
                guard before[record.id] == nil, let escalation = escalations[record.id], record.date >= auditStartedAt else { return nil }
                return (record, escalation)
            }
            if !completed.isEmpty { NotificationManager.shared.reportCredentialEscalations(completed) }
        }
        // After the incidents are published, so a notification opens a record the page already has.
        if !newFiles.isEmpty { NotificationManager.shared.reportAudit(newFiles.filter { $0.date >= auditStartedAt }) }
        if !newFiles.isEmpty || !newNetwork.isEmpty || gapsChanged { schedulePersist() }
    }
    deinit { timer?.invalidate(); retentionTimer?.invalidate(); connection?.invalidate() }
}
