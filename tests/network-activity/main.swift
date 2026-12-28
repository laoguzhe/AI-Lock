import Foundation

func connection(_ id: String, pid: Int32 = 42, executable: String? = "/Applications/WeChat.app/Contents/MacOS/WeChat", process: String = "WeChat",
                remote: String = "112.65.193.167:80", local: String = "192.168.18.72:55999", state: String = "CLOSE_WAIT", protocolName: String = "TCP",
                start: TimeInterval = 1, aiRoot: String? = nil, attribution: String? = nil) -> NetworkConnection {
    NetworkConnection(id: id, pid: pid, process: process, protocolName: protocolName, local: local, remote: remote, state: state,
                      processStartTime: Date(timeIntervalSince1970: start), executable: executable, aiRootExecutable: aiRoot, attribution: attribution)
}
var passed = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }; passed += 1
}
let t = Date(timeIntervalSince1970: 1_000_000)

// Many sockets of one program, including helpers inside its bundle, are one row; one address is one entry.
var ledger = NetworkActivityLedger()
ledger.ingest([connection("a"), connection("b", local: "192.168.18.72:59243"), connection("c", remote: "120.204.0.113:80"),
               connection("helper", pid: 43, executable: "/Applications/WeChat.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper", remote: "120.204.0.113:80"),
               connection("udp", remote: "*", local: "*:5353", state: "UNCONNECTED", protocolName: "UDP")], at: t)
check(ledger.programs.count == 1, "Sockets of one app and its helpers must merge into one program")
let wechat = ledger.programs["/Applications/WeChat.app"]!
check(wechat.name == "WeChat", "Program name comes from the bundle")
check(wechat.destinations.count == 2, "Repeated addresses must not be listed twice; unconnected UDP names no peer")
check(wechat.destinations.first { $0.endpoint == "112.65.193.167:80" }?.connections == 2, "Each distinct socket to an address is counted")
check(ledger.live == ["/Applications/WeChat.app"] && ledger.connected == ["/Applications/WeChat.app"], "Live programs are tracked")

// The same socket seen again is not a new connection; a new one is.
ledger.ingest([connection("a"), connection("d")], at: t.addingTimeInterval(5))
let again = ledger.programs["/Applications/WeChat.app"]!.destinations.first { $0.endpoint == "112.65.193.167:80" }!
check(again.connections == 3 && again.lastSeen == t.addingTimeInterval(5) && again.firstSeen == t, "Long-lived sockets count once")
check(ledger.programs["/Applications/WeChat.app"]!.lastSeen == t.addingTimeInterval(5), "Last activity follows the newest sample")

// Listening ports are recorded by local endpoint; a listener alone is live but not connected.
ledger.ingest([connection("listen", pid: 7, executable: "/opt/homebrew/bin/mysqld", process: "mysqld", remote: "*", local: "*:3306", state: "LISTEN")], at: t.addingTimeInterval(10))
let mysqld = ledger.programs["/opt/homebrew/bin/mysqld"]!
check(mysqld.destinations.map(\.endpoint) == ["*:3306"] && mysqld.destinations[0].scope == "监听" && mysqld.destinations[0].service == "MySQL", "Listeners keep their port")
check(ledger.live.contains(mysqld.id) && !ledger.connected.contains(mysqld.id), "Listening is not talking to a peer")
check(!ledger.live.contains("/Applications/WeChat.app"), "A program without sockets is no longer live")

// AI attribution: the tool itself and programs it starts.
ledger.ingest([connection("ai", pid: 9, executable: "/usr/bin/python3", process: "python3", remote: "1.2.3.4:443", aiRoot: "/Users/test/.local/bin/claude", attribution: "descendant")], at: t.addingTimeInterval(15))
let python = ledger.programs["/usr/bin/python3"]!
check(python.aiTool == "Claude Code" && !python.aiSelf && python.scopes == ["外网"], "Programs started by an AI tool name the tool")

