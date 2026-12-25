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
for (remote, scope) in [("[::1]:443", "本机"), ("127.0.0.8:80", "本机"), ("172.16.1.2:443", "局域网"), ("172.32.1.2:443", "外网"), ("[fd12::1]:53", "局域网"), ("[fe80::1%en0]:5353", "局域网"), ("8.8.8.8:53", "外网"), ("*", "未连接"), ("[ff02::fb]:5353", "多播")] {
    check(NetworkEndpoint.scope(connection("x", remote: remote)) == scope, "Incorrect scope for \(remote)")
}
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

// nettop: bytes add up across frames delivered in one read.
var parser = NetTopParser()
parser.ingest("time 10:00:00\n10:00:00 curl.9 100 1000\ntime 10:00:01\n10:00:01 curl.9 150 3000\ntime 10:00:02\n10:00:02 curl.9 160 6000\ntime 10:00:03\n")
let taken = parser.takeBytes()
check(taken[9]?.bytesOut == 5000 && taken[9]?.bytesIn == 60, "Every frame's bytes are kept, not only the last")
check(parser.takeBytes().isEmpty, "Taking resets the counters")
check(NetworkInspector.unescaped("\\xe5\\x85\\x83\\xe6\\xb0\\x94 Helper") == "元气 Helper", "lsof-escaped UTF-8 command names are decoded")
check(NetworkInspector.parse("p42\ncWe\\x\nf3\nPTCP\nn*:80\nTST=LISTEN\n").first?.process == "We\\x", "A stray backslash is kept as is")
print("Network activity: \(passed) checks passed")
