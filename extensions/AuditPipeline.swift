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
