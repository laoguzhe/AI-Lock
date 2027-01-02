import Darwin
import Foundation
import SystemConfiguration

// ============================================================================
//  代理识别
//  程序经本机代理（Clash、Surge 一类）联网时，内核只看到它连了 127.0.0.1:7890，真实去向要问代理程序。
//  这里做三件事：认出哪些端口是代理；向代理的控制接口要连接表、把本机端口对回真实目标；
//  把本机程序之间的传输和真正发往网络的数据分开，前者不算上传。
// ============================================================================

/// One line of a proxy's connection table: which local socket it is relaying, and to where.
struct ProxyRelay: Equatable {
    /// "tcp" or "udp".
    let network: String
    let sourcePort: Int
    /// Domain the client asked for; empty when it connected by address.
    let host: String
    let destinationIP: String
    let destinationPort: Int
    /// `ip:port`, IPv6 in brackets; nil when the proxy leaves the lookup to its server and never learns the address.
    var address: String? {
        destinationIP.isEmpty || ProxyTable.isFakeIP(host: destinationIP) ? nil : ProxyTable.endpoint(host: destinationIP, port: destinationPort)
    }
    /// What people should see: the domain when there is one, else the address.
    var target: String? { host.isEmpty ? address : ProxyTable.endpoint(host: host, port: destinationPort) }
}

/// Where the bytes of one socket go, once proxies are accounted for.
enum FlowRoute: Equatable {
    /// Between two programs on this Mac: not an upload.
    case local
    /// Onto the network, through `via` when the socket points at a proxy; `target` is the real destination when known.
    case network(target: String?, via: String?)
}

/// Which addresses are proxies. Built from listening sockets, the system proxy settings and what the proxies say.
struct ProxyTable: Equatable {
    /// Loopback ports a proxy accepts clients on, with the proxy's name.
    var loopbackPorts: [Int: String] = [:]
    /// Confirmed forwarding ports, as opposed to every listener (including a proxy's control UI).
    var inboundPorts = Set<Int>()
    /// Proxies elsewhere on the network, keyed by `host:port`.
    var endpoints: [String: String] = [:]
    /// Name for connections to fake IP addresses (a TUN or fake-IP DNS proxy); nil when no proxy was found.
    var fakeIPProxy: String?

    var isEmpty: Bool { loopbackPorts.isEmpty && endpoints.isEmpty }

    /// Executable name fragments of the proxies people run on a Mac, with the name to show.
    static let knownProxies: [(fragment: String, name: String)] = [
        ("clash-verge", "Clash Verge"), ("clash verge", "Clash Verge"), ("verge-mihomo", "Clash Verge"), ("clashx", "ClashX"), ("clash", "Clash"), ("mihomo", "mihomo"),
        ("surge", "Surge"), ("sing-box", "sing-box"), ("v2ray", "v2ray"), ("xray", "Xray"), ("shadowsocks", "Shadowsocks"), ("ss-local", "Shadowsocks"),
        ("sslocal", "Shadowsocks"), ("trojan", "Trojan"), ("hysteria", "Hysteria"), ("naive", "NaiveProxy"), ("tun2socks", "tun2socks"),
        ("mitmproxy", "mitmproxy"), ("mitmdump", "mitmproxy"), ("mitmweb", "mitmproxy"), ("charles", "Charles"), ("proxyman", "Proxyman"),
        ("whistle", "whistle"), ("privoxy", "Privoxy"), ("tinyproxy", "tinyproxy"), ("squid", "Squid"), ("gost", "gost"), ("proxifier", "Proxifier")
    ]

    /// The proxy a program is, judged by its executable; nil for anything else.
    static func proxyName(executable: String) -> String? {
        let name = FileAuditRecord.applicationName(for: executable).lowercased()
        return knownProxies.first { name.contains($0.fragment) }?.name
    }

    static func isLoopback(host: String) -> Bool {
        let host = host.lowercased()
        return host == "::1" || host.hasPrefix("127.") || host.hasPrefix("::ffff:127.") || host == "localhost"
    }

    /// 198.18.0.0/15 is reserved for benchmarking and never routed on the internet; fake-IP DNS modes hand it out.
    static func isFakeIP(host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 198 && (parts[1] == 18 || parts[1] == 19)
    }

