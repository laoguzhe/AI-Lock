import Foundation

/// One socket's traffic since the previous frame.
struct NetTopFlow: Equatable {
    let protocolName: String
    let local: String
    let remote: String
    /// "lo0", "en0", "utun4"…; empty for sockets not bound to an interface.
    let interface: String
    var bytesIn: UInt64
    var bytesOut: UInt64

    /// The proxy's outbound socket accounts for the network leg of these transfers.
    var isLocalHop: Bool {
        interface == "lo0" || remote.hasPrefix("127.") || remote.hasPrefix("[::1]:") ||
            remote.hasPrefix("[::ffff:127.") || remote.hasPrefix("198.18.") || remote.hasPrefix("198.19.")
    }
}

/// Parses nettop's CSV log: a header line per frame, then one row per process followed by a row per socket.
/// Bytes between two programs on this Mac are kept apart from bytes that went onto the network, because a
/// program handing 20 MB to another local program is not uploading anything.
struct NetTopParser {
    struct Sample: Equatable {
        /// Network bytes: everything except what `isLocal` set aside.
        var bytesIn: UInt64
        var bytesOut: UInt64
        var localBytes: UInt64 = 0
        /// Network flows with bytes in this sample, for naming where an upload went.
        var flows: [NetTopFlow] = []
    }
    typealias Rate = (down: Double, up: Double)
    /// Whether a socket's bytes stay on this Mac; the proxy table lives outside the parser.
    var isLocal: (NetTopFlow) -> Bool = { $0.interface == "lo0" }
    private struct Counters { var bytesIn: UInt64; var bytesOut: UInt64 }
    private struct Frame { var total: Counters?; var sockets: [String: Counters] = [:] }
    private var pending = ""
    private var lastFrame: [pid_t: Frame] = [:]
    private var lastTime: TimeInterval?
    private var currentFrame: [pid_t: Frame] = [:]
    private var currentTime: TimeInterval?
    private var currentPID: pid_t?
    private(set) var rates: [pid_t: Rate] = [:]
    private(set) var networkRate: Rate?
    /// Bytes per process summed over every complete frame since the last `takeBytes()`.
    private var accumulated: [pid_t: Sample] = [:]

    init(isLocal: @escaping (NetTopFlow) -> Bool = { $0.interface == "lo0" }) { self.isLocal = isLocal }

    mutating func takeBytes() -> [pid_t: Sample] {
        defer { accumulated = [:] }
        return accumulated
    }

    mutating func ingest(_ text: String, timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        pending += text
        // A malformed stream without line endings must not grow indefinitely.
        if pending.utf8.count > 4_194_304 { self = NetTopParser(isLocal: isLocal); return }
        while let index = pending.firstIndex(of: "\n") {
            let line = String(pending[..<index])
            pending = String(pending[pending.index(after: index)...])
            if line.hasPrefix("time,") {
                finishSample()
                currentFrame = [:]; currentTime = nil; currentPID = nil
                continue
            }
            // time,name,interface,state,bytes_in,bytes_out, — a name may itself contain commas.
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 7 else { continue }
            let name = fields[1..<(fields.count - 5)].joined(separator: ",")
            let interface = String(fields[fields.count - 5])
            let bytesIn = UInt64(fields[fields.count - 3]), bytesOut = UInt64(fields[fields.count - 2])
            if currentTime == nil {
                // Pipe reads may contain several frames; receive time is not the sample time.
                currentTime = Self.sampleTime(String(fields[0])) ?? timestamp
            }
            if let socket = Self.socket(name) {
                guard let pid = currentPID, let bytesIn, let bytesOut else { continue }
                // Several unbound sockets of one process can print the same name; their counters are added up, so the
                // order they are listed in never looks like traffic.
                let listed = currentFrame[pid]?.sockets[socket.key] ?? Counters(bytesIn: 0, bytesOut: 0)
                currentFrame[pid, default: Frame()].sockets[socket.key] = Counters(bytesIn: listed.bytesIn &+ bytesIn, bytesOut: listed.bytesOut &+ bytesOut)
                sockets[socket.key] = (socket, interface)
            } else if let dot = name.lastIndex(of: "."), let pid = pid_t(name[name.index(after: dot)...]) {
                currentPID = pid
                guard let bytesIn, let bytesOut else { continue }
                currentFrame[pid, default: Frame()].total = Counters(bytesIn: bytesIn, bytesOut: bytesOut)
            }
        }
    }
    /// Socket rows seen in the current frame, so a flow can be rebuilt from its key.
    private var sockets: [String: (socket: (key: String, protocolName: String, local: String, remote: String), interface: String)] = [:]

