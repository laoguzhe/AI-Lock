import Foundation
import EndpointSecurity
import Darwin

func tokenString(_ token: es_string_token_t) -> String {
    guard let data = token.data else { return "" }
    return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(data).assumingMemoryBound(to: UInt8.self), count: token.length), as: UTF8.self)
}
// Shared by CLI and XPC to keep event coverage identical. EXEC/FORK/EXIT maintain the process tree.
let auditEventTypes = [ES_EVENT_TYPE_NOTIFY_OPEN, ES_EVENT_TYPE_NOTIFY_CLOSE,
    ES_EVENT_TYPE_NOTIFY_CREATE, ES_EVENT_TYPE_NOTIFY_WRITE,
    ES_EVENT_TYPE_NOTIFY_UNLINK, ES_EVENT_TYPE_NOTIFY_RENAME,
    ES_EVENT_TYPE_NOTIFY_EXEC, ES_EVENT_TYPE_NOTIFY_FORK, ES_EVENT_TYPE_NOTIFY_EXIT]
// Every way to read, copy, replace or relink a protected file; hard links would otherwise escape path muting.
let protectionEventTypes = [ES_EVENT_TYPE_AUTH_OPEN, ES_EVENT_TYPE_AUTH_CREATE, ES_EVENT_TYPE_AUTH_RENAME,
    ES_EVENT_TYPE_AUTH_LINK, ES_EVENT_TYPE_AUTH_CLONE, ES_EVENT_TYPE_AUTH_COPYFILE,
    ES_EVENT_TYPE_AUTH_EXCHANGEDATA, ES_EVENT_TYPE_AUTH_UNLINK, ES_EVENT_TYPE_AUTH_TRUNCATE]

struct AuditFileFacts {
    let kind: String
    let path: String
    let destination: String?
    let modified: Bool?
}

func joinedPath(_ directory: UnsafeMutablePointer<es_file_t>, _ name: es_string_token_t) -> String {
    let base = tokenString(directory.pointee.path)
    return (base.hasSuffix("/") ? base : base + "/") + tokenString(name)
}
func createPath(_ create: es_event_create_t) -> String? {
    switch create.destination_type {
    case ES_DESTINATION_TYPE_EXISTING_FILE: return tokenString(create.destination.existing_file.pointee.path)
    case ES_DESTINATION_TYPE_NEW_PATH: return joinedPath(create.destination.new_path.dir, create.destination.new_path.filename)
    default: return nil
    }
}
func renameDestination(_ rename: es_event_rename_t) -> String? {
    switch rename.destination_type {
    case ES_DESTINATION_TYPE_EXISTING_FILE: return tokenString(rename.destination.existing_file.pointee.path)
    case ES_DESTINATION_TYPE_NEW_PATH: return joinedPath(rename.destination.new_path.dir, rename.destination.new_path.filename)
    default: return nil
    }
}