    static func split(_ endpoint: String) -> (host: String, port: Int)? {
        guard let colon = endpoint.lastIndex(of: ":"), let port = Int(endpoint[endpoint.index(after: colon)...]) else { return nil }
        let host = String(endpoint[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return (host, port)
    }

    static func endpoint(host: String, port: Int) -> String {
        (host.contains(":") ? "[" + host + "]" : host) + ":" + String(port)
    }

    /// The proxy a remote endpoint belongs to, if any.
    func proxy(for remote: String) -> String? {
        guard let (host, port) = Self.split(remote) else { return nil }
        if Self.isLoopback(host: host) { return loopbackPorts[port] }
        if let name = endpoints[Self.endpoint(host: host, port: port)] { return name }
        return Self.isFakeIP(host: host) ? (fakeIPProxy ?? "代理") : nil
    }

    /// Listening sockets of proxy programs, plus whatever the system proxy settings point at.
    static func discover(listeners: [(executable: String, local: String)], systemProxies: [String: Any]?) -> ProxyTable {
        var table = ProxyTable()
        var ownerByPort: [Int: String] = [:]
        for listener in listeners {
            guard let (_, port) = split(listener.local), port > 0 else { continue }
            let owner = FileAuditRecord.applicationName(for: listener.executable)
            ownerByPort[port] = ownerByPort[port] ?? owner
            if let name = proxyName(executable: listener.executable) {
                table.loopbackPorts[port] = name
                // A recognised proxy program is the one running TUN or fake-IP DNS, not whatever the settings point at.
                if table.fakeIPProxy == nil { table.fakeIPProxy = name }
            }
        }
        for prefix in ["HTTP", "HTTPS", "SOCKS"] {
            guard let proxies = systemProxies, (proxies[prefix + "Enable"] as? Int ?? 0) != 0,
                  let host = proxies[prefix + "Proxy"] as? String, let port = proxies[prefix + "Port"] as? Int, port > 0 else { continue }
            if isLoopback(host: host) {
                table.loopbackPorts[port] = table.loopbackPorts[port] ?? ownerByPort[port] ?? "系统代理"
                table.inboundPorts.insert(port)
            } else {
                table.endpoints[endpoint(host: host, port: port)] = "系统代理"
            }
        }
        if table.fakeIPProxy == nil { table.fakeIPProxy = table.loopbackPorts.sorted { $0.key < $1.key }.first?.value }
        return table
    }
}

/// A proxy that can tell us what it is relaying. Only mihomo (Clash Verge, Clash Meta and the like) is implemented;
/// Surge or sing-box would provide the same table.
protocol ProxyController: AnyObject {
    var name: String { get }
    /// Ports it accepts clients on, from its own configuration.
    func inboundPorts() -> [Int]
    /// Nil when the controller cannot be reached.
    func relays() -> [ProxyRelay]?
}

/// Minimal HTTP/1.1 GET over a Unix socket or loopback TCP, blocking with a short timeout. URLSession cannot
/// reach Unix sockets, and the proxy's controller is the only thing this ever talks to.
enum LocalHTTP {
    enum Transport: Equatable {
        case unix(String)
        case tcp(port: Int, secret: String?)
    }

    static func get(_ path: String, via transport: Transport, timeout: TimeInterval = 2) -> Data? {
        let fd: Int32
        switch transport {
        case .unix(let socketPath):
            var address = sockaddr_un()
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            guard socketPath.utf8.count < capacity else { return nil }
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { buffer in
                    _ = socketPath.withCString { strlcpy(buffer, $0, capacity) }
                }
            }
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            let length = socklen_t(MemoryLayout<sockaddr_un>.size)
            let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) } }
            guard connected == 0 else { close(fd); return nil }
        case .tcp(let port, _):
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(UInt16(clamping: port)).bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            let length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) } }
            guard connected == 0 else { close(fd); return nil }
        }
        defer { close(fd) }
        var limit = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        // A proxy that quits between connect and write must not take the app down with SIGPIPE.
        var noSignal: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else { return nil }
        var request = "GET \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nAccept: application/json\r\n"
        if case .tcp(_, let secret?) = transport, !secret.isEmpty { request += "Authorization: Bearer \(secret)\r\n" }
        request += "\r\n"
        let sent = request.withCString { write(fd, $0, strlen($0)) }
        guard sent == request.utf8.count else { return nil }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        let deadline = Date().addingTimeInterval(timeout * 2)
        while response.count < 16 * 1024 * 1024, Date() < deadline {
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { break }
            response.append(buffer, count: count)
        }
        return body(of: response)
    }

    /// The body of a 200 response, de-chunked when needed; nil for any other status.
    static func body(of response: Data) -> Data? {
        guard let separator = response.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: response[..<separator.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        guard lines.first?.split(separator: " ").dropFirst().first == "200" else { return nil }
        let chunked = lines.dropFirst().contains { line in
            let parts = line.split(separator: ":", maxSplits: 1)
            return parts.count == 2 && parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "transfer-encoding"
                && parts[1].lowercased().contains("chunked")
        }
        let body = response[separator.upperBound...]
        return chunked ? dechunk(body) : Data(body)
    }

    static func dechunk(_ data: Data) -> Data? {
        var result = Data()
        var index = data.startIndex
        while index < data.endIndex {
            guard let lineEnd = data[index...].range(of: Data("\r\n".utf8)) else { return nil }
            let sizeText = String(decoding: data[index..<lineEnd.lowerBound], as: UTF8.self).split(separator: ";").first ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16) else { return nil }
            if size == 0 { return result }
            let start = lineEnd.upperBound
            guard let end = data.index(start, offsetBy: size, limitedBy: data.endIndex) else { return nil }
            result.append(data[start..<end])
            index = data.index(end, offsetBy: 2, limitedBy: data.endIndex) ?? data.endIndex
        }
        return result
    }
}