    private static func sampleTime(_ token: String) -> TimeInterval? {
        let parts = token.split(separator: ":")
        guard parts.count == 3, let hour = Double(parts[0]), let minute = Double(parts[1]),
              let second = Double(parts[2]), (0..<24).contains(hour), (0..<60).contains(minute), (0..<60).contains(second) else { return nil }
        return hour * 3600 + minute * 60 + second
    }

    /// "tcp4 127.0.0.1:62480<->127.0.0.1:7890" or "tcp6 ::1.8021<->*.*"; IPv6 rows separate the port with a dot.
    static func socket(_ name: String) -> (key: String, protocolName: String, local: String, remote: String)? {
        guard name.count > 5, let space = name.firstIndex(of: " "), let arrow = name.range(of: "<->") else { return nil }
        let family = name[..<space]
        guard family == "tcp4" || family == "tcp6" || family == "udp4" || family == "udp6" else { return nil }
        let v6 = family.hasSuffix("6")
        let local = endpoint(String(name[name.index(after: space)..<arrow.lowerBound]), v6: v6)
        let remote = endpoint(String(name[arrow.upperBound...]), v6: v6)
        return (name, family.hasPrefix("tcp") ? "TCP" : "UDP", local, remote)
    }

    /// Normalises to the socket table's spelling: `127.0.0.1:7890`, `[::1]:7890`, `*` for unbound.
    static func endpoint(_ raw: String, v6: Bool) -> String {
        guard let separator = raw.lastIndex(of: v6 ? "." : ":") else { return raw == "*" ? "*" : raw }
        let host = String(raw[..<separator]), port = String(raw[raw.index(after: separator)...])
        if host == "*" && port == "*" { return "*" }
        return (v6 && host != "*" ? "[" + host + "]" : host) + ":" + port
    }

    private mutating func finishSample() {
        defer { lastFrame = currentFrame; lastTime = currentTime; sockets = [:] }
        guard let currentTime, let lastTime, currentTime > lastTime else { rates = [:]; networkRate = nil; return }
        let interval = currentTime - lastTime
        var updated: [pid_t: Rate] = [:]
        var networkIn = 0.0, networkOut = 0.0
        for (pid, frame) in currentFrame {
            let previous = lastFrame[pid] ?? Frame()
            var sample = Sample(bytesIn: 0, bytesOut: 0)
            var counted = false
            for (key, counters) in frame.sockets {
                guard let entry = sockets[key] else { continue }
                counted = true
                // Socket counters run from when it opened, so a socket first seen now is counted from zero.
                let before = previous.sockets[key] ?? Counters(bytesIn: 0, bytesOut: 0)
                let bytesIn = counters.bytesIn >= before.bytesIn ? counters.bytesIn - before.bytesIn : 0
                let bytesOut = counters.bytesOut >= before.bytesOut ? counters.bytesOut - before.bytesOut : 0
                guard bytesIn > 0 || bytesOut > 0 else { continue }
                let flow = NetTopFlow(protocolName: entry.socket.protocolName, local: entry.socket.local, remote: entry.socket.remote,
                                      interface: entry.interface, bytesIn: bytesIn, bytesOut: bytesOut)
                if isLocal(flow) {
                    sample.localBytes &+= bytesIn &+ bytesOut
                } else {
                    sample.bytesIn &+= bytesIn; sample.bytesOut &+= bytesOut
                    sample.flows.append(flow)
                    if !flow.isLocalHop {
                        networkIn += Double(bytesIn)
                        networkOut += Double(bytesOut)
                    }
                }
            }
            // A process whose sockets are not listed falls back to its total, which needs a baseline.
            if !counted, let total = frame.total, let before = previous.total {
                sample.bytesIn = total.bytesIn >= before.bytesIn ? total.bytesIn - before.bytesIn : 0
                sample.bytesOut = total.bytesOut >= before.bytesOut ? total.bytesOut - before.bytesOut : 0
            }
            updated[pid] = (Double(sample.bytesIn) / interval, Double(sample.bytesOut) / interval)
            guard sample.bytesIn > 0 || sample.bytesOut > 0 || sample.localBytes > 0 else { continue }
            var merged = accumulated[pid] ?? Sample(bytesIn: 0, bytesOut: 0)
            merged.bytesIn &+= sample.bytesIn; merged.bytesOut &+= sample.bytesOut; merged.localBytes &+= sample.localBytes
            merged.flows += sample.flows
            accumulated[pid] = merged
        }
        rates = updated
        networkRate = (networkIn / interval, networkOut / interval)
    }
}