func processKey(_ token: audit_token_t) -> AuditProcessKey { AuditProcessKey(pid: Int32(bitPattern: token.val.5), version: token.val.7) }
func processFacts(_ process: UnsafePointer<es_process_t>, version: UInt32, script: String? = nil) -> AuditProcessFacts {
    let value = process.pointee
    let key = processKey(value.audit_token)
    func related(_ token: audit_token_t) -> AuditProcessKey? { let other = processKey(token); return other.pid > 0 && other != key ? other : nil }
    return AuditProcessFacts(key: key, parent: version >= 4 ? related(value.parent_audit_token) : nil,
        responsible: version >= 4 ? related(value.responsible_audit_token) : nil,
        executable: tokenString(value.executable.pointee.path), signingID: tokenString(value.signing_id),
        start: version >= 3 ? Int64(value.start_time.tv_sec) * 1_000_000 + Int64(value.start_time.tv_usec) : 0, script: script)
}
/// Shebang scripts come from ES; for interpreters the first non-option argument names the program.
func execScript(_ message: UnsafePointer<es_message_t>, executable: String) -> String? {
    let msg = message.pointee
    if msg.version >= 2, let script = msg.event.exec.script { return tokenString(script.pointee.path) }
    guard AuditAIRules.isInterpreter(executable), let offset = MemoryLayout<es_message_t>.offset(of: \es_message_t.event) else { return nil }
    // es_exec_arg reads relative to the event inside the message, so pass that address rather than a copy.
    let exec = (UnsafeRawPointer(message) + offset).assumingMemoryBound(to: es_event_exec_t.self)
    let count = es_exec_arg_count(exec)
    guard count > 1 else { return nil }
    for index in 1..<min(count, 8) {
        let argument = tokenString(es_exec_arg(exec, index))
        if !argument.hasPrefix("-") { return argument }
    }
    return nil
}
func applyLifecycle(_ message: UnsafePointer<es_message_t>, to tree: AuditProcessTree) -> Bool {
    let msg = message.pointee
    switch msg.event_type {
    case ES_EVENT_TYPE_NOTIFY_FORK:
        tree.fork(parent: processFacts(msg.process, version: msg.version), child: processFacts(msg.event.fork.child, version: msg.version))
    case ES_EVENT_TYPE_NOTIFY_EXEC:
        let target = msg.event.exec.target
        let script = execScript(message, executable: tokenString(target.pointee.executable.pointee.path))
        tree.exec(from: processFacts(msg.process, version: msg.version), to: processFacts(target, version: msg.version, script: script))
    case ES_EVENT_TYPE_NOTIFY_EXIT:
        tree.exit(processFacts(msg.process, version: msg.version))
    default: return false
    }
    return true
}

func auditFileFacts(_ message: UnsafePointer<es_message_t>) -> AuditFileFacts? {
    let msg = message.pointee
    switch msg.event_type {
    case ES_EVENT_TYPE_NOTIFY_OPEN: return AuditFileFacts(kind: "open", path: tokenString(msg.event.open.file.pointee.path), destination: nil, modified: nil)
    case ES_EVENT_TYPE_NOTIFY_WRITE: return AuditFileFacts(kind: "write", path: tokenString(msg.event.write.target.pointee.path), destination: nil, modified: nil)
    case ES_EVENT_TYPE_NOTIFY_CREATE: return createPath(msg.event.create).map { AuditFileFacts(kind: "create", path: $0, destination: nil, modified: nil) }
    case ES_EVENT_TYPE_NOTIFY_CLOSE:
        return AuditFileFacts(kind: "close", path: tokenString(msg.event.close.target.pointee.path), destination: nil, modified: msg.event.close.modified)
    case ES_EVENT_TYPE_NOTIFY_UNLINK: return AuditFileFacts(kind: "unlink", path: tokenString(msg.event.unlink.target.pointee.path), destination: nil, modified: nil)
    case ES_EVENT_TYPE_NOTIFY_RENAME:
        return AuditFileFacts(kind: "rename", path: tokenString(msg.event.rename.source.pointee.path), destination: renameDestination(msg.event.rename), modified: nil)
    default: return nil
    }
}