/// mihomo's REST controller, as run by Clash Verge, Clash Meta and plain mihomo. Reached over the Unix socket the
/// Clash Verge service creates, or over the loopback controller port with the secret from the configuration file.
final class MihomoController: ProxyController {
    let name: String
    private let transport: LocalHTTP.Transport
    private var ports: [Int] = []
    private var portsAt = Date.distantPast

    init(name: String, transport: LocalHTTP.Transport) { self.name = name; self.transport = transport }

    /// The first candidate that answers `/version` like mihomo.
    static func locate(candidates: [LocalHTTP.Transport] = candidates()) -> MihomoController? {
        for transport in candidates {
            guard let data = LocalHTTP.get("/version", via: transport), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["version"] is String else { continue }
            let verge: Bool
            if case .unix(let path) = transport { verge = path.contains("verge") } else { verge = false }
            return MihomoController(name: verge ? "Clash Verge" : "Clash", transport: transport)
        }
        return nil
    }

    static func candidates(home: String = NSHomeDirectory(), uid: uid_t = getuid(), temporary: String = NSTemporaryDirectory()) -> [LocalHTTP.Transport] {
        var list: [LocalHTTP.Transport] = [.unix("/private/var/run/clash-verge-service/users/\(uid)/verge-mihomo.sock"), .unix(temporary + "verge-mihomo.sock")]
        var secrets: [String?] = [nil]
        var tcpPorts: [Int] = []
        for file in ["Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/config.yaml", ".config/mihomo/config.yaml", ".config/clash/config.yaml"] {
            guard let text = try? String(contentsOfFile: home + "/" + file, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) }
                guard parts.count == 2, !parts[1].isEmpty else { continue }
                switch parts[0] {
                case "external-controller-unix": list.append(.unix(parts[1]))
                case "external-controller": if let (_, port) = ProxyTable.split(parts[1]) { tcpPorts.append(port) }
                case "secret": secrets.append(parts[1])
                default: break
                }
            }
        }
        for port in tcpPorts + [9090, 9097] where port > 0 {
            for secret in secrets { list.append(.tcp(port: port, secret: secret)) }
        }
        var seen = Set<String>()
        return list.filter { seen.insert(String(describing: $0)).inserted }
    }

    func inboundPorts() -> [Int] {
        if Date().timeIntervalSince(portsAt) < 60 { return ports }
        portsAt = Date()
        guard let data = LocalHTTP.get("/configs", via: transport), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ports }
        ports = ["mixed-port", "port", "socks-port", "redir-port", "tproxy-port"].compactMap { json[$0] as? Int }.filter { $0 > 0 }
        return ports
    }

    func relays() -> [ProxyRelay]? {
        guard let data = LocalHTTP.get("/connections", via: transport) else { return nil }
        return Self.parse(data)
    }

    static func parse(_ data: Data) -> [ProxyRelay]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let rows = json["connections"] as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let metadata = row["metadata"] as? [String: Any], let network = metadata["network"] as? String,
                  let sourcePort = Int(metadata["sourcePort"] as? String ?? ""), let destinationPort = Int(metadata["destinationPort"] as? String ?? "") else { return nil }
            return ProxyRelay(network: network.lowercased(), sourcePort: sourcePort, host: metadata["host"] as? String ?? "",
                              destinationIP: metadata["destinationIP"] as? String ?? "", destinationPort: destinationPort)
        }
    }
}

