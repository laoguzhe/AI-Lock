import Foundation
import Darwin

struct AuditProcessKey: Hashable {
    let pid: Int32
    let version: UInt32
}

struct AuditProcessFacts {
    let key: AuditProcessKey
    let parent: AuditProcessKey?
    let responsible: AuditProcessKey?
    let executable: String
    let signingID: String
    /// Microseconds since 1970. With the PID it identifies one process instance, and survives exec.
    let start: Int64
    var script: String? = nil
}

struct AuditAIRoot: Equatable {
    let pid: Int32
    let start: Int64
    let executable: String
    let evidence: String
    var id: String { "\(pid)@\(start)" }
}

struct AuditProcessNode: Equatable {
    let executable: String
    let signingID: String
    let start: Int64
    let root: AuditAIRoot?
    /// self | descendant | responsible | baseline | none
    let kind: String
    let lineage: [String]
}

struct AuditBaselineProcess {
    let pid: Int32
    let ppid: Int32
    let executable: String
    let script: String?
    let start: Int64
}

/// Attribution follows tracked fork/exec edges, the kernel's responsible process, and a one-time
/// startup snapshot for processes that predate the client. A bare PID is never trusted on its own.
final class AuditProcessTree {
    private let lock = NSLock()
    private let capacity: Int
    private var nodes: [AuditProcessKey: AuditProcessNode] = [:]
    private var baseline: [Int32: AuditProcessNode] = [:]
    private var startedAt: Int64 = 0
    init(capacity: Int = 16384) { self.capacity = capacity }

    var auditStart: Int64 { lock.lock(); defer { lock.unlock() }; return startedAt }

    func reset(baseline processes: [AuditBaselineProcess], startedAt: Int64) {
        let computed = Self.classifyBaseline(processes)
        lock.lock(); nodes = [:]; baseline = computed; self.startedAt = startedAt; lock.unlock()
    }

    func resolve(_ facts: AuditProcessFacts) -> AuditProcessNode {
        lock.lock(); defer { lock.unlock() }
        return resolveLocked(facts)
    }

    func fork(parent: AuditProcessFacts, child: AuditProcessFacts) {
        lock.lock(); defer { lock.unlock() }
        let parentNode = resolveLocked(parent)
        store(classify(child, parent: parentNode), for: child.key)
    }

    /// exec keeps the PID and start time but issues a new pidversion.
    func exec(from old: AuditProcessFacts, to new: AuditProcessFacts) {
        lock.lock(); defer { lock.unlock() }
        let previous = resolveLocked(old)
        nodes.removeValue(forKey: old.key)
        let name = Self.name(new.executable)
        let evidence = AuditAIRules.evidence(executable: new.executable, signingID: new.signingID, script: new.script)
        if let root = previous.root {
            let kind = evidence != nil ? "self" : (previous.kind == "self" ? "descendant" : previous.kind)
            store(Self.node(new, root: root, kind: kind, lineage: Self.capped(Array(previous.lineage.dropLast()) + [name])), for: new.key)
        } else {
            store(classify(new, parent: new.parent.flatMap { nodes[$0] }), for: new.key)
        }
    }

    func exit(_ facts: AuditProcessFacts) {
        lock.lock(); defer { lock.unlock() }
        nodes.removeValue(forKey: facts.key)
        if baseline[facts.key.pid]?.start == facts.start { baseline.removeValue(forKey: facts.key.pid) }
    }

    func attributedProcesses() -> [(pid: Int32, node: AuditProcessNode)] {
        lock.lock(); defer { lock.unlock() }
        let tracked = Set(nodes.keys.map(\.pid))
        return nodes.compactMap { $0.value.root == nil ? nil : ($0.key.pid, $0.value) }
            + baseline.compactMap { $0.value.root == nil || tracked.contains($0.key) ? nil : ($0.key, $0.value) }
    }

    private func resolveLocked(_ facts: AuditProcessFacts) -> AuditProcessNode {
        if let node = nodes[facts.key] { return node }
        let node = classify(facts, parent: facts.parent.flatMap { nodes[$0] })
        store(node, for: facts.key)
        return node
    }