func protectionTarget(_ message: UnsafePointer<es_message_t>) -> (action: String, paths: [String])? {
    let event = message.pointee.event
    switch message.pointee.event_type {
    case ES_EVENT_TYPE_AUTH_OPEN: return ("open", [tokenString(event.open.file.pointee.path)])
    case ES_EVENT_TYPE_AUTH_CREATE: return ("create", [createPath(event.create)].compactMap { $0 })
    case ES_EVENT_TYPE_AUTH_RENAME: return ("rename", [tokenString(event.rename.source.pointee.path), renameDestination(event.rename)].compactMap { $0 })
    case ES_EVENT_TYPE_AUTH_LINK: return ("link", [tokenString(event.link.source.pointee.path), joinedPath(event.link.target_dir, event.link.target_filename)])
    case ES_EVENT_TYPE_AUTH_CLONE: return ("clone", [tokenString(event.clone.source.pointee.path), joinedPath(event.clone.target_dir, event.clone.target_name)])
    case ES_EVENT_TYPE_AUTH_COPYFILE:
        let copy = event.copyfile
        return ("copyfile", [tokenString(copy.source.pointee.path), copy.target_file.map { tokenString($0.pointee.path) } ?? joinedPath(copy.target_dir, copy.target_name)])
    case ES_EVENT_TYPE_AUTH_EXCHANGEDATA: return ("exchangedata", [tokenString(event.exchangedata.file1.pointee.path), tokenString(event.exchangedata.file2.pointee.path)])
    case ES_EVENT_TYPE_AUTH_UNLINK: return ("unlink", [tokenString(event.unlink.target.pointee.path)])
    case ES_EVENT_TYPE_AUTH_TRUNCATE: return ("truncate", [tokenString(event.truncate.target.pointee.path)])
    default: return nil
    }
}
/// Never cached: the ES cache key is the file, but the decision depends on the requesting process tree.
func respondProtection(_ client: OpaquePointer, _ message: UnsafePointer<es_message_t>, allow: Bool) {
    if message.pointee.event_type == ES_EVENT_TYPE_AUTH_OPEN { _ = es_respond_flags_result(client, message, allow ? UInt32.max : 0, false) }
    else { _ = es_respond_auth_result(client, message, allow ? ES_AUTH_RESULT_ALLOW : ES_AUTH_RESULT_DENY, false) }
}

func addAttribution(_ node: AuditProcessNode, to event: inout [String: Any]) {
    event["attribution"] = node.kind
    event["lineage"] = node.lineage
    guard let root = node.root else { return }
    event["aiRootPID"] = root.pid
    event["aiRootKey"] = root.id
    event["aiRootExecutable"] = root.executable
    event["aiRootEvidence"] = root.evidence
}
func auditPayload(_ message: UnsafePointer<es_message_t>, kind: String, path: String, destination: String?, modified: Bool? = nil,
                  facts: AuditProcessFacts, node: AuditProcessNode) -> [String: Any] {
    let msg = message.pointee
    let process = msg.process.pointee
    var event: [String: Any] = ["schemaVersion": 2, "eventID": UUID().uuidString, "kind": kind, "path": path,
        "pid": facts.key.pid, "executable": facts.executable, "receivedAt": Date().timeIntervalSince1970,
        "pidVersion": facts.key.version, "parentPID": process.ppid, "signingID": facts.signingID,
        "teamID": tokenString(process.team_id), "codeSigningFlags": process.codesigning_flags, "platformBinary": process.is_platform_binary]
    if msg.event_type == ES_EVENT_TYPE_NOTIFY_OPEN || msg.event_type == ES_EVENT_TYPE_AUTH_OPEN { event["openFlags"] = msg.event.open.fflag }
    if msg.version >= 2 { event["sequence"] = msg.seq_num }
    if msg.version >= 4 { event["globalSequence"] = msg.global_seq_num }
    if let modified { event["modified"] = modified }
    if let destination { event["destinationPath"] = destination }
    addAttribution(node, to: &event)
    return event
}
func auditPathMatches(_ path: String, _ destination: String?, root: String) -> Bool {
    func inside(_ value: String) -> Bool { value == root || value.hasPrefix(root == "/" ? "/" : root + "/") }
    return inside(path) || destination.map(inside) == true
}
/// Root "/" is whole-machine mode and keeps only the focused subset; other roots keep everything inside.
func auditFocusKeeps(_ file: AuditFileFacts, facts: AuditProcessFacts, node: AuditProcessNode, repeats: AuditRepeatFilter) -> Bool {
    let sensitive = AuditPathRules.sensitiveReason(path: file.path, destination: file.destination) != nil
    guard AuditFocus.keeps(kind: file.kind, path: file.path, modified: file.modified, sensitive: sensitive, attributed: node.root != nil) else { return false }
    return sensitive || !repeats.isRepeat("\(facts.key.pid)|\(file.kind)|\(file.path)", now: Date().timeIntervalSince1970)
}
func auditClientFailure(_ result: es_new_client_result_t) -> String {
    switch result {
    case ES_NEW_CLIENT_RESULT_ERR_NOT_PERMITTED: return "ES 客户端创建失败：请在系统设置中为 AI Lock 审计扩展开启完全磁盘访问"
    case ES_NEW_CLIENT_RESULT_ERR_NOT_ENTITLED: return "ES 客户端创建失败：扩展签名缺少 Endpoint Security 能力"
    case ES_NEW_CLIENT_RESULT_ERR_NOT_PRIVILEGED: return "ES 客户端创建失败：扩展未以系统权限运行"
    case ES_NEW_CLIENT_RESULT_ERR_TOO_MANY_CLIENTS: return "ES 客户端创建失败：系统 ES 客户端数量已达上限"
    default: return "ES 客户端创建失败：\(result.rawValue)；未开始采集"
    }
}

