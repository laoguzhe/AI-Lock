import Foundation
import Darwin

enum NetworkEndpoint {
    static func host(_ endpoint: String) -> String {
        guard let colon = endpoint.lastIndex(of: ":") else { return endpoint }
        return String(endpoint[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }
    static func scope(_ connection: NetworkConnection) -> String {
        if connection.state == "LISTEN" { return "监听" }
        if connection.remote == "*" { return "未连接" }
        let address = host(connection.remote).lowercased()
        if address == "::1" || address.hasPrefix("127.") { return "本机" }
        let parts = address.split(separator: ".").compactMap { Int($0) }
        if address.hasPrefix("ff") || parts.count == 4 && (224...239).contains(parts[0]) { return "多播" }
        if parts.count == 4 && (parts[0] == 10 || parts[0] == 192 && parts[1] == 168 || parts[0] == 172 && (16...31).contains(parts[1]) || parts[0] == 169 && parts[1] == 254) { return "局域网" }
        if address.hasPrefix("fe80:") || address.hasPrefix("fc") || address.hasPrefix("fd") { return "局域网" }
        return "外网"
    }
    static func service(_ connection: NetworkConnection) -> String {
        service(endpoint: connection.remote == "*" ? connection.local : connection.remote)
    }
    static func service(endpoint: String) -> String {
        guard let token = endpoint.split(separator: ":").last, let port = Int(token) else { return "—" }
        return [22: "SSH", 25: "SMTP", 53: "DNS", 80: "HTTP", 123: "NTP", 143: "IMAP", 443: "HTTPS / QUIC", 465: "SMTPS", 587: "SMTP", 993: "IMAPS", 3306: "MySQL", 5432: "PostgreSQL", 5353: "mDNS", 6379: "Redis", 8080: "HTTP 代理/开发", 8443: "HTTPS 开发"][port] ?? "端口 \(port)"
    }
    static func resolve(_ endpoint: String) -> String? {
        let address = host(endpoint)
        guard !address.isEmpty, address != "*" else { return nil }
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, nil, &hints, &result) == 0, let result else { return nil }
        defer { freeaddrinfo(result) }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(result.pointee.ai_addr, result.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NAMEREQD) == 0 else { return nil }
        return String(cString: buffer)
    }
}

/// One address a program talked to, or one port it listened on, merged across every socket that used it.
struct NetworkDestination: Codable, Identifiable, Equatable {
    let id: String
    let protocolName: String
    /// Remote `address:port`; the local endpoint for a listening socket.
    let endpoint: String
    let scope: String
    let service: String
    var firstSeen: Date
    var lastSeen: Date
    /// Distinct sockets observed; one long-lived connection counts once.
    var connections: Int
    /// The first time a program started by this AI tool reached the address; nil in records from before this was kept.
    var novel: Bool?
    /// Address without the port: what "a new place on the internet" means.
    var host: String {
        if endpoint.hasPrefix("["), let close = endpoint.firstIndex(of: "]") { return String(endpoint[endpoint.index(after: endpoint.startIndex)..<close]) }
        guard let colon = endpoint.lastIndex(of: ":"), endpoint.filter({ $0 == ":" }).count == 1 else { return endpoint }
        return String(endpoint[..<colon])
    }
}

/// A process that sent more than the threshold within the window. Bytes are per process, not per address.
struct NetworkUploadBurst: Codable, Identifiable, Equatable {
    let id: UUID
    let date: Date
    let bytes: Int64
    let seconds: Int
    /// Addresses the process was connected to at the time, external ones first.
    let destinations: [String]
    /// "仅记录", "等待你的选择", "你已拦截", "你已放行", "总是允许", "未回答，程序已结束".
    var outcome: String
}

/// Everything one program did on the network: one row on the page. Helpers inside an app bundle count as the app.
struct NetworkProgram: Codable, Identifiable {
    let id: String
    var name: String
    var executable: String?
    /// The AI tool that started it, or the AI tool itself (`aiSelf`).
    var aiTool: String?
    var aiSelf = false
    var firstSeen: Date
    var lastSeen: Date
    var uploaded: Int64 = 0
    var downloaded: Int64 = 0
    var destinations: [NetworkDestination] = []
    var bursts: [NetworkUploadBurst] = []
    var scopes: [String] { ["外网", "局域网", "本机", "多播", "监听"].filter { scope in destinations.contains { $0.scope == scope } } }
}

/// Merges socket snapshots and traffic counters into one record per program. Snapshots are polled, so a
/// connection that opens and closes between two samples is missed; traffic counters still include its bytes.
struct NetworkActivityLedger {
    static let retention: TimeInterval = 7 * 86400
    static let programLimit = 1000
    static let destinationLimit = 200
    static let burstLimit = 20
    private(set) var programs: [String: NetworkProgram] = [:]
    /// Program ids with at least one socket in the latest snapshot.
    private(set) var live = Set<String>()
    /// Live programs with a connection to a peer rather than only a listening port.
    private(set) var connected = Set<String>()
    private var sockets = Set<String>()
    /// Destinations added since the last `takeNovel`, as program id and destination id.
    private var fresh: [(String, String)] = []