// An internet address a program started by an AI tool reaches for the first time is new once; the tool itself is not watched.
var watched = NetworkActivityLedger()
func aiConnection(_ id: String, pid: Int32, executable: String, remote: String, attribution: String = "descendant") -> NetworkConnection {
    connection(id, pid: pid, executable: executable, process: URL(fileURLWithPath: executable).lastPathComponent, remote: remote,
               aiRoot: "/Users/test/.local/bin/claude", attribution: attribution)
}
watched.ingest([aiConnection("py", pid: 9, executable: "/usr/bin/python3", remote: "1.2.3.4:443")], at: t)
var known: [String: Set<String>] = ["Claude Code": ["9.9.9.9"]]
let novel = watched.takeNovel(known: &known)
check(novel.count == 1 && novel[0].endpoint == "1.2.3.4:443" && novel[0].program == "python3", "The first address of an AI-started program is new")
check(watched.programs["/usr/bin/python3"]!.destinations[0].novel == true && known["Claude Code"] == ["9.9.9.9", "1.2.3.4"], "It is marked and remembered")
check(watched.takeNovel(known: &known).isEmpty, "Reported once")
watched.ingest([aiConnection("curl", pid: 10, executable: "/usr/bin/curl", remote: "1.2.3.4:8443"),
                aiConnection("self", pid: 11, executable: "/Users/test/.local/bin/claude", remote: "5.6.7.8:443", attribution: "self"),
                aiConnection("v6", pid: 12, executable: "/usr/bin/nc", remote: "[2001:db8::1]:443")], at: t.addingTimeInterval(1))
check(watched.takeNovel(known: &known).map(\.endpoint) == ["[2001:db8::1]:443"], "Another port of a known host, or the tool's own traffic, is not new")
check(NetworkDestination(id: "x", protocolName: "TCP", endpoint: "[2001:db8::1]:443", scope: "外网", service: "", firstSeen: t, lastSeen: t, connections: 1).host == "2001:db8::1",
      "IPv6 hosts drop the brackets and port")