/// Access to mutable sampling state is serialized through `queue`.
final class ProcessNetworkMonitor: @unchecked Sendable {
    typealias Rate = NetTopParser.Rate
    private let queue = DispatchQueue(label: "com.laogu.ailock.process-network")
    private let interval: Int
    private var task: Process?
    /// Keeps nettop's standard input open: at end of file, which is what /dev/null reads as, nettop spins on more than a core.
    private var idleInput: Pipe?
    private var parser: NetTopParser
    private var wantsRunning = false
    private var generation = 0
    private var lastDataAt: TimeInterval?

    private let isLocal: (NetTopFlow) -> Bool

    init(interval: Int = 1, isLocal: @escaping (NetTopFlow) -> Bool = { $0.interface == "lo0" }) {
        self.interval = max(1, interval); self.isLocal = isLocal; parser = NetTopParser(isLocal: isLocal)
    }

    func start() {
        queue.sync {
            guard !wantsRunning else { return }
            wantsRunning = true
            generation += 1
            launch(generation)
        }
    }

    func stop() {
        queue.sync {
            wantsRunning = false; generation += 1
            let process = task
            task = nil; idleInput = nil; parser = NetTopParser(isLocal: isLocal); lastDataAt = nil
            (process?.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
            if process?.isRunning == true { process?.terminate() }
        }
    }

    func currentRates() -> [pid_t: Rate] {
        queue.sync {
            guard let lastDataAt, ProcessInfo.processInfo.systemUptime - lastDataAt < Double(interval) + 4 else { return [:] }
            return parser.rates
        }
    }

    func networkRate() -> Rate? {
        queue.sync {
            guard let lastDataAt, ProcessInfo.processInfo.systemUptime - lastDataAt < Double(interval) + 4 else { return nil }
            return parser.networkRate
        }
    }

    /// Bytes each process received and sent since the previous call.
    func drainBytes() -> [pid_t: NetTopParser.Sample] {
        queue.sync { parser.takeBytes() }
    }

    private func launch(_ request: Int) {
        guard wantsRunning, generation == request, task == nil else { return }
        parser = NetTopParser(isLocal: isLocal); lastDataAt = nil
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        // CSV with one row per socket; -n keeps nettop from resolving names.
        process.arguments = ["-x", "-n", "-L", "0", "-s", String(interval), "-J", "time,interface,state,bytes_in,bytes_out"]
        let input = Pipe(), pipe = Pipe()
        process.standardInput = input
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else {
                handle.readabilityHandler = nil
                return
            }
            self?.queue.async { [weak self] in
                guard let self, self.generation == request, self.wantsRunning else { return }
                self.lastDataAt = ProcessInfo.processInfo.systemUptime
                self.parser.ingest(text)
            }
        }
        process.terminationHandler = { [weak self, weak process] _ in
            self?.queue.async { [weak self, weak process] in
                guard let self, self.generation == request, self.task === process else { return }
                (process?.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
                self.task = nil; self.idleInput = nil; self.parser = NetTopParser(isLocal: self.isLocal); self.lastDataAt = nil
                self.retry(request)
            }
        }
        task = process; idleInput = input
        do { try process.run() }
        catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            task = nil; idleInput = nil
            retry(request)
        }
    }

    private func retry(_ request: Int) {
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.launch(request) }
    }

    deinit {
        (task?.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        if task?.isRunning == true { task?.terminate() }
    }
}