    private func classify(_ facts: AuditProcessFacts, parent: AuditProcessNode?) -> AuditProcessNode {
        let name = Self.name(facts.executable)
        let evidence = AuditAIRules.evidence(executable: facts.executable, signingID: facts.signingID, script: facts.script)
        // Helpers of an AI app stay under the topmost AI root so file and network events share one key.
        if let parent, let root = parent.root {
            let kind = evidence != nil ? "self" : (parent.kind == "self" ? "descendant" : parent.kind)
            return Self.node(facts, root: root, kind: kind, lineage: Self.capped(parent.lineage + [name]))
        }
        if facts.start > 0, facts.start < startedAt, let known = baseline[facts.key.pid], known.start == facts.start, known.root != nil {
            return Self.node(facts, root: known.root, kind: known.kind, lineage: known.lineage)
        }
        if let evidence {
            return Self.node(facts, root: AuditAIRoot(pid: facts.key.pid, start: facts.start, executable: facts.executable, evidence: evidence), kind: "self", lineage: [name])
        }
        if let responsible = facts.responsible, let owner = nodes[responsible], let root = owner.root {
            return Self.node(facts, root: root, kind: "responsible", lineage: [Self.name(root.executable), name])
        }
        return Self.node(facts, root: nil, kind: "none", lineage: [name])
    }

    private func store(_ node: AuditProcessNode, for key: AuditProcessKey) {
        // Missed EXIT events must not grow the table without bound; AI nodes are kept longest.
        if nodes[key] == nil, nodes.count >= capacity {
            nodes = nodes.filter { $0.value.root != nil }
            if nodes.count >= capacity { nodes.removeAll() }
        }
        nodes[key] = node
    }

    private static func node(_ facts: AuditProcessFacts, root: AuditAIRoot?, kind: String, lineage: [String]) -> AuditProcessNode {
        AuditProcessNode(executable: facts.executable, signingID: facts.signingID, start: facts.start, root: root, kind: kind, lineage: lineage)
    }

    static func name(_ executable: String) -> String { URL(fileURLWithPath: executable).lastPathComponent }

    static func capped(_ lineage: [String]) -> [String] {
        lineage.count > 8 ? [lineage[0], "…"] + lineage.suffix(6) : lineage
    }

    static func classifyBaseline(_ processes: [AuditBaselineProcess]) -> [Int32: AuditProcessNode] {
        let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [Int32: AuditProcessNode] = [:]
        func visit(_ pid: Int32, depth: Int) -> AuditProcessNode? {
            if let done = result[pid] { return done }
            guard let process = byPID[pid] else { return nil }
            let parent = depth < 64 && process.ppid > 1 && process.ppid != pid ? visit(process.ppid, depth: depth + 1) : nil
            let evidence = AuditAIRules.evidence(executable: process.executable, signingID: "", script: process.script)
            let label = Self.name(process.executable)
            let node: AuditProcessNode
            if let parent, let root = parent.root {
                node = AuditProcessNode(executable: process.executable, signingID: "", start: process.start, root: root,
                                        kind: evidence != nil ? "self" : "baseline", lineage: Self.capped(parent.lineage + [label]))
            } else if let evidence {
                node = AuditProcessNode(executable: process.executable, signingID: "", start: process.start,
                                        root: AuditAIRoot(pid: process.pid, start: process.start, executable: process.executable, evidence: evidence),
                                        kind: "self", lineage: [label])
            } else {
                node = AuditProcessNode(executable: process.executable, signingID: "", start: process.start, root: nil, kind: "none", lineage: [label])
            }
            result[pid] = node
            return node
        }
        for process in processes { _ = visit(process.pid, depth: 0) }
        return result
    }
}

struct AuditSocket: Hashable {
    let protocolName: String
    let local: String
    let remote: String
    let state: String
    var id: String { protocolName + "|" + local + "|" + remote }
}

/// libproc snapshots. Unprivileged callers only see their own user's processes; the extension runs as root.
enum AuditSystemProbe {
    static func now() -> Int64 {
        var time = timeval()
        gettimeofday(&time, nil)
        return Int64(time.tv_sec) * 1_000_000 + Int64(time.tv_usec)
    }