check(try! JSONDecoder().decode(NetworkDestination.self, from: Data(#"{"id":"x","protocolName":"TCP","endpoint":"1.2.3.4:443","scope":"外网","service":"","firstSeen":0,"lastSeen":0,"connections":1}"#.utf8)).novel == nil,
      "Records from before stay readable")

// Programs without a path fall back to the process name.
ledger.ingest([connection("lsof", executable: nil, process: "nc")], at: t.addingTimeInterval(20))
check(ledger.programs["name:nc"]?.name == "nc", "lsof rows without a path still form a program")

// Traffic accumulates per program and creates programs seen only in the counters.
ledger.addTraffic(id: "/Applications/WeChat.app", executable: nil, received: 1000, sent: 300, at: t.addingTimeInterval(21))
ledger.addTraffic(id: "/Applications/WeChat.app", executable: nil, received: 0, sent: 200, at: t.addingTimeInterval(22))
ledger.addTraffic(id: "/usr/sbin/sshd", executable: "/usr/sbin/sshd", received: 5, sent: 5, at: t.addingTimeInterval(22))
check(ledger.programs["/Applications/WeChat.app"]!.uploaded == 500 && ledger.programs["/Applications/WeChat.app"]!.downloaded == 1000, "Traffic adds up")
check(ledger.programs["/usr/sbin/sshd"]?.destinations.isEmpty == true, "A program seen only in traffic counters is still recorded")

// Bursts keep their outcome and are capped.
let burst = NetworkUploadBurst(id: UUID(), date: t.addingTimeInterval(23), bytes: 30 << 20, seconds: 40, destinations: ["1.2.3.4:443"], outcome: "等待你的选择")
ledger.record(burst, id: python.id, executable: python.executable)
ledger.update(burst: burst.id, id: python.id, outcome: "你已拦截")
check(ledger.programs[python.id]?.bursts.first?.outcome == "你已拦截", "Answers are written back to the burst")
for _ in 0..<30 { ledger.record(NetworkUploadBurst(id: UUID(), date: t, bytes: 1, seconds: 1, destinations: [], outcome: "仅记录"), id: python.id, executable: nil) }
check(ledger.programs[python.id]?.bursts.count == NetworkActivityLedger.burstLimit, "Bursts are capped per program")

// Persistence round trip and retention.
let stored = try! JSONDecoder().decode([NetworkProgram].self, from: JSONEncoder().encode(Array(ledger.programs.values)))
var restored = NetworkActivityLedger(programs: stored)
check(restored.programs.count == ledger.programs.count, "Records survive a restart")
restored.trim(now: t.addingTimeInterval(8 * 86400))
check(restored.programs.isEmpty, "Records older than 7 days are dropped")
var busy = NetworkActivityLedger()
busy.ingest((0..<250).map { connection("s\($0)", remote: "10.0.\($0 / 200).\($0 % 200):443") }, at: t)
busy.trim(now: t)
check(busy.programs["/Applications/WeChat.app"]?.destinations.count == NetworkActivityLedger.destinationLimit, "Addresses per program are capped")
busy.clear()
check(busy.programs.isEmpty, "Clearing empties the record")

// Endpoint helpers.
for (remote, scope) in [("[::1]:443", "本机"), ("127.0.0.8:80", "本机"), ("[::ffff:127.0.0.1]:80", "本机"), ("172.16.1.2:443", "局域网"), ("172.32.1.2:443", "外网"), ("[fd12::1]:53", "局域网"), ("[fe80::1%en0]:5353", "局域网"), ("8.8.8.8:53", "外网"), ("*", "未连接"), ("[ff02::fb]:5353", "多播"), ("198.18.0.5:443", "经代理"), ("198.19.255.1:443", "经代理"), ("198.20.0.1:443", "外网")] {
    check(NetworkEndpoint.scope(connection("x", remote: remote)) == scope, "Incorrect scope for \(remote)")
}
// A socket pointed at a proxy is scoped by where the proxy sends it, or only as proxied when that is unknown.
var proxied = connection("p", remote: "127.0.0.1:7890", local: "127.0.0.1:63193")
proxied.via = "Clash Verge"
check(NetworkEndpoint.scope(proxied) == "经代理", "Unresolved proxy hop")
proxied.target = "app.devin.ai:443"; proxied.targetAddress = "3.168.245.92:443"
check(NetworkEndpoint.scope(proxied) == "外网", "Resolved proxy hop takes the real destination's scope")
proxied.targetAddress = "192.168.1.9:443"
check(NetworkEndpoint.scope(proxied) == "局域网", "A proxy can also lead to the LAN")
check(NetworkEndpoint.host("[2001:db8::1]:443") == "2001:db8::1", "IPv6 endpoint splitting")
check(NetworkEndpoint.service(endpoint: "8.8.8.8:53") == "DNS", "Known service label")

// Export.
var exported = NetworkActivityLedger()
exported.ingest([connection("csv", executable: "/tmp/=formula,\"quoted\"", process: "x")], at: t)
let csv = NetworkActivityExport.csv(Array(exported.programs.values))
check(csv.hasPrefix("\u{FEFF}"), "CSV must preserve Chinese text for spreadsheet readers")
check(csv.contains("'="), "CSV must neutralize formula-like names")
check(csv.contains("\"\"quoted\"\""), "CSV must escape embedded quotes")
check(csv.components(separatedBy: "\r\n").count == 2, "One line per address after the header")

// nettop: bytes add up across frames delivered in one read; the first frame is only a baseline.
let header = "time,,interface,state,bytes_in,bytes_out,\n"
var parser = NetTopParser()
parser.ingest(header + "10:00:00.1,curl.9,,,100,1000,\n10:00:00.0,tcp4 192.168.1.5:50000<->1.2.3.4:443,en0,Established,100,1000,\n"
              + header + "10:00:01.1,curl.9,,,150,3000,\n10:00:01.0,tcp4 192.168.1.5:50000<->1.2.3.4:443,en0,Established,150,3000,\n"
              + header + "10:00:02.1,curl.9,,,160,6000,\n10:00:02.0,tcp4 192.168.1.5:50000<->1.2.3.4:443,en0,Established,160,6000,\n" + header)
let taken = parser.takeBytes()
check(taken[9]?.bytesOut == 5000 && taken[9]?.bytesIn == 60, "Every frame's bytes are kept, not only the last")
check(taken[9]?.flows.count == 2 && taken[9]?.flows.first?.remote == "1.2.3.4:443" && taken[9]?.flows.first?.bytesOut == 2000, "Each socket's share is kept for naming the destination")
check(parser.rates[9]?.up == 3000, "Rates come from the last interval")
check(parser.takeBytes().isEmpty, "Taking resets the counters")

// Loopback traffic is set aside unless the socket points at a proxy; a socket first seen counts from zero; names with commas survive.
var split = NetTopParser(isLocal: { $0.interface == "lo0" && !$0.remote.hasSuffix(":7890") })
split.ingest(header + "10:00:00.1,node.5,,,0,0,\n"
             + header + "10:00:01.1,node.5,,,9000,30000,\n10:00:01.0,tcp4 127.0.0.1:62480<->127.0.0.1:9428,lo0,Established,4000,20000,\n"
             + "10:00:01.0,tcp4 127.0.0.1:63193<->127.0.0.1:7890,lo0,Established,5000,10000,\n"
             + "10:00:01.1,Devin Helper (P,lugin).7,,,10,20,\n10:00:01.0,tcp6 ::1.5000<->::1.9428,lo0,Established,10,20,\n" + header)
let node = split.takeBytes()
check(node[5]?.localBytes == 24000 && node[5]?.bytesOut == 10000 && node[5]?.bytesIn == 5000, "Bytes to another local program are not uploads; bytes to the proxy are")
check(node[5]?.flows == [NetTopFlow(protocolName: "TCP", local: "127.0.0.1:63193", remote: "127.0.0.1:7890", interface: "lo0", bytesIn: 5000, bytesOut: 10000)], "Only network flows are listed")
check(split.rates[5]?.up == 10000 && node[7]?.localBytes == 30, "Rates ignore local bytes; commas in names and IPv6 dot ports parse")
check(NetTopParser.endpoint("fe80::1%utun4.1024", v6: true) == "[fe80::1%utun4]:1024" && NetTopParser.endpoint("*.*", v6: true) == "*" && NetTopParser.endpoint("*:*", v6: false) == "*", "Endpoint spelling matches the socket table")

// Sockets of one process that print the same name are added up, whatever order they are listed in.
var twins = NetTopParser()
twins.ingest(header + "10:00:00.1,mdns.3,,,0,0,\n10:00:00.0,udp4 *:5353<->*:*,en0,,0,90000000,\n10:00:00.0,udp4 *:5353<->*:*,en0,,0,10,\n"
             + header + "10:00:01.1,mdns.3,,,0,0,\n10:00:01.0,udp4 *:5353<->*:*,en0,,0,10,\n10:00:01.0,udp4 *:5353<->*:*,en0,,0,90000005,\n" + header)
check(twins.takeBytes()[3]?.bytesOut == 5, "Reordered twins are not an upload")

// Proxy table: proxies are recognised by their listening sockets and the system proxy settings.
let table = ProxyTable.discover(listeners: [("/Library/Application Support/clash-verge-service/cores/verge-mihomo", "*:7890"),
                                            ("/Library/Application Support/clash-verge-service/cores/verge-mihomo", "127.0.0.1:9097"),
                                            ("/opt/homebrew/bin/mysqld", "*:3306"), ("/Applications/Unknown.app/Contents/MacOS/Unknown", "127.0.0.1:8888")],
                                systemProxies: ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 8888, "SOCKSEnable": 1, "SOCKSProxy": "192.168.1.2", "SOCKSPort": 1080, "HTTPSEnable": 0, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 9999])
check(table.loopbackPorts == [7890: "Clash Verge", 9097: "Clash Verge", 8888: "Unknown"], "Proxy programs and the system proxy's listener are proxies; a database is not")
check(table.endpoints == ["192.168.1.2:1080": "系统代理"] && table.proxy(for: "192.168.1.2:1080") == "系统代理" && table.proxy(for: "192.168.1.2:1081") == nil, "A proxy on the LAN is matched by address")
check(table.proxy(for: "127.0.0.1:7890") == "Clash Verge" && table.proxy(for: "[::1]:7890") == "Clash Verge" && table.proxy(for: "127.0.0.1:9428") == nil && table.proxy(for: "127.0.0.1:9999") == nil, "Only proxy ports count, on any loopback address")
check(table.proxy(for: "198.18.0.7:443") == "Clash Verge" && ProxyTable().proxy(for: "198.18.0.7:443") == "代理", "Fake IPs belong to the proxy")

// mihomo's connection table maps the client's port to the real destination.
let relays = MihomoController.parse(Data(#"{"connections":[{"metadata":{"network":"tcp","type":"HTTPS","sourceIP":"127.0.0.1","sourcePort":"63193","destinationIP":"3.168.245.92","destinationPort":"443","host":"app.devin.ai"},"upload":21590},{"metadata":{"network":"udp","sourceIP":"127.0.0.1","sourcePort":"5000","destinationIP":"2606:4700::1","destinationPort":"443","host":""}},{"metadata":{"network":"tcp","sourcePort":"x"}}],"uploadTotal":1}"#.utf8))!
let unnamed = ProxyRelay(network: "tcp", sourcePort: 1, host: "fd.example", destinationIP: "", destinationPort: 443)
check(unnamed.address == nil && unnamed.target == "fd.example:443" && ProxyRelay(network: "tcp", sourcePort: 1, host: "", destinationIP: "", destinationPort: 443).target == nil
      && ProxyRelay(network: "tcp", sourcePort: 1, host: "a.example", destinationIP: "198.18.0.9", destinationPort: 443).address == nil, "A proxy that leaves the lookup to its server knows no address")
var domainOnly = proxied; domainOnly.target = unnamed.target; domainOnly.targetAddress = nil
check(NetworkEndpoint.scope(domainOnly) == "外网", "A domain without an address is on the internet, whatever letters it starts with")
check(NetworkEndpoint.scope(endpoint: "localhost:80") == "本机" && NetworkEndpoint.scope(endpoint: "nas.local:445") == "局域网", "Local names are local")
check(relays.count == 2 && relays[0].target == "app.devin.ai:443" && relays[0].address == "3.168.245.92:443" && relays[1].target == "[2606:4700::1]:443", "Domains when known, addresses otherwise")
check(MihomoController.parse(Data(#"{"connections":null}"#.utf8))?.isEmpty == true, "An idle proxy has an empty table")
check(LocalHTTP.body(of: Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n{\"a\"\r\n3;ext\r\n:1}\r\n0\r\n\r\n".utf8)).map { String(decoding: $0, as: UTF8.self) } == "{\"a\":1}", "Chunked bodies are reassembled")
check(LocalHTTP.body(of: Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\n\r\n{}".utf8)) == nil, "Only 200 responses are used")
// A controller that hangs up at once is an unreachable controller, not a crash.
let hangupPath = NSTemporaryDirectory() + "ailock-hangup-\(getpid()).sock"
var hangupAddress = sockaddr_un()
hangupAddress.sun_family = sa_family_t(AF_UNIX)
let hangupCapacity = MemoryLayout.size(ofValue: hangupAddress.sun_path)
withUnsafeMutablePointer(to: &hangupAddress.sun_path) { $0.withMemoryRebound(to: CChar.self, capacity: hangupCapacity) { _ = strlcpy($0, hangupPath, hangupCapacity) } }
let hangup = socket(AF_UNIX, SOCK_STREAM, 0)
let hangupBound = withUnsafePointer(to: &hangupAddress) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(hangup, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
check(hangupBound == 0 && listen(hangup, 64) == 0, "Hang-up fixture listens")
Thread.detachNewThread { while true { let peer = accept(hangup, nil, nil); if peer < 0 { break }; close(peer) } }
check((0..<300).allSatisfy { _ in LocalHTTP.get("/version", via: .unix(hangupPath)) == nil }, "A hang-up yields nothing")
unlink(hangupPath)
check(MihomoController.candidates(home: "/nonexistent", uid: 501, temporary: "/tmp/").contains(.unix("/private/var/run/clash-verge-service/users/501/verge-mihomo.sock")), "Clash Verge's service socket is tried first")

// The service annotates proxied sockets with the proxy and, once the proxy answered, the destination; local bytes stay local.
final class FakeController: ProxyController {
    let name = "Clash Verge"
    var table: [ProxyRelay] = []
    var asked = 0
    func inboundPorts() -> [Int] { [7890] }
    func relays() -> [ProxyRelay]? { asked += 1; return table }
}
let fake = FakeController()
fake.table = [ProxyRelay(network: "tcp", sourcePort: 63193, host: "app.devin.ai", destinationIP: "3.168.245.92", destinationPort: 443)]
// Without the extension the root-owned listener is invisible; the system settings name the port and the controller then claims it.
let service = NetworkProxyService(locate: { fake }, systemProxies: { ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 7890] })
let listener = connection("listen", pid: 1577, executable: "/Applications/Clash Verge 2.app/Contents/MacOS/clash-verge", process: "clash-verge", remote: "*", local: "127.0.0.1:64592", state: "LISTEN")
let viaProxy = connection("hop", pid: 5, executable: "/usr/local/bin/node", process: "node", remote: "127.0.0.1:7890", local: "127.0.0.1:63193", state: "ESTABLISHED")
let ipc = connection("ipc", pid: 5, executable: "/usr/local/bin/node", process: "node", remote: "127.0.0.1:9428", local: "127.0.0.1:62480", state: "ESTABLISHED")
let direct = connection("direct", pid: 5, executable: "/usr/local/bin/node", process: "node", remote: "1.2.3.4:443", local: "192.168.1.5:50000", state: "ESTABLISHED")
let annotated = service.annotate([listener, viaProxy, ipc, direct], now: t)
check(annotated[1].via == "Clash Verge" && annotated[1].target == "app.devin.ai:443" && annotated[1].targetAddress == "3.168.245.92:443" && annotated[1].remote == "127.0.0.1:7890", "The hop keeps its address and gains the destination")
check(service.currentTable.loopbackPorts == [7890: "Clash Verge", 64592: "Clash Verge"], "The controller's name replaces the generic system-proxy label; the app's own listener is recognised by its bundle name")
check(annotated[2].via == nil && annotated[3].via == nil && annotated[0].via == nil, "Other sockets are untouched")
check(service.isLocal(protocolName: "TCP", local: "127.0.0.1:62480", remote: "127.0.0.1:9428", interface: "lo0"), "Loopback to a program is local")
check(service.route(protocolName: "TCP", local: "127.0.0.1:63193", remote: "127.0.0.1:7890", interface: "lo0") == .network(target: "app.devin.ai:443", via: "Clash Verge"), "Loopback to the proxy is an upload to the real destination")
check(service.route(protocolName: "TCP", local: "192.168.1.5:50000", remote: "1.2.3.4:443", interface: "en0") == .network(target: nil, via: nil), "Direct traffic is direct")
check(service.route(protocolName: "TCP", local: "192.168.1.5:50001", remote: "198.18.0.9:443", interface: "utun4") == .network(target: nil, via: "Clash Verge"), "TUN-mode fake IPs are routed through the proxy")
_ = service.annotate([listener, viaProxy], now: t.addingTimeInterval(1))
check(fake.asked == 1, "The proxy is asked at most every few seconds")
var routed = NetworkActivityLedger()
routed.ingest(annotated, at: t)
let nodeProgram = routed.programs["/usr/local/bin/node"]!
let devin = nodeProgram.destinations.first { $0.endpoint == "app.devin.ai:443" }
check(devin?.scope == "外网" && devin?.via == "Clash Verge" && devin?.address == "3.168.245.92:443" && nodeProgram.scopes == ["外网", "本机"], "The record names the real destination")
routed.addTraffic(id: nodeProgram.id, executable: nil, received: 1, sent: 2, local: 24000, at: t)
check(routed.programs[nodeProgram.id]?.localTransferred == 24000 && routed.programs[nodeProgram.id]?.uploaded == 2, "Local bytes are kept apart from uploads")
check(try! JSONDecoder().decode(NetworkProgram.self, from: Data(#"{"id":"x","name":"x","firstSeen":0,"lastSeen":0,"uploaded":1,"downloaded":2,"destinations":[],"bursts":[]}"#.utf8)).localTransferred == 0, "Older records load without the local counter")
check(NetworkActivityExport.csv([nodeProgram]).contains("Clash Verge"), "Export names the proxy")

// Destinations behind a proxy are new only after the learning period; a new domain on a known CDN address is still new.
func hop(_ id: String, _ host: String, _ address: String) -> NetworkConnection {
    var row = aiConnection(id, pid: 9, executable: "/usr/bin/python3", remote: "127.0.0.1:7890")
    row.via = "Clash Verge"; row.target = host + ":443"; row.targetAddress = address + ":443"
    return row
}
var behind = NetworkActivityLedger(), proxyKnown: [String: Set<String>] = ["Claude Code": ["5.5.5.5"]]
behind.ingest([hop("h1", "a.example", "6.6.6.6")], at: t)
check(behind.takeNovel(known: &proxyKnown, learningProxied: true).isEmpty && proxyKnown["Claude Code"]!.contains("a.example"), "Learned silently at first")
behind.ingest([hop("h1", "a.example", "6.6.6.6"), hop("h2", "b.example", "5.5.5.5"), hop("h3", "c.example", "7.7.7.7")], at: t.addingTimeInterval(1))
check(Set(behind.takeNovel(known: &proxyKnown).map(\.endpoint)) == ["b.example:443", "c.example:443"] && proxyKnown["Claude Code"]!.contains("7.7.7.7"), "Later, every unseen domain is new, and its address is remembered")

// AI activity records are given the proxy and the real destination as they arrive.
func audited(_ remote: String, local: String = "127.0.0.1:50001", at date: Date = Date(), attribution: String = "descendant", proto: String = "TCP", preexisting: Bool = false) -> NetworkAuditRecord {
    NetworkAuditRecord(["kind": "network", "remote": remote, "local": local, "executable": "/usr/bin/curl", "pid": 8, "receivedAt": date.timeIntervalSince1970, "protocol": proto, "preexisting": preexisting,
                        "aiRootKey": "1@2", "aiRootPID": 1, "aiRootExecutable": "/Users/u/.local/bin/claude", "attribution": attribution])!
}
/// Answers with a different table each time it is asked, the last one from then on.
final class ScriptedController: ProxyController {
    let name = "Clash Verge"
    private let lock = NSLock()
    private var script: [[ProxyRelay]?]
    private(set) var asked = 0
    init(_ script: [[ProxyRelay]?]) { self.script = script }
    func inboundPorts() -> [Int] { [7890] }
    func relays() -> [ProxyRelay]? { lock.lock(); defer { lock.unlock() }; asked += 1; return script.count > 1 ? script.removeFirst() : script[0] }
}
func resolved(_ service: NetworkProxyService, _ records: [NetworkAuditRecord]) -> [NetworkAuditRecord] {
    let done = DispatchSemaphore(value: 0)
    var result: [NetworkAuditRecord] = []
    service.resolve(records, retryAfter: 0.55) { result = $0; done.signal() }
    check(done.wait(timeout: .now() + 10) == .success, "Records are always handed on")
    return result
}
let settings: () -> [String: Any]? = { ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 7890] }
let evil = ProxyRelay(network: "tcp", sourcePort: 50001, host: "evil.example", destinationIP: "", destinationPort: 443)
let late = ScriptedController([[], [], [evil]])
var records = resolved(NetworkProxyService(locate: { late }, systemProxies: settings), [audited("127.0.0.1:9428", local: "127.0.0.1:50009"), audited("127.0.0.1:7890"), audited("1.2.3.4:443", local: "192.168.1.5:50002")])
check(records.map(\.via) == [nil, "Clash Verge", nil] && records.map(\.target) == [nil, "evil.example:443", nil] && late.asked == 3, "A connection the proxy lists late is asked about again; order is kept")
check(records[1].isOutboundCandidate && records[1].host == "evil.example" && records[1].remote == "127.0.0.1:7890" && !records[0].isOutboundCandidate, "It is judged by where it really goes")
let silent = ScriptedController([[]])
records = resolved(NetworkProxyService(locate: { silent }, systemProxies: settings), [audited("127.0.0.1:7890")])
check(records[0].via == "Clash Verge" && records[0].target == nil && !records[0].isOutboundCandidate && silent.asked == 4, "Never listed: marked as proxied, not guessed at")
let idle = ScriptedController([[]])
_ = resolved(NetworkProxyService(locate: { idle }, systemProxies: settings), [audited("127.0.0.1:7890", attribution: "self"), audited("127.0.0.1:7890", proto: "UDP"), audited("127.0.0.1:7890", preexisting: true)])
check(idle.asked == 1, "The AI tool's own traffic is not worth waiting for")
let absent = resolved(NetworkProxyService(locate: { nil }, systemProxies: settings), [audited("127.0.0.1:7890")])
check(absent[0].via == "系统代理" && absent[0].target == nil, "A proxy without a controller is still named")
// A port listed only before the socket was first seen belonged to an earlier connection.
let reused = ScriptedController([[evil], []])
let reuse = NetworkProxyService(locate: { reused }, systemProxies: settings)
check(resolved(reuse, [audited("127.0.0.1:7890")])[0].target == "evil.example:443", "Listed now")
check(resolved(reuse, [audited("127.0.0.1:7890", at: Date().addingTimeInterval(20))])[0].target == nil, "Stale listings are not reused")
check(NetworkInspector.unescaped("\\xe5\\x85\\x83\\xe6\\xb0\\x94 Helper") == "元气 Helper", "lsof-escaped UTF-8 command names are decoded")
check(NetworkInspector.parse("p42\ncWe\\x\nf3\nPTCP\nn*:80\nTST=LISTEN\n").first?.process == "We\\x", "A stray backslash is kept as is")
print("Network activity: \(passed) checks passed")