if CommandLine.arguments.count == 1, Bundle.main.bundleIdentifier == AuditIPCIdentity.bundleID {
    guard let team = AuditIPCIdentity.team(), let name = Bundle.main.object(forInfoDictionaryKey: "NSEndpointSecurityMachServiceName") as? String,
          name == team + "." + AuditIPCIdentity.bundleID else { fputs("Audit IPC signing or service configuration invalid.\n", stderr); exit(1) }
    let service = AuditIPCService(team: team, serviceName: name)
    service.start(); dispatchMain()
}
guard CommandLine.arguments.count == 2, CommandLine.arguments[1].hasPrefix("/") else {
    fputs("Usage: AILockAuditPrototype /absolute/directory  (\"/\" = whole machine, AI and sensitive paths only)\nRequires approved ES entitlement, root privileges and Full Disk Access.\n", stderr); exit(2)
}
let root = FilesystemPath.canonical(URL(fileURLWithPath: CommandLine.arguments[1])).path
let sequences = AuditSequenceTracker()
let output = BoundedAuditWriter { try FileHandle.standardOutput.write(contentsOf: $0) }
let tree = AuditProcessTree()
let repeats = AuditRepeatFilter()
tree.reset(baseline: AuditSystemProbe.baseline(), startedAt: AuditSystemProbe.now())
var client: OpaquePointer?
let result = es_new_client(&client) { _, message in
    let msg = message.pointee
    if msg.version >= 2 {
        let dropped = sequences.observe(type: msg.event_type.rawValue, sequence: msg.seq_num)
        if dropped > 0 { output.submit(["schemaVersion": 2, "kind": "kernel-events-dropped", "eventType": msg.event_type.rawValue, "count": dropped]) }
    }
    if applyLifecycle(message, to: tree) { return }
    guard let file = auditFileFacts(message) else { return }
    let facts = processFacts(msg.process, version: msg.version)
    let node = tree.resolve(facts)
    guard root == "/" ? auditFocusKeeps(file, facts: facts, node: node, repeats: repeats) : auditPathMatches(file.path, file.destination, root: root) else { return }
    output.submit(auditPayload(message, kind: file.kind, path: file.path, destination: file.destination, modified: file.modified, facts: facts, node: node))
}
guard result == ES_NEW_CLIENT_RESULT_SUCCESS, let client else {
    fputs(auditClientFailure(result) + "\n", stderr); exit(1)
}
if var token = AuditSystemProbe.selfAuditToken() { _ = es_mute_process(client, &token) }
var events = auditEventTypes
guard es_subscribe(client, &events, UInt32(events.count)) == ES_RETURN_SUCCESS else {
    es_delete_client(client); fputs("Endpoint Security subscription failed.\n", stderr); exit(1)
}
signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN)
let stopInterrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
let stopTerminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
for source in [stopInterrupt, stopTerminate] {
    source.setEventHandler { es_delete_client(client); exit(0) }
    source.resume()
}
dispatchMain()
