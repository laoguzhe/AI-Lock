import Foundation

/// ES sequence numbers are per client AND event type; observe before root filtering.
final class AuditSequenceTracker {
    private let lock = NSLock()
    private var previous: [UInt32: UInt64] = [:]
    func observe(type: UInt32, sequence: UInt64) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        defer { previous[type] = sequence }
        guard let last = previous[type], sequence > last else { return 0 }
        return sequence - last - 1
    }
}

/// Whole-machine mode keeps sensitive paths from any process plus AI-tree activity outside system locations.
enum AuditFocus {
    static let quietPrefixes = ["/System/", "/usr/", "/bin/", "/sbin/", "/dev/", "/private/var/db/", "/Library/Developer/", "/Applications/Xcode.app/"]
    /// `systemService` is an Apple platform binary started by launchd (secd, bluetoothd, mDNSResponder…). Those
    /// daemons maintain the keychains and similar stores continuously — secd alone writes keychain-2.db thousands
    /// of times a minute — so their sensitive-path access is routine unless an AI tree is responsible for them.
    /// Platform tools started by another process (cat, cp from a shell or from malware) are not services and stay.
    /// AI trees keep modifications (write, create, delete, move, truncate, copy, modified close) but not plain opens of
    /// ordinary files: an AI IDE's git, indexers and language servers open thousands of project files a minute, which
    /// is what a coding tool is for. Opens of sensitive paths are kept above, from any process.
    static func keeps(kind: String, path: String, modified: Bool?, sensitive: Bool, attributed: Bool, systemService: Bool = false) -> Bool {
        if sensitive { return attributed || !systemService }
        guard attributed, kind != "open", kind != "close" || modified == true else { return false }
        return !quietPrefixes.contains { path.hasPrefix($0) }
    }
}

/// Suppresses identical events inside a short window; filtered events are counted, never reported as loss.
final class AuditRepeatFilter {
    private let lock = NSLock()
    private let window: TimeInterval
    private let capacity: Int
    private var seen: [String: TimeInterval] = [:]
    init(window: TimeInterval = 10, capacity: Int = 8192) { self.window = window; self.capacity = capacity }
    func isRepeat(_ key: String, now: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let last = seen[key], now - last < window { return true }
        if seen.count >= capacity { seen.removeAll(keepingCapacity: true) }
        seen[key] = now
        return false
    }
}

/// Processes or AI trees marked for the rest of their life: an ssh that lost its owner right (see
/// AuditOwnerRule.revokes), keyed by PID and start time, which both survive exec; an AI tree that ran a file it had
/// just downloaded, keyed by its root. Shared by the ES clients, hence the lock.
final class AuditMarks {
    private let lock = NSLock()
    private let capacity: Int
    private var marked: Set<String> = []
    init(capacity: Int = 1024) { self.capacity = capacity }
    /// Forgetting everything when full reopens little: ssh reads the file named by -F right after it starts, and a
    /// tree that runs downloads keeps marking itself.
    func mark(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        if marked.count >= capacity { marked.removeAll(keepingCapacity: true) }
        marked.insert(key)
    }
    func contains(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return marked.contains(key)
    }
    static func process(pid: Int32, start: Int64) -> String { "\(pid)@\(start)" }
}

/// Files that a download tool wrote inside an AI tree, so that executing one can be reported as one chain:
/// downloaded → (made executable) → executed. Compiling and running one's own code is what coding agents do all
/// day and is deliberately not tracked; only files that arrived through a network copy tool are.
final class AuditDownloadTracker {
    static let tools: Set<String> = ["curl", "wget", "wget2", "aria2c", "scp", "sftp", "ftp", "tftp", "nc", "ncat", "socat"]
    struct Entry: Equatable {
        let root: String
        let tool: String
        let at: TimeInterval
        var madeExecutable = false
    }
    private let lock = NSLock()
    private let window: TimeInterval
    private let capacity: Int
    private var entries: [String: Entry] = [:]
    init(window: TimeInterval = 600, capacity: Int = 1024) { self.window = window; self.capacity = capacity }

    static func isTool(_ executable: String) -> Bool { tools.contains(URL(fileURLWithPath: executable).lastPathComponent.lowercased()) }

    /// `curl url > file` opens the file in the shell before exec, but the writes come from curl itself.
    func recordWrite(path: String, root: String, tool: String, now: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        if entries[path] == nil, entries.count >= capacity { entries = entries.filter { now - $0.value.at < window } }
        if entries[path] == nil, entries.count >= capacity { entries.removeAll() }
        let previous = entries[path]
        entries[path] = Entry(root: root, tool: URL(fileURLWithPath: tool).lastPathComponent, at: now, madeExecutable: previous?.root == root && previous?.madeExecutable == true)
    }
    /// A tracked file moved or copied by the same AI tree keeps its origin at the new path.
    func recordMove(from source: String, to destination: String, root: String, now: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[source], entry.root == root, now - entry.at < window else { return }
        entries[destination] = entry
    }
    /// Returns the entry when the file is a tracked download of this AI tree.
    @discardableResult
    func recordModeChange(path: String, root: String, executable: Bool, now: TimeInterval) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard var entry = entries[path], entry.root == root, now - entry.at < window else { return nil }
        if executable { entry.madeExecutable = true; entries[path] = entry }
        return entry
    }
    func match(paths: [String], root: String, now: TimeInterval) -> (path: String, entry: Entry)? {
        lock.lock(); defer { lock.unlock() }
        for path in paths {
            if let entry = entries[path], entry.root == root, now - entry.at < window { return (path, entry) }
        }
        return nil
    }
}

/// Only one drain task is scheduled; slow output never creates an unbounded task queue.
final class BoundedAuditWriter {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.laogu.ailock.audit-output", qos: .utility)
    private let capacity: Int
    private let write: (Data) throws -> Void
    private var pending: [Data] = []
    private var draining = false
    private var stopped = false
    private var dropped: UInt64 = 0
    private var failed = false
    var outputFailed: Bool { lock.lock(); defer { lock.unlock() }; return failed }

    init(capacity: Int = 500, write: @escaping (Data) throws -> Void) {
        self.capacity = max(1, capacity); self.write = write
    }
    func submit(_ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else { return }
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        if pending.count < capacity { pending.append(data) }
        else if dropped < UInt64.max { dropped += 1 }
        let schedule = !draining; draining = true
        lock.unlock()
        if schedule { queue.async { [weak self] in self?.drain() } }
    }
    private func drain() {
        while true {
            lock.lock()
            let data: Data
            if dropped > 0 {
                let count = dropped; dropped = 0
                data = (try? JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "kind": "output-events-dropped", "count": count])) ?? Data()
            } else if !pending.isEmpty { data = pending.removeFirst() }
            else { draining = false; lock.unlock(); return }
            lock.unlock()
            do { var line = data; line.append(10); try write(line) }
            catch {
                lock.lock(); stopped = true; failed = true; pending = []; dropped = 0; draining = false; lock.unlock()
                return
            }
        }
    }
    func flush() { queue.sync {} }
}