    init(programs: [NetworkProgram] = []) {
        for program in programs { self.programs[program.id] = program }
    }

    static func id(executable: String?, process: String) -> String {
        guard let executable, executable.hasPrefix("/") else { return "name:" + process }
        if let range = executable.range(of: ".app/", options: .caseInsensitive) { return String(executable[..<range.lowerBound]) + ".app" }
        return executable
    }
    static func name(id: String) -> String {
        if id.hasPrefix("name:") { return String(id.dropFirst(5)) }
        let last = URL(fileURLWithPath: id).lastPathComponent
        return last.lowercased().hasSuffix(".app") ? String(last.dropLast(4)) : last
    }

    private mutating func program(_ id: String, executable: String?, at now: Date) -> NetworkProgram {
        var program = programs[id] ?? NetworkProgram(id: id, name: Self.name(id: id), executable: executable, firstSeen: now, lastSeen: now)
        if program.executable == nil { program.executable = executable }
        program.lastSeen = max(program.lastSeen, now)
        return program
    }

    /// Unconnected UDP sockets name no peer and are skipped.
    mutating func ingest(_ connections: [NetworkConnection], at now: Date) {
        var current = Set<String>(), liveNow = Set<String>(), connectedNow = Set<String>()
        for connection in connections {
            let scope = NetworkEndpoint.scope(connection)
            guard scope != "未连接" else { continue }
            let id = Self.id(executable: connection.executable, process: connection.process)
            let socket = connection.id + "|" + (connection.processStartTime.map { String($0.timeIntervalSince1970) } ?? "?")
            let isNew = !sockets.contains(socket)
            current.insert(socket); liveNow.insert(id)
            if scope != "监听" { connectedNow.insert(id) }
            var program = program(id, executable: connection.executable, at: now)
            if let root = connection.aiRootExecutable {
                program.aiTool = AuditAIRules.displayName(executable: root)
                program.aiSelf = connection.attribution == "self"
            }
            let endpoint = scope == "监听" ? connection.local : connection.remote
            let key = connection.protocolName + "|" + (scope == "监听" ? "listen|" : "") + endpoint
            if let index = program.destinations.firstIndex(where: { $0.id == key }) {
                program.destinations[index].lastSeen = now
                if isNew { program.destinations[index].connections += 1 }
            } else {
                program.destinations.append(NetworkDestination(id: key, protocolName: connection.protocolName, endpoint: endpoint, scope: scope,
                                                               service: NetworkEndpoint.service(endpoint: endpoint), firstSeen: now, lastSeen: now, connections: 1))
                if scope == "外网", program.aiTool != nil, !program.aiSelf { fresh.append((id, key)) }
            }
            programs[id] = program
        }
        sockets = current
        live = liveNow
        connected = connectedNow
    }

