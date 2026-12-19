import Foundation

final class TestService: NSObject, AILockAuditIPC {
    let buffer = AuditEventBuffer(capacity: 3)
    var policy = Data()
    func configure(root: String?, reply: @escaping (Bool, String) -> Void) { buffer.clear(); reply(true, root ?? "stopped") }
    func configureProtection(_ policy: Data, reply: @escaping (Bool, String) -> Void) { self.policy = policy; reply(true, String(policy.count)) }
    func fetch(after cursor: String, reply: @escaping (Data?, String?) -> Void) {
        do { reply(try buffer.snapshot(after: UInt64(cursor) ?? 0, extra: ["filtered": "3"]), nil) } catch { reply(nil, error.localizedDescription) }
    }
    var telemetry = false
    func configureTelemetry(_ enabled: Bool, reply: @escaping (Bool, String) -> Void) { telemetry = enabled; reply(true, enabled ? "on" : "off") }
    func processSnapshot(reply: @escaping (Data?, String?) -> Void) {
        guard telemetry else { reply(nil, "telemetry off"); return }
        reply(Data(#"{"generatedAt":1.5,"portsScannedAt":null,"processes":[{"pid":42,"parentPID":1,"uid":501,"start":7,"executable":"/bin/zsh","listeningPorts":[8080]}]}"#.utf8), nil)
    }
    func connectionSnapshot(reply: @escaping (Data?, String?) -> Void) {
        guard telemetry else { reply(nil, "telemetry off"); return }
        reply(Data(#"{"generatedAt":2.5,"connections":[{"pid":42,"start":7,"executable":"/bin/zsh","protocolName":"TCP","local":"*:8080","remote":"*","state":"LISTEN","descriptor":5}]}"#.utf8), nil)
    }
    var answers: [String] = []
    func answerPrompt(_ id: String, allow: Bool, remember: Bool, reply: @escaping (Bool, String) -> Void) {
        answers.append("\(id)|\(allow)|\(remember)"); reply(id == "known", allow ? "allowed" : "denied")
    }
}
final class TestListener: NSObject, NSXPCListenerDelegate {
    let service = TestService()
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: AILockAuditIPC.self)
        connection.exportedObject = service; connection.resume(); return true
    }
}
precondition(NSStringFromProtocol(AILockAuditIPC.self) == "AILockAuditIPC", "IPC protocol needs a stable Objective-C name across targets")
let delegate = TestListener()
let listener = NSXPCListener.anonymous(); listener.delegate = delegate; listener.resume()
let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
connection.remoteObjectInterface = NSXPCInterface(with: AILockAuditIPC.self); connection.resume()
defer { connection.invalidate(); listener.invalidate() }
let proxy = connection.remoteObjectProxyWithErrorHandler { fputs("IPC error: \($0)\n", stderr); exit(1) } as! AILockAuditIPC
func check(_ name: String, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(5)
    while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    guard condition() else { fputs("FAIL: " + name + "\n", stderr); exit(1) }
    print("PASS: " + name)
}
var configured = false
proxy.configure(root: "/isolated-fixture") { ok, value in DispatchQueue.main.async { configured = ok && value == "/isolated-fixture" } }
check("audit root configuration crosses NSXPC transport") { configured }
delegate.service.buffer.append(["kind": "rename", "path": "/isolated-fixture/a", "destinationPath": "/isolated-fixture/b"])
var delivered = false
proxy.fetch(after: "0") { data, error in DispatchQueue.main.async {
    let payload = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    delivered = error == nil && payload?["cursor"] as? String == "1" && (payload?["events"] as? [[String: Any]])?.first?["destinationPath"] as? String == "/isolated-fixture/b"
        && payload?["filtered"] as? String == "3"
} }
check("bounded event data crosses NSXPC transport") { delivered }
let policy = Data(#"{"mode":"observe","directories":["/Users/fixture/.ssh"],"files":[],"exceptions":["/usr/bin/ssh"]}"#.utf8)
var protectionApplied = false
proxy.configureProtection(policy) { ok, value in DispatchQueue.main.async { protectionApplied = ok && value == String(policy.count) } }
check("protection policy data crosses NSXPC transport") { protectionApplied && delegate.service.policy == policy }
var stopped = false
proxy.configure(root: nil) { ok, value in DispatchQueue.main.async { stopped = ok && value == "stopped" } }
check("nil root stops and clears a session through NSXPC") { stopped }
var snapshotRefused = false
proxy.processSnapshot { data, error in DispatchQueue.main.async { snapshotRefused = data == nil && error == "telemetry off" } }
check("process snapshot is refused until telemetry is enabled") { snapshotRefused }
var telemetryOn = false
proxy.configureTelemetry(true) { ok, value in DispatchQueue.main.async { telemetryOn = ok && value == "on" } }
check("telemetry toggle crosses NSXPC transport") { telemetryOn && delegate.service.telemetry }
var snapshotDelivered = false
proxy.processSnapshot { data, error in DispatchQueue.main.async {
    let payload = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let first = (payload?["processes"] as? [[String: Any]])?.first
    snapshotDelivered = error == nil && first?["pid"] as? Int == 42 && (first?["listeningPorts"] as? [Int]) == [8080]
} }
check("process snapshot data crosses NSXPC transport") { snapshotDelivered }
var connectionsDelivered = false
proxy.connectionSnapshot { data, error in DispatchQueue.main.async {
    let payload = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let first = (payload?["connections"] as? [[String: Any]])?.first
    connectionsDelivered = error == nil && first?["state"] as? String == "LISTEN" && first?["descriptor"] as? Int == 5
} }
check("connection snapshot data crosses NSXPC transport") { connectionsDelivered }
var answered = false, lateRefused = false
proxy.answerPrompt("known", allow: false, remember: true) { ok, value in DispatchQueue.main.async { answered = ok && value == "denied" } }
proxy.answerPrompt("expired", allow: true, remember: false) { ok, _ in DispatchQueue.main.async { lateRefused = !ok } }
check("prompt answers cross NSXPC transport and a late answer is refused") { answered && lateRefused && delegate.service.answers.contains("known|false|true") }

final class HealthFixture: NSObject, AILockFilterHealthIPC {
    var revision = ""
    func install(policy: Data, reply: @escaping (Data?, String?) -> Void) {
        revision = String(data: policy, encoding: .utf8) ?? ""
        reply(Data(revision.utf8), nil)
    }
    func heartbeat(revision: String, reply: @escaping (Data?, String?) -> Void) {
        if revision == self.revision { reply(Data(revision.utf8), nil) }
        else { reply(nil, "revision mismatch") }
    }
}
final class HealthListener: NSObject, NSXPCListenerDelegate {
    let service = HealthFixture()
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: AILockFilterHealthIPC.self)
        connection.exportedObject = service; connection.resume(); return true
    }
}
precondition(NSStringFromProtocol(AILockFilterHealthIPC.self) == "AILockFilterHealthIPC")
let healthDelegate = HealthListener(), healthListener = NSXPCListener.anonymous()
healthListener.delegate = healthDelegate; healthListener.resume()
let healthConnection = NSXPCConnection(listenerEndpoint: healthListener.endpoint)
healthConnection.remoteObjectInterface = NSXPCInterface(with: AILockFilterHealthIPC.self); healthConnection.resume()
defer { healthConnection.invalidate(); healthListener.invalidate() }
let healthProxy = healthConnection.remoteObjectProxyWithErrorHandler { fputs("Health IPC error: \($0)\n", stderr); exit(1) } as! AILockFilterHealthIPC
var installed = false
healthProxy.install(policy: Data("fixture-revision".utf8)) { data, error in DispatchQueue.main.async {
    installed = error == nil && data == Data("fixture-revision".utf8)
} }
check("filter rule data crosses NSXPC transport") { installed }
var matched = false
healthProxy.heartbeat(revision: "fixture-revision") { data, error in DispatchQueue.main.async { matched = error == nil && data != nil } }
check("filter heartbeat revision crosses NSXPC transport") { matched }
var rejected = false
healthProxy.heartbeat(revision: "stale-revision") { data, error in DispatchQueue.main.async { rejected = data == nil && error == "revision mismatch" } }
check("stale filter revision returns an explicit IPC error") { rejected }
