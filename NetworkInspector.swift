import Darwin
import Foundation
import IOKit

struct NetworkConnection: Identifiable {
    let id: String
    let pid: Int32
    let process: String
    let protocolName: String
    let local: String
    let remote: String
    let state: String
    var processStartTime: Date? = nil
    /// Full path from the extension, or from proc_pidpath for lsof rows; AI attribution only comes from the extension.
    var executable: String? = nil
    var aiRootExecutable: String? = nil
    /// "self" for the AI tool's own processes, "descendant" and the like for programs it started.
    var attribution: String? = nil
    /// The proxy `remote` points at, when it is one; `remote` itself stays the proxy's address so ids stay stable.
    var via: String? = nil
    /// Where the proxy sends this socket's data, as `host:port`, when the proxy told us; the address when the host is unknown.
    var target: String? = nil
    /// The resolved `ip:port` behind `target`.
    var targetAddress: String? = nil

    /// Rows from the audit extension's root-level socket table, shaped like the lsof-derived ones.
    static func from(_ snapshot: AuditConnectionSnapshot) -> [NetworkConnection] {
        snapshot.connections.map { row in
            let name = row.executable.isEmpty ? "未归属" : FileAuditRecord.applicationName(for: row.executable)
            return NetworkConnection(id: "\(row.pid)|\(row.descriptor)|\(row.local)|\(row.remote)|\(row.protocolName)", pid: row.pid, process: name,
                                     protocolName: row.protocolName, local: row.local, remote: row.remote, state: row.state,
                                     processStartTime: Date(timeIntervalSince1970: Double(row.start) / 1_000_000),
                                     executable: row.executable.isEmpty ? nil : row.executable, aiRootExecutable: row.aiRootExecutable,
                                     attribution: row.aiRootExecutable == nil ? nil : row.attribution)
        }
    }
}

enum NetworkInspector {
    static func connections() throws -> [NetworkConnection] {
        let output = try CommandRunner.run("/usr/sbin/lsof", arguments: ["-nP", "-iTCP", "-iUDP", "-FpcfPnT"], allowEmptyExit: true)
        var entries = parse(output)
        var starts: [pid_t: Date] = [:]
        var paths: [pid_t: String] = [:]
        for pid in Set(entries.map(\.pid)) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
                starts[pid] = Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
            }
            // The path groups an app's helper processes with the app; lsof only knows the command name.
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 { paths[pid] = String(cString: buffer) }
        }
        for index in entries.indices {
            entries[index].processStartTime = starts[entries[index].pid]
            entries[index].executable = paths[entries[index].pid]
        }
        return entries
    }

    /// lsof prints bytes outside printable ASCII as `\xHH`; Chinese command names arrive as escaped UTF-8.
    static func unescaped(_ value: String) -> String {
        guard value.contains("\\x") else { return value }
        let source = Array(value.utf8)
        var bytes: [UInt8] = []
        var index = 0
        while index < source.count {
            if source[index] == UInt8(ascii: "\\"), index + 3 < source.count, source[index + 1] == UInt8(ascii: "x"),
               let byte = UInt8(String(decoding: source[(index + 2)...(index + 3)], as: UTF8.self), radix: 16) {
                bytes.append(byte); index += 4
            } else {
                bytes.append(source[index]); index += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func parse(_ output: String) -> [NetworkConnection] {
        var pid: Int32 = 0
        var process = "未归属"
        var local = ""
        var remote = ""
        var state = ""
        var descriptor = ""
        var protocolName = "TCP"
        var entries: [NetworkConnection] = []
        for line in output.components(separatedBy: .newlines) {
            guard let prefix = line.first else { continue }
            let value = String(line.dropFirst())
            switch prefix {
            case "p":
                if !local.isEmpty || !remote.isEmpty {
                    appendConnection(pid: pid, process: process, local: local, remote: remote, state: state, descriptor: descriptor, protocolName: protocolName, to: &entries)
                }
                pid = Int32(value) ?? 0
                process = "未归属"
                protocolName = "TCP"; descriptor = ""; local = ""; remote = ""; state = ""
            case "f":
                appendConnection(pid: pid, process: process, local: local, remote: remote, state: state, descriptor: descriptor, protocolName: protocolName, to: &entries)
                protocolName = "TCP"; descriptor = value; local = ""; remote = ""; state = ""
            case "c": process = unescaped(value)
            case "P": protocolName = value
            case "n":
                let endpoints = value.components(separatedBy: "->")
                if endpoints.count == 2 { local = endpoints[0]; remote = endpoints[1] }
                else { local = value; remote = "*" }
            case "T":
                if value.hasPrefix("ST=") { state = String(value.dropFirst(3)) }
            default: continue
            }
        }
        appendConnection(pid: pid, process: process, local: local, remote: remote, state: state, descriptor: descriptor, protocolName: protocolName, to: &entries)
        return entries
    }

    private static func appendConnection(pid: Int32, process: String, local: String, remote: String, state: String, descriptor: String, protocolName: String, to entries: inout [NetworkConnection]) {
        guard !local.isEmpty, protocolName == "TCP" || protocolName == "UDP" else { return }
        let id = "\(pid)|\(descriptor)|\(local)|\(remote)|\(protocolName)"
        entries.append(NetworkConnection(id: id, pid: pid, process: process, protocolName: protocolName,
                                         local: local, remote: remote, state: protocolName == "UDP" ? (remote == "*" ? "UNCONNECTED" : "CONNECTED") : state))
    }
}