    /// Internet addresses that programs started by an AI tool (not the tool itself, which talks to its vendor)
    /// reached for the first time since the last call, per tool. `known` remembers addresses beyond the seven days
    /// of records; the new ones are marked on their program.
    mutating func takeNovel(known: inout [String: Set<String>]) -> [(tool: String, program: String, endpoint: String)] {
        defer { fresh = [] }
        var novel: [(tool: String, program: String, endpoint: String)] = []
        for (id, key) in fresh {
            guard var program = programs[id], let tool = program.aiTool, let index = program.destinations.firstIndex(where: { $0.id == key }),
                  known[tool, default: []].insert(program.destinations[index].host).inserted else { continue }
            program.destinations[index].novel = true
            programs[id] = program
            novel.append((tool, program.name, program.destinations[index].endpoint))
        }
        return novel
    }

    /// What AI-started programs reached so far, so records kept before novelty was tracked are not reported as new.
    func knownAIHosts() -> [String: Set<String>] {
        var known: [String: Set<String>] = [:]
        for program in programs.values where !program.aiSelf {
            guard let tool = program.aiTool else { continue }
            for destination in program.destinations where destination.scope == "外网" { known[tool, default: []].insert(destination.host) }
        }
        return known
    }

    mutating func addTraffic(id: String, executable: String?, received: UInt64, sent: UInt64, at now: Date) {
        guard received > 0 || sent > 0 else { return }
        var program = program(id, executable: executable, at: now)
        program.downloaded &+= Int64(clamping: received)
        program.uploaded &+= Int64(clamping: sent)
        programs[id] = program
    }

    mutating func record(_ burst: NetworkUploadBurst, id: String, executable: String?) {
        var program = program(id, executable: executable, at: burst.date)
        program.bursts = Array((program.bursts + [burst]).suffix(Self.burstLimit))
        programs[id] = program
    }

    mutating func update(burst: UUID, id: String, outcome: String) {
        guard let index = programs[id]?.bursts.firstIndex(where: { $0.id == burst }) else { return }
        programs[id]?.bursts[index].outcome = outcome
    }

    mutating func trim(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.retention)
        programs = programs.filter { $0.value.lastSeen >= cutoff || live.contains($0.key) }
        for (id, program) in programs where program.destinations.count > Self.destinationLimit {
            programs[id]?.destinations = Array(program.destinations.sorted { $0.lastSeen > $1.lastSeen }.prefix(Self.destinationLimit))
        }
        if programs.count > Self.programLimit {
            let kept = Set(programs.values.sorted { $0.lastSeen > $1.lastSeen }.prefix(Self.programLimit).map(\.id))
            programs = programs.filter { kept.contains($0.key) || live.contains($0.key) }
        }
    }

    mutating func clear() { programs = [:] }
}

/// Spreadsheet export: one line per address, with the program's totals repeated.
enum NetworkActivityExport {
    static func csv(_ programs: [NetworkProgram]) -> String {
        func field(_ value: String) -> String {
            // Avoid executing spreadsheet formulas when an application name is exported.
            let safe = ["=", "+", "-", "@", "\t", "\r"].contains(where: { value.hasPrefix($0) }) ? "'" + value : value
            return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let formatter = ISO8601DateFormatter()
        let header = ["程序", "程序位置", "AI 工具", "协议", "地址", "服务", "范围", "连接次数", "首次出现", "最近出现", "程序累计上传（字节）", "程序累计下载（字节）"]
        var rows = [header]
        for program in programs {
            for destination in program.destinations.sorted(by: { $0.lastSeen > $1.lastSeen }) {
                rows.append([program.name, program.executable ?? "", program.aiTool ?? "", destination.protocolName, destination.endpoint, destination.service,
                             destination.scope, String(destination.connections), formatter.string(from: destination.firstSeen),
                             formatter.string(from: destination.lastSeen), String(program.uploaded), String(program.downloaded)])
            }
        }
        return "\u{FEFF}" + rows.map { $0.map(field).joined(separator: ",") }.joined(separator: "\r\n")
    }
}