    static func bsdInfo(pid: Int32) -> (start: Int64, ppid: Int32)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return (Int64(info.pbi_start_tvsec) * 1_000_000 + Int64(info.pbi_start_tvusec), Int32(bitPattern: info.pbi_ppid))
    }

    static func executable(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func arguments(pid: Int32, limit: Int = 8) -> [String]? {
        var argmax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&mib, 2, &argmax, &size, nil, 0) == 0, argmax > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(argmax))
        size = buffer.count
        mib = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var index = 4
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var result: [String] = []
        while result.count < min(argc, limit), index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            result.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return result
    }

    static func firstOperand(_ arguments: [String]) -> String? { arguments.dropFirst().first { !$0.hasPrefix("-") } }

    static func baseline() -> [AuditBaselineProcess] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        return pids.prefix(Int(count)).compactMap { pid in
            guard pid > 0, let info = bsdInfo(pid: pid), let executable = executable(pid: pid) else { return nil }
            let script = AuditAIRules.isInterpreter(executable) ? arguments(pid: pid).flatMap(firstOperand) : nil
            return AuditBaselineProcess(pid: pid, ppid: info.ppid, executable: executable, script: script, start: info.start)
        }
    }

    /// Returns nil when the PID no longer belongs to the process instance identified by `start`.
    static func sockets(pid: Int32, start: Int64) -> [AuditSocket]? {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
        guard used > 0 else { return nil }
        var result: [AuditSocket] = []
        for descriptor in descriptors.prefix(Int(used) / stride) where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let infoSize = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize else { continue }
            let socket = info.psi
            guard socket.soi_family == AF_INET || socket.soi_family == AF_INET6 else { continue }
            if socket.soi_kind == SOCKINFO_TCP {
                let tcp = socket.soi_proto.pri_tcp
                guard let state = tcpStates[tcp.tcpsi_state], let entry = entry("TCP", tcp.tcpsi_ini, state: state) else { continue }
                result.append(entry)
            } else if socket.soi_kind == SOCKINFO_IN, socket.soi_protocol == IPPROTO_UDP,
                      let entry = entry("UDP", socket.soi_proto.pri_in, state: "CONNECTED") {
                result.append(entry)
            }
        }
        guard bsdInfo(pid: pid)?.start == start else { return nil }
        return result
    }

    static func selfAuditToken() -> audit_token_t? {
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        return result == KERN_SUCCESS ? token : nil
    }

    /// Listening, closed and TIME_WAIT sockets carry no new outbound activity.
    private static let tcpStates: [Int32: String] = [2: "SYN_SENT", 3: "SYN_RECEIVED", 4: "ESTABLISHED", 5: "CLOSE_WAIT",
                                                     6: "FIN_WAIT_1", 7: "CLOSING", 8: "LAST_ACK", 9: "FIN_WAIT_2"]

    private static func entry(_ protocolName: String, _ info: in_sockinfo, state: String) -> AuditSocket? {
        guard let remote = endpoint(info, remote: true), let local = endpoint(info, remote: false) else { return nil }
        return AuditSocket(protocolName: protocolName, local: local, remote: remote, state: state)
    }

    private static func endpoint(_ info: in_sockinfo, remote: Bool) -> String? {
        let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: remote ? info.insi_fport : info.insi_lport))
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let host: String
        if Int32(info.insi_vflag) & INI_IPV4 != 0 {
            var address = remote ? info.insi_faddr.ina_46.i46a_addr4 : info.insi_laddr.ina_46.i46a_addr4
            if remote && address.s_addr == 0 { return nil }
            inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count))
            host = String(cString: buffer)
        } else {
            var address = remote ? info.insi_faddr.ina_6 : info.insi_laddr.ina_6
            if remote && withUnsafeBytes(of: address, { $0.allSatisfy { $0 == 0 } }) { return nil }
            inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count))
            host = "[" + String(cString: buffer) + "]"
        }
        if remote && port == 0 { return nil }
        return host + ":" + String(port)
    }
}