/// Keeps the proxy table and what the proxy is relaying, for the network page and the AI activity records. Proxies
/// are found and asked on `queue`, where a slow answer holds up nobody; `route` is a cheap lookup from any thread.
final class NetworkProxyService {
    static let shared = NetworkProxyService()
    private let queue = DispatchQueue(label: "com.laogu.ailock.network-proxy", qos: .utility)
    private let lock = NSLock()
    // Guarded by `lock`.
    private var table = ProxyTable()
    /// Keyed by `network:sourcePort`; kept a minute past the last sighting so a socket that just closed still resolves.
    private var relays: [String: (relay: ProxyRelay, seenAt: Date, received: ContinuousClock.Instant)] = [:]
    private var refreshing = false
    // Touched only on `queue`.
    private var listeners: [(executable: String, local: String)] = []
    private var controllers: [ProxyController] = []
    private var tableAt = Date.distantPast
    private var probedAt = Date.distantPast
    private var fetchedAt = Date.distantPast
    private var failures = 0
    private let locate: () -> ProxyController?
    private let systemProxies: () -> [String: Any]?
    static let relayRetention: TimeInterval = 60
    /// How long before a socket was first seen the proxy may have last listed its port and still mean the same
    /// connection: the extension looks every two seconds. Anything older belonged to an earlier user of the port.
    static let relaySlack: TimeInterval = 3

    init(locate: @escaping () -> ProxyController? = { MihomoController.locate() },
         systemProxies: @escaping () -> [String: Any]? = { SCDynamicStoreCopyProxies(nil) as? [String: Any] }) {
        self.locate = locate; self.systemProxies = systemProxies
    }

    var currentTable: ProxyTable { lock.lock(); defer { lock.unlock() }; return table }

    // MARK: On `queue`

    private func rebuildTable(now: Date) {
        tableAt = now
        var table = ProxyTable.discover(listeners: listeners, systemProxies: systemProxies())
        if controllers.isEmpty, !table.isEmpty, now.timeIntervalSince(probedAt) >= 60 {
            probedAt = now
            if let found = locate() { controllers = [found] }
        }
        for controller in controllers {
            // The controller knows its own ports; that beats the generic label the system settings give.
            for port in controller.inboundPorts() {
                table.inboundPorts.insert(port)
                if table.loopbackPorts[port] == nil || table.loopbackPorts[port] == "系统代理" { table.loopbackPorts[port] = controller.name }
            }
            if table.fakeIPProxy == nil || table.fakeIPProxy == "系统代理" { table.fakeIPProxy = controller.name }
        }
        lock.lock(); self.table = table; lock.unlock()
    }

    private func fetchRelays(now: Date, minAge: TimeInterval) {
        guard !controllers.isEmpty, now.timeIntervalSince(fetchedAt) >= minAge else { return }
        fetchedAt = now
        var fresh: [ProxyRelay] = []
        for controller in controllers {
            if let relays = controller.relays() { fresh += relays; failures = 0 } else { failures += 1 }
        }
        // A controller that stopped answering is dropped and looked for again.
        if failures >= 3 { controllers = []; failures = 0; probedAt = .distantPast }
        lock.lock()
        let received = ContinuousClock.now
        for relay in fresh { relays[relay.network + ":" + String(relay.sourcePort)] = (relay, now, received) }
        relays = relays.filter { now.timeIntervalSince($0.value.seenAt) < Self.relayRetention }
        lock.unlock()
    }

    // MARK: Network page

    /// Rebuilds the proxy table from the snapshot, asks the proxy what it is relaying when anything goes through it,
    /// and fills in `via` / `target` on the rows. Blocks, so never call it on the main thread.
    func annotate(_ connections: [NetworkConnection], now: Date = Date()) -> [NetworkConnection] {
        let table = queue.sync { () -> ProxyTable in
            listeners = connections.filter { $0.state == "LISTEN" }.map { (executable: $0.executable ?? $0.process, local: $0.local) }
            rebuildTable(now: now)
            let table = currentTable
            if connections.contains(where: { $0.state != "LISTEN" && $0.remote != "*" && table.proxy(for: $0.remote) != nil }) { fetchRelays(now: now, minAge: 4) }
            return table
        }
        return connections.map { connection in
            guard connection.state != "LISTEN", connection.remote != "*", let via = table.proxy(for: connection.remote) else { return connection }
            var annotated = connection
            annotated.via = via
            if let relay = relay(protocolName: connection.protocolName, local: connection.local) {
                annotated.target = relay.target
                annotated.targetAddress = relay.address
            }
            return annotated
        }
    }

    // MARK: AI activity

    /// Keeps the list of relayed connections fresh, so one that has closed by the time its record arrives is still
    /// known. Call it every second or so; overlapping calls are dropped.
    func refresh() {
        lock.lock()
        let busy = refreshing
        refreshing = true
        lock.unlock()
        guard !busy else { return }
        queue.async { [self] in
            let now = Date()
            if now.timeIntervalSince(tableAt) >= 10 { rebuildTable(now: now) }
            fetchRelays(now: now, minAge: 2)
            lock.lock(); refreshing = false; lock.unlock()
        }
    }

    /// Names the proxy and the real destination of records whose socket points at a proxy. The proxy lists a connection
    /// only once it has reached the other end, so a program's connection it does not list yet is asked about again for a
    /// few seconds; the batch is handed on together, resolved or not. `completion` runs on a private queue.
    func resolve(_ records: [NetworkAuditRecord], attempts: Int = 4, retryAfter: TimeInterval = 1, completion: @escaping ([NetworkAuditRecord]) -> Void) {
        queue.async { [self] in
            let now = Date()
            if now.timeIntervalSince(tableAt) >= 10 { rebuildTable(now: now) }
            let table = currentTable
            var records = records
            for index in records.indices where records[index].target == nil { records[index].via = table.proxy(for: records[index].remote) }
            if records.contains(where: { $0.via != nil && $0.target == nil }) { fetchRelays(now: now, minAge: 0.5) }
            for index in records.indices where records[index].via != nil && records[index].target == nil {
                guard let relay = relay(protocolName: records[index].protocolName, local: records[index].local,
                                        seenSince: records[index].date.addingTimeInterval(-Self.relaySlack)) else { continue }
                records[index].target = relay.target
                records[index].targetAddress = relay.address
            }
            // Only what could be evidence is worth waiting for.
            let waiting = records.contains { $0.via != nil && $0.target == nil && $0.protocolName == "TCP" && !$0.isSelf && !$0.preexisting }
            guard waiting, attempts > 1, !controllers.isEmpty else { completion(records); return }
            queue.asyncAfter(deadline: .now() + retryAfter) { [self] in resolve(records, attempts: attempts - 1, retryAfter: retryAfter, completion: completion) }
        }
    }

    // MARK: Lookups

    private func relay(protocolName: String, local: String, seenSince: Date? = nil) -> ProxyRelay? {
        guard let (_, port) = ProxyTable.split(local) else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let entry = relays[protocolName.lowercased() + ":" + String(port)] else { return nil }
        // Historical events carry a wall-clock date. Live sockets only trust a recent proxy response.
        if let seenSince {
            guard entry.seenAt >= seenSince else { return nil }
        } else if entry.received.duration(to: .now) > .seconds(8) { return nil }
        return entry.relay
    }

    /// Where one socket's bytes go. Loopback traffic is local unless it points at a proxy.
    func route(protocolName: String, local: String, remote: String, interface: String) -> FlowRoute {
        let table = currentTable
        let loopback = interface == "lo0" || ProxyTable.split(remote).map { ProxyTable.isLoopback(host: $0.host) } ?? false
        guard let via = table.proxy(for: remote) else { return loopback ? .local : .network(target: nil, via: nil) }
        let target = relay(protocolName: protocolName, local: local)?.target
        if loopback, target == nil, let port = ProxyTable.split(remote)?.port, !table.inboundPorts.contains(port) { return .local }
        if let target, let host = ProxyTable.split(target)?.host, ProxyTable.isLoopback(host: host) { return .local }
        return .network(target: target, via: via)
    }

    func isLocal(protocolName: String, local: String, remote: String, interface: String) -> Bool {
        route(protocolName: protocolName, local: local, remote: remote, interface: interface) == .local
    }
}
