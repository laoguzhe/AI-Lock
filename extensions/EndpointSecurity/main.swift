import Foundation
import EndpointSecurity
import Darwin

func tokenString(_ token: es_string_token_t) -> String {
    guard let data = token.data else { return "" }
    return String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(data).assumingMemoryBound(to: UInt8.self), count: token.length), as: UTF8.self)
}
// Shared by CLI and XPC to keep event coverage identical. EXEC/FORK/EXIT maintain the process tree and are the
// only mandatory subscription; file events are added while an audit root is active.
// CLONE/COPYFILE/LINK/EXCHANGEDATA/TRUNCATE mirror the AUTH list so copies that bypass path names are also audited.
let lifecycleEventTypes = [ES_EVENT_TYPE_NOTIFY_EXEC, ES_EVENT_TYPE_NOTIFY_FORK, ES_EVENT_TYPE_NOTIFY_EXIT]
let fileEventTypes = [ES_EVENT_TYPE_NOTIFY_OPEN, ES_EVENT_TYPE_NOTIFY_CLOSE,
    ES_EVENT_TYPE_NOTIFY_CREATE, ES_EVENT_TYPE_NOTIFY_WRITE,
    ES_EVENT_TYPE_NOTIFY_UNLINK, ES_EVENT_TYPE_NOTIFY_RENAME,
    ES_EVENT_TYPE_NOTIFY_CLONE, ES_EVENT_TYPE_NOTIFY_COPYFILE, ES_EVENT_TYPE_NOTIFY_LINK,
    ES_EVENT_TYPE_NOTIFY_EXCHANGEDATA, ES_EVENT_TYPE_NOTIFY_TRUNCATE]
let auditEventTypes = fileEventTypes + lifecycleEventTypes
// Process behaviour of AI trees: agent sockets, cross-process interference, root transitions, de-quarantine and
// permission changes. All are only recorded when the acting process is attributed to an AI root.
let behaviorEventTypes = [ES_EVENT_TYPE_NOTIFY_UIPC_CONNECT, ES_EVENT_TYPE_NOTIFY_SIGNAL, ES_EVENT_TYPE_NOTIFY_SETUID,
    ES_EVENT_TYPE_NOTIFY_GET_TASK, ES_EVENT_TYPE_NOTIFY_REMOTE_THREAD_CREATE, ES_EVENT_TYPE_NOTIFY_TRACE,
    ES_EVENT_TYPE_NOTIFY_DELETEEXTATTR, ES_EVENT_TYPE_NOTIFY_SETMODE, ES_EVENT_TYPE_NOTIFY_SETOWNER, ES_EVENT_TYPE_NOTIFY_SETACL]
// Security timeline, reported for every process and delivered to telemetry sessions too: persistence registrations,
// privilege use, mounts and kexts, authentication and sessions, remote access, profiles, accounts and XProtect.
// Only low-frequency types; their payloads carry AI attribution when the acting process has one.
let systemEventTypes = [ES_EVENT_TYPE_NOTIFY_BTM_LAUNCH_ITEM_ADD, ES_EVENT_TYPE_NOTIFY_BTM_LAUNCH_ITEM_REMOVE,
    ES_EVENT_TYPE_NOTIFY_SUDO, ES_EVENT_TYPE_NOTIFY_SU, ES_EVENT_TYPE_NOTIFY_MOUNT, ES_EVENT_TYPE_NOTIFY_UNMOUNT, ES_EVENT_TYPE_NOTIFY_KEXTLOAD,
    ES_EVENT_TYPE_NOTIFY_AUTHENTICATION, ES_EVENT_TYPE_NOTIFY_LOGIN_LOGIN, ES_EVENT_TYPE_NOTIFY_LOGIN_LOGOUT,
    ES_EVENT_TYPE_NOTIFY_LW_SESSION_LOGIN, ES_EVENT_TYPE_NOTIFY_LW_SESSION_LOGOUT, ES_EVENT_TYPE_NOTIFY_LW_SESSION_LOCK, ES_EVENT_TYPE_NOTIFY_LW_SESSION_UNLOCK,
    ES_EVENT_TYPE_NOTIFY_SCREENSHARING_ATTACH, ES_EVENT_TYPE_NOTIFY_SCREENSHARING_DETACH,
    ES_EVENT_TYPE_NOTIFY_OPENSSH_LOGIN, ES_EVENT_TYPE_NOTIFY_OPENSSH_LOGOUT,
    ES_EVENT_TYPE_NOTIFY_PROFILE_ADD, ES_EVENT_TYPE_NOTIFY_PROFILE_REMOVE,
    ES_EVENT_TYPE_NOTIFY_OD_CREATE_USER, ES_EVENT_TYPE_NOTIFY_OD_DELETE_USER, ES_EVENT_TYPE_NOTIFY_OD_MODIFY_PASSWORD,
    ES_EVENT_TYPE_NOTIFY_OD_ENABLE_USER, ES_EVENT_TYPE_NOTIFY_OD_DISABLE_USER,
    ES_EVENT_TYPE_NOTIFY_OD_GROUP_ADD, ES_EVENT_TYPE_NOTIFY_OD_GROUP_REMOVE, ES_EVENT_TYPE_NOTIFY_OD_CREATE_GROUP, ES_EVENT_TYPE_NOTIFY_OD_DELETE_GROUP,
    ES_EVENT_TYPE_NOTIFY_XP_MALWARE_DETECTED, ES_EVENT_TYPE_NOTIFY_XP_MALWARE_REMEDIATED, ES_EVENT_TYPE_NOTIFY_AUTHORIZATION_JUDGEMENT]
/// Newer event types are subscribed on their own so an older kernel rejecting them cannot fail the whole set.
var versionedSystemEventTypes: [es_event_type_t] {
    var types: [es_event_type_t] = []
    if #available(macOS 15.0, *) { types.append(ES_EVENT_TYPE_NOTIFY_GATEKEEPER_USER_OVERRIDE) }
    if #available(macOS 15.4, *) { types.append(ES_EVENT_TYPE_NOTIFY_TCC_MODIFY) }
    return types
}
// Every way to read, copy, replace or relink a protected file; hard links would otherwise escape path muting.
// EXEC and UIPC_CONNECT are target-path muted too: only the configured commands and sockets reach the handler.
let protectionEventTypes = [ES_EVENT_TYPE_AUTH_OPEN, ES_EVENT_TYPE_AUTH_CREATE, ES_EVENT_TYPE_AUTH_RENAME,
    ES_EVENT_TYPE_AUTH_LINK, ES_EVENT_TYPE_AUTH_CLONE, ES_EVENT_TYPE_AUTH_COPYFILE,
    ES_EVENT_TYPE_AUTH_EXCHANGEDATA, ES_EVENT_TYPE_AUTH_UNLINK, ES_EVENT_TYPE_AUTH_TRUNCATE,
    ES_EVENT_TYPE_AUTH_EXEC, ES_EVENT_TYPE_AUTH_UIPC_CONNECT]
/// Self-protection: the target path of these events is the executable of the process being acted on, so target
/// muting delivers only requests aimed at AI Lock. Subscribed only while the policy names protected processes.
let tamperEventTypes = [ES_EVENT_TYPE_AUTH_SIGNAL, ES_EVENT_TYPE_AUTH_PROC_SUSPEND_RESUME, ES_EVENT_TYPE_AUTH_GET_TASK]

struct AuditFileFacts {
    let kind: String
    let path: String
    let destination: String?
    let modified: Bool?
}

/// A non-file action by an AI process tree. `detail` is short context, never command arguments.
struct AuditBehaviorFacts {
    let kind: String
    let path: String
    var destination: String? = nil
    var detail: String? = nil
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
func copyfileDestination(_ copy: es_event_copyfile_t) -> String {
    copy.target_file.map { tokenString($0.pointee.path) } ?? joinedPath(copy.target_dir, copy.target_name)
}

func processKey(_ token: audit_token_t) -> AuditProcessKey { AuditProcessKey(pid: Int32(bitPattern: token.val.5), version: token.val.7) }
func processFacts(_ process: UnsafePointer<es_process_t>, version: UInt32, script: String? = nil, environment: String? = nil, cwd: String? = nil) -> AuditProcessFacts {
    let value = process.pointee
    let key = processKey(value.audit_token)
    func related(_ token: audit_token_t) -> AuditProcessKey? { let other = processKey(token); return other.pid > 0 && other != key ? other : nil }
    return AuditProcessFacts(key: key, parent: version >= 4 ? related(value.parent_audit_token) : nil,
        responsible: version >= 4 ? related(value.responsible_audit_token) : nil,
        executable: tokenString(value.executable.pointee.path), signingID: tokenString(value.signing_id),
        start: version >= 3 ? Int64(value.start_time.tv_sec) * 1_000_000 + Int64(value.start_time.tv_usec) : 0, script: script,
        environment: environment, cwd: cwd, tty: version >= 2 ? value.tty.map { tokenString($0.pointee.path) } : nil,
        teamID: tokenString(value.team_id), platformBinary: value.is_platform_binary, codesigningFlags: value.codesigning_flags)
}
/// es_exec_arg / es_exec_env read relative to the event inside the message, so pass that address rather than a copy.
func execEvent(_ message: UnsafePointer<es_message_t>) -> UnsafePointer<es_event_exec_t>? {
    guard let offset = MemoryLayout<es_message_t>.offset(of: \es_message_t.event) else { return nil }
    return UnsafePointer((UnsafeRawPointer(message) + offset).assumingMemoryBound(to: es_event_exec_t.self))
}
/// Shebang scripts come from ES; for interpreters the first non-option argument names the program.
func execScript(_ message: UnsafePointer<es_message_t>, executable: String) -> String? {
    let msg = message.pointee
    if msg.version >= 2, let script = msg.event.exec.script { return tokenString(script.pointee.path) }
    guard AuditAIRules.isInterpreter(executable), let exec = execEvent(message) else { return nil }
    return execFirstOperand(exec)
}
func execFirstOperand(_ exec: UnsafePointer<es_event_exec_t>, limit: UInt32 = 8) -> String? {
    let count = es_exec_arg_count(exec)
    guard count > 1 else { return nil }
    for index in 1..<min(count, limit) {
        let argument = tokenString(es_exec_arg(exec, index))
        if !argument.hasPrefix("-") { return argument }
    }
    return nil
}
func execArguments(_ exec: UnsafePointer<es_event_exec_t>, limit: UInt32) -> [String] {
    (0..<min(es_exec_arg_count(exec), limit)).map { tokenString(es_exec_arg(exec, $0)) }
}
/// Only the variable name is kept; values never leave the extension.
func execEnvironmentMarker(_ message: UnsafePointer<es_message_t>) -> String? {
    guard let exec = execEvent(message) else { return nil }
    let count = min(es_exec_env_count(exec), 512)
    guard count > 0 else { return nil }
    for index in 0..<count {
        let token = es_exec_env(exec, index)
        guard let data = token.data else { continue }
        let bytes = UnsafeRawBufferPointer(start: data, count: token.length)
        guard let separator = bytes.firstIndex(of: UInt8(ascii: "=")) else { continue }
        let name = String(decoding: bytes[..<separator], as: UTF8.self)
        if AuditAIRules.environmentMarker(name: name) { return name }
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
        let executable = tokenString(target.pointee.executable.pointee.path)
        let script = execScript(message, executable: executable)
        // Environment is scanned only when name rules did not already match; the result adds a root, never removes one.
        let environment = AuditAIRules.evidence(executable: executable, signingID: tokenString(target.pointee.signing_id), script: script) == nil
            ? execEnvironmentMarker(message) : nil
        let cwd = msg.version >= 3 ? tokenString(msg.event.exec.cwd.pointee.path) : nil
        tree.exec(from: processFacts(msg.process, version: msg.version),
                  to: processFacts(target, version: msg.version, script: script, environment: environment, cwd: cwd))
    case ES_EVENT_TYPE_NOTIFY_EXIT:
        tree.exit(processFacts(msg.process, version: msg.version))
    default: return false
    }
    return true
}
/// After the tree is updated, an AI tree executing a notable command, or a file it just downloaded, is itself an
/// event worth recording.
func execBehavior(_ message: UnsafePointer<es_message_t>, tree: AuditProcessTree, downloads: AuditDownloadTracker?) -> (facts: AuditProcessFacts, node: AuditProcessNode, behavior: AuditBehaviorFacts)? {
    let msg = message.pointee
    guard msg.event_type == ES_EVENT_TYPE_NOTIFY_EXEC else { return nil }
    let target = msg.event.exec.target
    let executable = tokenString(target.pointee.executable.pointee.path)
    let notable = AuditNotableCommands.all.contains(executable)
    guard notable || downloads != nil else { return nil }
    let facts = processFacts(target, version: msg.version)
    let node = tree.resolve(facts)
    guard let root = node.root else { return nil }
    if notable {
        // Sub-command only (e.g. "find-generic-password"); anything with whitespace may be a script or a value.
        let operand = execEvent(message).flatMap { execFirstOperand($0, limit: 4) }.flatMap { $0.count <= 120 && !$0.contains(where: \.isWhitespace) ? $0 : nil }
        return (facts, node, AuditBehaviorFacts(kind: "exec", path: executable, detail: operand))
    }
    guard let downloads, let hit = downloads.match(paths: execCandidates(message, executable: executable, cwd: node.cwd), root: root.id, now: Date().timeIntervalSince1970) else { return nil }
    return (facts, node, AuditBehaviorFacts(kind: "exec-downloaded", path: hit.path,
                                            detail: hit.entry.tool + " 下载" + (hit.entry.madeExecutable ? " → 加执行权限" : "") + " → 执行"))
}
/// The program an exec runs: the binary itself, a shebang script, or the script handed to a shell or interpreter.
func execCandidates(_ message: UnsafePointer<es_message_t>, executable: String, cwd: String?) -> [String] {
    var candidates = [executable]
    let msg = message.pointee
    if msg.version >= 2, let script = msg.event.exec.script { candidates.append(tokenString(script.pointee.path)) }
    let name = URL(fileURLWithPath: executable).lastPathComponent
    if ["sh", "bash", "zsh", "dash", "ksh", "fish"].contains(name) || AuditAIRules.isInterpreter(executable),
       let operand = execEvent(message).flatMap({ execFirstOperand($0, limit: 4) }) {
        candidates.append(operand.hasPrefix("/") ? operand : URL(fileURLWithPath: cwd ?? "/").appendingPathComponent(operand).standardizedFileURL.path)
    }
    return candidates
}
/// Writes by download tools, and moves or copies of their output by the same tree, feed the download chain.
func trackDownload(_ file: AuditFileFacts, facts: AuditProcessFacts, node: AuditProcessNode, downloads: AuditDownloadTracker) {
    guard let root = node.root else { return }
    let now = Date().timeIntervalSince1970
    switch file.kind {
    case "write", "create", "truncate":
        if AuditDownloadTracker.isTool(facts.executable) { downloads.recordWrite(path: file.path, root: root.id, tool: facts.executable, now: now) }
    case "close" where file.modified == true:
        if AuditDownloadTracker.isTool(facts.executable) { downloads.recordWrite(path: file.path, root: root.id, tool: facts.executable, now: now) }
    case "rename", "clone", "copyfile", "link":
        if let destination = file.destination { downloads.recordMove(from: file.path, to: destination, root: root.id, now: now) }
    default: break
    }
}

let signalNames: [Int32: String] = [SIGHUP: "SIGHUP", SIGINT: "SIGINT", SIGQUIT: "SIGQUIT", SIGKILL: "SIGKILL", SIGTERM: "SIGTERM",
    SIGSTOP: "SIGSTOP", SIGCONT: "SIGCONT", SIGUSR1: "SIGUSR1", SIGUSR2: "SIGUSR2", SIGABRT: "SIGABRT", SIGSEGV: "SIGSEGV"]
/// Behaviour events are only meaningful for AI trees; the caller checks attribution of the acting process first.
/// Signals, task ports and traces aimed at the same AI tree are routine (job control, debuggers) and skipped.
/// Permission changes are kept only for credential paths, set-id bits, root ownership and downloaded files:
/// package managers chmod thousands of files per install.
func auditBehaviorFacts(_ message: UnsafePointer<es_message_t>, node: AuditProcessNode, tree: AuditProcessTree, downloads: AuditDownloadTracker?) -> AuditBehaviorFacts? {
    let msg = message.pointee
    func foreign(_ target: UnsafeMutablePointer<es_process_t>?) -> (executable: String, pid: Int32)? {
        guard let target else { return nil }
        let facts = processFacts(UnsafePointer(target), version: msg.version)
        guard facts.key.pid > 0, tree.resolve(facts).root?.id != node.root?.id else { return nil }
        return (facts.executable, facts.key.pid)
    }
    switch msg.event_type {
    case ES_EVENT_TYPE_NOTIFY_UIPC_CONNECT:
        // IDE and system IPC sockets are connected every second; only credential and container sockets are a signal.
        let path = tokenString(msg.event.uipc_connect.file.pointee.path)
        guard AuditSocketRule.isCredentialSocket(path) else { return nil }
        return AuditBehaviorFacts(kind: "socket", path: path)
    case ES_EVENT_TYPE_NOTIFY_SIGNAL:
        let signal = msg.event.signal
        guard signal.sig != 0, let target = foreign(signal.target) else { return nil }
        return AuditBehaviorFacts(kind: "signal", path: target.executable, detail: (signalNames[signal.sig] ?? "signal \(signal.sig)") + " → PID \(target.pid)")
    case ES_EVENT_TYPE_NOTIFY_SETUID:
        // Only transitions to root are recorded; daemons dropping privileges are routine.
        guard msg.event.setuid.uid == 0 else { return nil }
        return AuditBehaviorFacts(kind: "privilege", path: node.executable, detail: "setuid(0)")
    case ES_EVENT_TYPE_NOTIFY_GET_TASK:
        guard let target = foreign(msg.event.get_task.target) else { return nil }
        return AuditBehaviorFacts(kind: "inject", path: target.executable, detail: "获取任务端口 → PID \(target.pid)")
    case ES_EVENT_TYPE_NOTIFY_REMOTE_THREAD_CREATE:
        guard let target = foreign(msg.event.remote_thread_create.target) else { return nil }
        return AuditBehaviorFacts(kind: "inject", path: target.executable, detail: "创建远程线程 → PID \(target.pid)")
    case ES_EVENT_TYPE_NOTIFY_TRACE:
        guard let target = foreign(msg.event.trace.target) else { return nil }
        return AuditBehaviorFacts(kind: "inject", path: target.executable, detail: "ptrace 附加 → PID \(target.pid)")
    case ES_EVENT_TYPE_NOTIFY_DELETEEXTATTR:
        guard tokenString(msg.event.deleteextattr.extattr) == "com.apple.quarantine" else { return nil }
        return AuditBehaviorFacts(kind: "dequarantine", path: tokenString(msg.event.deleteextattr.target.pointee.path), detail: "com.apple.quarantine")
    case ES_EVENT_TYPE_NOTIFY_SETMODE:
        let path = tokenString(msg.event.setmode.target.pointee.path)
        let mode = UInt32(msg.event.setmode.mode) & 0o7777
        let download = node.root.flatMap { downloads?.recordModeChange(path: path, root: $0.id, executable: mode & 0o111 != 0, now: Date().timeIntervalSince1970) }
        let setID = mode & 0o6000 != 0
        guard setID || download != nil || AuditPathRules.sensitiveReason(path: path) != nil else { return nil }
        var detail = "chmod " + String(mode, radix: 8)
        if setID { detail += " · setuid / setgid" }
        if let download { detail += " · " + download.tool + " 下载的文件" }
        return AuditBehaviorFacts(kind: "permission", path: path, detail: detail)
    case ES_EVENT_TYPE_NOTIFY_SETOWNER:
        let owner = msg.event.setowner
        let path = tokenString(owner.target.pointee.path)
        guard owner.uid == 0 || AuditPathRules.sensitiveReason(path: path) != nil else { return nil }
        return AuditBehaviorFacts(kind: "permission", path: path, detail: "chown uid \(owner.uid) gid \(owner.gid)")
    case ES_EVENT_TYPE_NOTIFY_SETACL:
        let path = tokenString(msg.event.setacl.target.pointee.path)
        guard AuditPathRules.sensitiveReason(path: path) != nil else { return nil }
        return AuditBehaviorFacts(kind: "permission", path: path, detail: msg.event.setacl.set_or_clear == ES_SET ? "设置 ACL" : "清除 ACL")
    default: return nil
    }
}

func mountFacts(_ statfs: UnsafeMutablePointer<statfs>, kind: String) -> AuditBehaviorFacts {
    var stats = statfs.pointee
    let mountPoint = withUnsafePointer(to: &stats.f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
    let source = withUnsafePointer(to: &stats.f_mntfromname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
    let fsType = withUnsafePointer(to: &stats.f_fstypename) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) } }
    return AuditBehaviorFacts(kind: kind, path: mountPoint, destination: source.isEmpty ? nil : source, detail: fsType.isEmpty ? nil : fsType)
}

/// BTM item URLs are strings; a relative one is relative to the owning app bundle.
func launchItemPath(_ item: es_btm_launch_item_t) -> (item: String, app: String?) {
    func path(_ token: es_string_token_t) -> String? {
        let value = tokenString(token)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("file://") { return URL(string: value)?.path ?? value }
        return value
    }
    let app = path(item.app_url)
    guard let raw = path(item.item_url) else { return (app ?? "", app) }
    if raw.hasPrefix("/") || app == nil { return (raw, app) }
    return (URL(fileURLWithPath: app!).appendingPathComponent(raw).path, app)
}
func launchItemTypeName(_ type: es_btm_item_type_t) -> String {
    switch type {
    case ES_BTM_ITEM_TYPE_USER_ITEM: return "用户登录项"
    case ES_BTM_ITEM_TYPE_APP: return "应用登录项"
    case ES_BTM_ITEM_TYPE_LOGIN_ITEM: return "登录项扩展"
    case ES_BTM_ITEM_TYPE_AGENT: return "LaunchAgent"
    case ES_BTM_ITEM_TYPE_DAEMON: return "LaunchDaemon"
    default: return "启动项"
    }
}
/// Names a user that an event is about; "—" keeps the record path non-empty for events without a target.
func securitySubject(_ token: es_string_token_t, fallback: String = "—") -> String {
    let value = tokenString(token)
    return value.isEmpty ? fallback : value
}
func addressDescription(_ type: es_address_type_t, _ token: es_string_token_t) -> String {
    let value = tokenString(token)
    switch type {
    case ES_ADDRESS_TYPE_NONE: return value.isEmpty ? "本机" : value
    default: return value.isEmpty ? "未知地址" : value
    }
}
/// System-wide security events. The acting process is the instigator or registering app when ES reports one,
/// so that "Cursor registered a LaunchAgent" or "Terminal ran sudo" is attributed to that program rather than to
/// the system daemon that performed the work. Returns nil for event types outside the security set.
func auditSystemEvent(_ message: UnsafePointer<es_message_t>, tree: AuditProcessTree) -> (facts: AuditProcessFacts, node: AuditProcessNode, behavior: AuditBehaviorFacts)? {
    let msg = message.pointee
    var actor: UnsafeMutablePointer<es_process_t>?
    let behavior: AuditBehaviorFacts
    switch msg.event_type {
    case ES_EVENT_TYPE_NOTIFY_BTM_LAUNCH_ITEM_ADD, ES_EVENT_TYPE_NOTIFY_BTM_LAUNCH_ITEM_REMOVE:
        let adding = msg.event_type == ES_EVENT_TYPE_NOTIFY_BTM_LAUNCH_ITEM_ADD
        let item: es_btm_launch_item_t
        var executable = ""
        if adding {
            let add = msg.event.btm_launch_item_add.pointee
            item = add.item.pointee; actor = add.instigator ?? add.app; executable = tokenString(add.executable_path)
        } else {
            let remove = msg.event.btm_launch_item_remove.pointee
            item = remove.item.pointee; actor = remove.instigator ?? remove.app
        }
        let paths = launchItemPath(item)
        var parts = [launchItemTypeName(item.item_type)]
        if item.legacy { parts.append("传统 plist") }
        if item.managed { parts.append("MDM 管理") }
        parts.append("uid \(Int32(bitPattern: item.uid))")
        if !executable.isEmpty { parts.append(executable.hasPrefix("/") ? executable : (paths.app.map { URL(fileURLWithPath: $0).appendingPathComponent(executable).path } ?? executable)) }
        behavior = AuditBehaviorFacts(kind: adding ? "launch-item" : "launch-item-removed", path: paths.item, destination: paths.app, detail: parts.joined(separator: " · "))
    case ES_EVENT_TYPE_NOTIFY_SUDO:
        let sudo = msg.event.sudo.pointee
        let command = tokenString(sudo.command)
        let user = tokenString(sudo.to_username)
        let from = tokenString(sudo.from_username)
        behavior = AuditBehaviorFacts(kind: "privilege", path: command.isEmpty ? "/usr/bin/sudo" : command,
                                      detail: "sudo" + (from.isEmpty ? "" : " " + from) + (user.isEmpty ? "" : " → " + user) + (sudo.success ? "" : "（失败）"))
    case ES_EVENT_TYPE_NOTIFY_SU:
        let su = msg.event.su.pointee
        let user = tokenString(su.to_username)
        let shell = tokenString(su.shell)
        behavior = AuditBehaviorFacts(kind: "privilege", path: shell.isEmpty ? "/usr/bin/su" : shell,
                                      detail: "su" + (user.isEmpty ? "" : " → " + user) + (su.success ? "" : "（失败）"))
    case ES_EVENT_TYPE_NOTIFY_MOUNT: behavior = mountFacts(msg.event.mount.statfs, kind: "mount")
    case ES_EVENT_TYPE_NOTIFY_UNMOUNT: behavior = mountFacts(msg.event.unmount.statfs, kind: "unmount")
    case ES_EVENT_TYPE_NOTIFY_KEXTLOAD:
        behavior = AuditBehaviorFacts(kind: "kextload", path: securitySubject(msg.event.kextload.identifier))
    case ES_EVENT_TYPE_NOTIFY_AUTHENTICATION:
        let auth = msg.event.authentication.pointee
        var detail: String
        var subject = "—"
        switch auth.type {
        case ES_AUTHENTICATION_TYPE_OD:
            let od = auth.data.od.pointee; actor = od.instigator
            subject = securitySubject(od.record_name); detail = "密码 / 目录服务"
        case ES_AUTHENTICATION_TYPE_TOUCHID:
            let touch = auth.data.touchid.pointee; actor = touch.instigator
            detail = "Touch ID"; if touch.has_uid { subject = "uid \(touch.uid.uid)" }
        case ES_AUTHENTICATION_TYPE_TOKEN:
            let token = auth.data.token.pointee; actor = token.instigator
            subject = securitySubject(token.kerberos_principal, fallback: securitySubject(token.token_id)); detail = "智能卡 / 令牌"
        case ES_AUTHENTICATION_TYPE_AUTO_UNLOCK:
            subject = securitySubject(auth.data.auto_unlock.pointee.username); detail = "Apple Watch 自动解锁"
        default: detail = "认证"
        }
        behavior = AuditBehaviorFacts(kind: "authentication", path: subject, detail: detail + (auth.success ? "" : "（失败）"))
    case ES_EVENT_TYPE_NOTIFY_LOGIN_LOGIN:
        let login = msg.event.login_login.pointee
        behavior = AuditBehaviorFacts(kind: "login", path: securitySubject(login.username), detail: login.success ? "登录" : "登录失败：" + tokenString(login.failure_message))
    case ES_EVENT_TYPE_NOTIFY_LOGIN_LOGOUT:
        behavior = AuditBehaviorFacts(kind: "login", path: securitySubject(msg.event.login_logout.pointee.username), detail: "登出")
    case ES_EVENT_TYPE_NOTIFY_LW_SESSION_LOGIN:
        behavior = AuditBehaviorFacts(kind: "session", path: securitySubject(msg.event.lw_session_login.pointee.username), detail: "图形会话登录")
    case ES_EVENT_TYPE_NOTIFY_LW_SESSION_LOGOUT:
        behavior = AuditBehaviorFacts(kind: "session", path: securitySubject(msg.event.lw_session_logout.pointee.username), detail: "图形会话登出")
    case ES_EVENT_TYPE_NOTIFY_LW_SESSION_LOCK:
        behavior = AuditBehaviorFacts(kind: "session", path: securitySubject(msg.event.lw_session_lock.pointee.username), detail: "锁定屏幕")
    case ES_EVENT_TYPE_NOTIFY_LW_SESSION_UNLOCK:
        behavior = AuditBehaviorFacts(kind: "session", path: securitySubject(msg.event.lw_session_unlock.pointee.username), detail: "解锁屏幕")
    case ES_EVENT_TYPE_NOTIFY_SCREENSHARING_ATTACH:
        let attach = msg.event.screensharing_attach.pointee
        let viewer = [tokenString(attach.viewer_appleid), tokenString(attach.authentication_username)].filter { !$0.isEmpty }.joined(separator: " / ")
        behavior = AuditBehaviorFacts(kind: "screenshare", path: addressDescription(attach.source_address_type, attach.source_address),
                                      detail: "屏幕共享接入" + (viewer.isEmpty ? "" : " · " + viewer) + (attach.existing_session ? " · 接管现有会话" : "") + (attach.success ? "" : "（失败）"))
    case ES_EVENT_TYPE_NOTIFY_SCREENSHARING_DETACH:
        let detach = msg.event.screensharing_detach.pointee
        behavior = AuditBehaviorFacts(kind: "screenshare", path: addressDescription(detach.source_address_type, detach.source_address), detail: "屏幕共享断开")
    case ES_EVENT_TYPE_NOTIFY_OPENSSH_LOGIN:
        let login = msg.event.openssh_login.pointee
        behavior = AuditBehaviorFacts(kind: "ssh", path: addressDescription(login.source_address_type, login.source_address),
                                      detail: "SSH 登录 " + securitySubject(login.username) + (login.success ? "" : "（失败 \(login.result_type.rawValue)）"))
    case ES_EVENT_TYPE_NOTIFY_OPENSSH_LOGOUT:
        let logout = msg.event.openssh_logout.pointee
        behavior = AuditBehaviorFacts(kind: "ssh", path: addressDescription(logout.source_address_type, logout.source_address), detail: "SSH 登出 " + securitySubject(logout.username))
    case ES_EVENT_TYPE_NOTIFY_PROFILE_ADD, ES_EVENT_TYPE_NOTIFY_PROFILE_REMOVE:
        let adding = msg.event_type == ES_EVENT_TYPE_NOTIFY_PROFILE_ADD
        let profile: es_profile_t
        var update = false
        if adding { let add = msg.event.profile_add.pointee; profile = add.profile.pointee; actor = add.instigator; update = add.is_update }
        else { let remove = msg.event.profile_remove.pointee; profile = remove.profile.pointee; actor = remove.instigator }
        let name = [tokenString(profile.display_name), tokenString(profile.organization)].filter { !$0.isEmpty }.joined(separator: " · ")
        behavior = AuditBehaviorFacts(kind: "profile", path: securitySubject(profile.identifier),
                                      detail: (adding ? (update ? "更新描述文件" : "安装描述文件") : "移除描述文件") + (profile.install_source == ES_PROFILE_SOURCE_MANAGED ? " · MDM" : "") + (name.isEmpty ? "" : " · " + name))
    case ES_EVENT_TYPE_NOTIFY_OD_CREATE_USER:
        let event = msg.event.od_create_user.pointee; actor = event.instigator
        behavior = AuditBehaviorFacts(kind: "account", path: securitySubject(event.user_name), detail: "创建用户" + (event.error_code == 0 ? "" : "（失败 \(event.error_code)）"))
    case ES_EVENT_TYPE_NOTIFY_OD_DELETE_USER:
        let event = msg.event.od_delete_user.pointee; actor = event.instigator
        behavior = AuditBehaviorFacts(kind: "account", path: securitySubject(event.user_name), detail: "删除用户" + (event.error_code == 0 ? "" : "（失败 \(event.error_code)）"))
    case ES_EVENT_TYPE_NOTIFY_OD_MODIFY_PASSWORD:
        let event = msg.event.od_modify_password.pointee; actor = event.instigator
        behavior = AuditBehaviorFacts(kind: "account", path: securitySubject(event.account_name), detail: "修改密码" + (event.error_code == 0 ? "" : "（失败 \(event.error_code)）"))
    case ES_EVENT_TYPE_NOTIFY_OD_ENABLE_USER:
        let event = msg.event.od_enable_user.pointee; actor = event.instigator
        behavior = AuditBehaviorFacts(kind: "account", path: securitySubject(event.user_name), detail: "启用用户" + (event.error_code == 0 ? "" : "（失败 \(event.error_code)）"))
    case ES_EVENT_TYPE_NOTIFY_OD_DISABLE_USER:
        let event = msg.event.od_disable_user.pointee; actor = event.instigator
        behavior = AuditBehaviorFacts(kind: "account", path: securitySubject(event.user_name), detail: "停用用户" + (event.error_code == 0 ? "" : "（失败 \(event.error_code)）"))
    case ES_EVENT_TYPE_NOTIFY_OD_GROUP_ADD:
        let event = msg.event.od_group_add.pointee; actor = event.instigator
        behavior = AuditBehaviorFacts(kind: "account", path: securitySubject(event.group_name), detail: "加入用户组" + (event.error_code == 0 ? "" : "（失败 \(event.error_code)）"))
    case ES_EVENT_TYPE_NOTIFY_OD_GROUP_REMOVE:
        let event = msg.event.od_group_remove.pointee; actor = event.instigator
        behavior = AuditBehaviorFacts(kind: "account", path: securitySubject(event.group_name), detail: "移出用户组" + (event.error_code == 0 ? "" : "（失败 \(event.error_code)）"))
    case ES_EVENT_TYPE_NOTIFY_OD_CREATE_GROUP:
        let event = msg.event.od_create_group.pointee; actor = event.instigator
        behavior = AuditBehaviorFacts(kind: "account", path: securitySubject(event.group_name), detail: "创建用户组" + (event.error_code == 0 ? "" : "（失败 \(event.error_code)）"))
    case ES_EVENT_TYPE_NOTIFY_OD_DELETE_GROUP:
        let event = msg.event.od_delete_group.pointee; actor = event.instigator
        behavior = AuditBehaviorFacts(kind: "account", path: securitySubject(event.group_name), detail: "删除用户组" + (event.error_code == 0 ? "" : "（失败 \(event.error_code)）"))
    case ES_EVENT_TYPE_NOTIFY_XP_MALWARE_DETECTED:
        let event = msg.event.xp_malware_detected.pointee
        behavior = AuditBehaviorFacts(kind: "malware", path: securitySubject(event.detected_path), detail: "XProtect 检出 " + tokenString(event.malware_identifier))
    case ES_EVENT_TYPE_NOTIFY_XP_MALWARE_REMEDIATED:
        let event = msg.event.xp_malware_remediated.pointee
        behavior = AuditBehaviorFacts(kind: "malware", path: securitySubject(event.remediated_path),
                                      detail: "XProtect 处置 " + tokenString(event.malware_identifier) + " · " + tokenString(event.action_type) + (event.success ? "" : "（失败）"))
    case ES_EVENT_TYPE_NOTIFY_AUTHORIZATION_JUDGEMENT:
        // Only rights that needed the user to authenticate (the password / Touch ID sheet); rule evaluations that
        // succeed or fail on their own happen constantly in the background.
        let judgement = msg.event.authorization_judgement.pointee
        let results = judgement.results.map { Array(UnsafeBufferPointer(start: $0, count: judgement.result_count)) } ?? []
        let interactive = results.filter { $0.rule_class == ES_AUTHORIZATION_RULE_CLASS_USER }
        guard let first = interactive.first else { return nil }
        actor = judgement.petitioner ?? judgement.instigator
        let rights = interactive.prefix(3).map { tokenString($0.right_name) }.joined(separator: ", ")
        behavior = AuditBehaviorFacts(kind: "authorization", path: securitySubject(first.right_name),
                                      detail: "请求授权 " + rights + (interactive.allSatisfy(\.granted) ? " · 已授予" : " · 未授予"))
    default:
        if #available(macOS 15.0, *), msg.event_type == ES_EVENT_TYPE_NOTIFY_GATEKEEPER_USER_OVERRIDE {
            let override = msg.event.gatekeeper_user_override.pointee
            let path = override.file_type == ES_GATEKEEPER_USER_OVERRIDE_FILE_TYPE_FILE ? tokenString(override.file.file.pointee.path) : tokenString(override.file.file_path)
            var parts = ["用户越过 Gatekeeper 打开"]
            if let signing = override.signing_info { parts.append(tokenString(signing.pointee.signing_id).isEmpty ? "未签名" : tokenString(signing.pointee.signing_id)) }
            behavior = AuditBehaviorFacts(kind: "gatekeeper", path: path.isEmpty ? "—" : path, detail: parts.joined(separator: " · "))
        } else if #available(macOS 15.4, *), msg.event_type == ES_EVENT_TYPE_NOTIFY_TCC_MODIFY {
            let tcc = msg.event.tcc_modify.pointee
            actor = tcc.instigator ?? tcc.responsible
            let right: String
            switch tcc.right {
            case ES_TCC_AUTHORIZATION_RIGHT_ALLOWED: right = "允许"
            case ES_TCC_AUTHORIZATION_RIGHT_DENIED: right = "拒绝"
            case ES_TCC_AUTHORIZATION_RIGHT_LIMITED: right = "有限允许"
            case ES_TCC_AUTHORIZATION_RIGHT_ADD_MODIFY_ADDED: right = "允许修改"
            default: right = "变更"
            }
            let change = tcc.update_type == ES_TCC_EVENT_TYPE_DELETE ? "移除权限记录" : (tcc.update_type == ES_TCC_EVENT_TYPE_CREATE ? "新授权" : "修改授权")
            behavior = AuditBehaviorFacts(kind: "tcc", path: securitySubject(tcc.identity), detail: change + " · " + tokenString(tcc.service) + " · " + right)
        } else { return nil }
    }
    let facts = processFacts(actor.map { UnsafePointer($0) } ?? UnsafePointer(msg.process), version: msg.version)
    return (facts, tree.resolve(facts), behavior)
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
    case ES_EVENT_TYPE_NOTIFY_CLONE:
        return AuditFileFacts(kind: "clone", path: tokenString(msg.event.clone.source.pointee.path), destination: joinedPath(msg.event.clone.target_dir, msg.event.clone.target_name), modified: nil)
    case ES_EVENT_TYPE_NOTIFY_COPYFILE:
        return AuditFileFacts(kind: "copyfile", path: tokenString(msg.event.copyfile.source.pointee.path), destination: copyfileDestination(msg.event.copyfile), modified: nil)
    case ES_EVENT_TYPE_NOTIFY_LINK:
        return AuditFileFacts(kind: "link", path: tokenString(msg.event.link.source.pointee.path), destination: joinedPath(msg.event.link.target_dir, msg.event.link.target_filename), modified: nil)
    case ES_EVENT_TYPE_NOTIFY_EXCHANGEDATA:
        return AuditFileFacts(kind: "exchangedata", path: tokenString(msg.event.exchangedata.file1.pointee.path), destination: tokenString(msg.event.exchangedata.file2.pointee.path), modified: nil)
    case ES_EVENT_TYPE_NOTIFY_TRUNCATE: return AuditFileFacts(kind: "truncate", path: tokenString(msg.event.truncate.target.pointee.path), destination: nil, modified: nil)
    default: return nil
    }
}

func protectionTarget(_ message: UnsafePointer<es_message_t>) -> (action: String, request: AuditProtectionRequest)? {
    let event = message.pointee.event
    switch message.pointee.event_type {
    case ES_EVENT_TYPE_AUTH_OPEN:
        // Kernel open flags: FWRITE marks any open that may modify; a read-only open is answered separately so
        // write-only locations (startup item folders) stay readable.
        let path = tokenString(event.open.file.pointee.path)
        return ("open", event.open.fflag & FWRITE == 0 ? .read([path]) : .files([path]))
    case ES_EVENT_TYPE_AUTH_CREATE: return ("create", .files([createPath(event.create)].compactMap { $0 }))
    case ES_EVENT_TYPE_AUTH_RENAME: return ("rename", .files([tokenString(event.rename.source.pointee.path), renameDestination(event.rename)].compactMap { $0 }))
    case ES_EVENT_TYPE_AUTH_LINK: return ("link", .files([tokenString(event.link.source.pointee.path), joinedPath(event.link.target_dir, event.link.target_filename)]))
    case ES_EVENT_TYPE_AUTH_CLONE: return ("clone", .files([tokenString(event.clone.source.pointee.path), joinedPath(event.clone.target_dir, event.clone.target_name)]))
    case ES_EVENT_TYPE_AUTH_COPYFILE: return ("copyfile", .files([tokenString(event.copyfile.source.pointee.path), copyfileDestination(event.copyfile)]))
    case ES_EVENT_TYPE_AUTH_EXCHANGEDATA: return ("exchangedata", .files([tokenString(event.exchangedata.file1.pointee.path), tokenString(event.exchangedata.file2.pointee.path)]))
    case ES_EVENT_TYPE_AUTH_UNLINK: return ("unlink", .files([tokenString(event.unlink.target.pointee.path)]))
    case ES_EVENT_TYPE_AUTH_TRUNCATE: return ("truncate", .files([tokenString(event.truncate.target.pointee.path)]))
    case ES_EVENT_TYPE_AUTH_EXEC:
        let executable = tokenString(event.exec.target.pointee.executable.pointee.path)
        if executable == AuditPreferenceCommand.executable, let exec = execEvent(message),
           let domain = AuditPreferenceCommand.mutatedDomain(execArguments(exec, limit: 8)) { return ("preferences", .preferences(domain)) }
        if AuditUpload.tools.contains(URL(fileURLWithPath: executable).lastPathComponent.lowercased()), let exec = execEvent(message),
           let upload = AuditUpload.parse(executable: executable, arguments: execArguments(exec, limit: 64),
                                          cwd: message.pointee.version >= 3 ? tokenString(event.exec.cwd.pointee.path) : nil) {
            return ("upload", .upload(upload))
        }
        return ("exec", .exec(executable))
    case ES_EVENT_TYPE_AUTH_UIPC_CONNECT: return ("uipc_connect", .socket(tokenString(event.uipc_connect.file.pointee.path)))
    case ES_EVENT_TYPE_AUTH_SIGNAL:
        // Signal 0 only probes whether the process exists.
        guard event.signal.sig != 0 else { return nil }
        return ("signal", .process(tokenString(event.signal.target.pointee.executable.pointee.path)))
    case ES_EVENT_TYPE_AUTH_PROC_SUSPEND_RESUME:
        guard let target = event.proc_suspend_resume.target, event.proc_suspend_resume.type != ES_PROC_SUSPEND_RESUME_TYPE_RESUME else { return nil }
        return ("proc_suspend_resume", .process(tokenString(target.pointee.executable.pointee.path)))
    case ES_EVENT_TYPE_AUTH_GET_TASK: return ("get_task", .process(tokenString(event.get_task.target.pointee.executable.pointee.path)))
    default: return nil
    }
}
/// The process a decision is about. `launchctl kill` and similar ask launchd to deliver the signal; from message
/// version 9 ES names the requesting process as the instigator.
func authActor(_ message: UnsafePointer<es_message_t>) -> UnsafePointer<es_process_t> {
    let msg = message.pointee
    if msg.event_type == ES_EVENT_TYPE_AUTH_SIGNAL, msg.version >= 9, let instigator = msg.event.signal.instigator { return UnsafePointer(instigator) }
    return UnsafePointer(msg.process)
}
/// The process a signal, suspension or task-port request is aimed at.
func authTargetProcess(_ message: UnsafePointer<es_message_t>) -> UnsafePointer<es_process_t>? {
    let event = message.pointee.event
    switch message.pointee.event_type {
    case ES_EVENT_TYPE_AUTH_SIGNAL: return UnsafePointer(event.signal.target)
    case ES_EVENT_TYPE_AUTH_PROC_SUSPEND_RESUME: return event.proc_suspend_resume.target.map { UnsafePointer($0) }
    case ES_EVENT_TYPE_AUTH_GET_TASK: return UnsafePointer(event.get_task.target)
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
    if let cwd = node.cwd, !cwd.isEmpty { event["cwd"] = cwd }
    guard let root = node.root else { return }
    event["aiRootPID"] = root.pid
    event["aiRootKey"] = root.id
    event["aiRootExecutable"] = root.executable
    event["aiRootEvidence"] = root.evidence
}
func auditPayload(_ message: UnsafePointer<es_message_t>, kind: String, path: String, destination: String?, modified: Bool? = nil,
                  facts: AuditProcessFacts, node: AuditProcessNode, detail: String? = nil) -> [String: Any] {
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
    if let detail { event["detail"] = detail }
    if let tty = facts.tty, !tty.isEmpty { event["tty"] = tty }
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
    // Parent is only known from message version 4; unknown parents are never treated as services.
    let systemService = facts.platformBinary == true && facts.parent?.pid == 1
    guard AuditFocus.keeps(kind: file.kind, path: file.path, modified: file.modified, sensitive: sensitive,
                           attributed: node.root != nil, systemService: systemService) else { return false }
    // write, truncate and modified-close of one file within the window are one modification, not three events.
    // Sensitive events are deduplicated too: the first access in the window is the fact, repeats add nothing.
    let repeatKind = ["write", "truncate", "close"].contains(file.kind) ? "modify" : file.kind
    return !repeats.isRepeat("\(facts.key.pid)|\(repeatKind)|\(file.path)", now: Date().timeIntervalSince1970)
}
/// Behaviour events repeat too (Claude Code reads its keychain item through several short-lived `security`
/// processes per request, an agent polls ssh-agent). Within an AI tree the root, not the PID, is the actor.
func auditBehaviorKeeps(_ behavior: AuditBehaviorFacts, facts: AuditProcessFacts, node: AuditProcessNode, repeats: AuditRepeatFilter) -> Bool {
    let actor = node.root?.id ?? "pid\(facts.key.pid)"
    return !repeats.isRepeat("\(actor)|\(behavior.kind)|\(behavior.path)|\(behavior.detail ?? "")", now: Date().timeIntervalSince1970)
}
/// Behaviour events of an AI tree: the exec of a notable command or of a downloaded file, or one of the subscribed
/// process actions. Returns nil for unrelated event types or for processes outside every AI tree.
func auditBehavior(_ message: UnsafePointer<es_message_t>, tree: AuditProcessTree, downloads: AuditDownloadTracker?) -> (facts: AuditProcessFacts, node: AuditProcessNode, behavior: AuditBehaviorFacts)? {
    let msg = message.pointee
    if msg.event_type == ES_EVENT_TYPE_NOTIFY_EXEC { return execBehavior(message, tree: tree, downloads: downloads) }
    if systemEventTypes.contains(msg.event_type) || versionedSystemEventTypes.contains(msg.event_type) { return auditSystemEvent(message, tree: tree) }
    guard behaviorEventTypes.contains(msg.event_type) else { return nil }
    let facts = processFacts(msg.process, version: msg.version)
    let node = tree.resolve(facts)
    guard node.root != nil, let behavior = auditBehaviorFacts(message, node: node, tree: tree, downloads: downloads) else { return nil }
    return (facts, node, behavior)
}
/// A listing of a credential folder by an AI tree. The client delivering READDIR only sees those folders.
func auditListing(_ message: UnsafePointer<es_message_t>, tree: AuditProcessTree) -> (facts: AuditProcessFacts, node: AuditProcessNode, behavior: AuditBehaviorFacts)? {
    let msg = message.pointee
    guard msg.event_type == ES_EVENT_TYPE_NOTIFY_READDIR else { return nil }
    let facts = processFacts(msg.process, version: msg.version)
    let node = tree.resolve(facts)
    guard node.root != nil else { return nil }
    return (facts, node, AuditBehaviorFacts(kind: "listing", path: tokenString(msg.event.readdir.target.pointee.path)))
}
/// Credential folders of every local account, as target prefixes for the READDIR client. The extension runs as
/// root and has no home directory of its own.
func credentialListingPrefixes() -> [String] {
    let users = (try? FileManager.default.contentsOfDirectory(atPath: "/Users")) ?? []
    let homes = users.filter { !$0.hasPrefix(".") && $0 != "Shared" && $0 != "Guest" }.map { "/Users/" + $0 }
    return homes.flatMap { home in
        AuditPathRules.credentialDirectories.flatMap { directory in ["", AuditProtectionPolicy.dataVolume].map { $0 + home + "/" + directory } }
    }
}
/// Subscribes the core set as one call and every optional type on its own: es_subscribe rejects a whole array
/// when any member is refused, and one refused type must not silence the rest. Returns the refused raw values,
/// or nil when the core subscription itself failed.
func subscribeAudit(_ client: OpaquePointer, fileEvents: Bool = true) -> [UInt32]? {
    var core = fileEvents ? auditEventTypes : lifecycleEventTypes
    guard es_subscribe(client, &core, UInt32(core.count)) == ES_RETURN_SUCCESS else { return nil }
    var refused: [UInt32] = []
    for type in behaviorEventTypes + systemEventTypes + versionedSystemEventTypes {
        var single = [type]
        if es_subscribe(client, &single, 1) != ES_RETURN_SUCCESS { refused.append(type.rawValue) }
    }
    return refused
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
let behaviorRepeats = AuditRepeatFilter(window: 60, capacity: 4096)
let downloads = AuditDownloadTracker()
tree.reset(baseline: AuditSystemProbe.baseline(), startedAt: AuditSystemProbe.now())
var client: OpaquePointer?
let result = es_new_client(&client) { _, message in
    let msg = message.pointee
    if msg.version >= 2 {
        let dropped = sequences.observe(type: msg.event_type.rawValue, sequence: msg.seq_num)
        if dropped > 0 { output.submit(["schemaVersion": 2, "kind": "kernel-events-dropped", "eventType": msg.event_type.rawValue, "count": dropped]) }
    }
    let lifecycle = applyLifecycle(message, to: tree)
    if let behavior = auditBehavior(message, tree: tree, downloads: downloads) {
        guard root == "/" || auditPathMatches(behavior.behavior.path, behavior.behavior.destination, root: root) else { return }
        guard auditBehaviorKeeps(behavior.behavior, facts: behavior.facts, node: behavior.node, repeats: behaviorRepeats) else { return }
        output.submit(auditPayload(message, kind: behavior.behavior.kind, path: behavior.behavior.path, destination: behavior.behavior.destination,
                                   facts: behavior.facts, node: behavior.node, detail: behavior.behavior.detail))
        return
    }
    if lifecycle { return }
    guard let file = auditFileFacts(message) else { return }
    let facts = processFacts(msg.process, version: msg.version)
    let node = tree.resolve(facts)
    trackDownload(file, facts: facts, node: node, downloads: downloads)
    guard root == "/" ? auditFocusKeeps(file, facts: facts, node: node, repeats: repeats) : auditPathMatches(file.path, file.destination, root: root) else { return }
    output.submit(auditPayload(message, kind: file.kind, path: file.path, destination: file.destination, modified: file.modified, facts: facts, node: node))
}
guard result == ES_NEW_CLIENT_RESULT_SUCCESS, let client else {
    fputs(auditClientFailure(result) + "\n", stderr); exit(1)
}
if var token = AuditSystemProbe.selfAuditToken() { _ = es_mute_process(client, &token) }
guard let refused = subscribeAudit(client) else {
    es_delete_client(client); fputs("Endpoint Security subscription failed.\n", stderr); exit(1)
}
if !refused.isEmpty { fputs("Optional event types refused by Endpoint Security: \(refused)\n", stderr) }
signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN)
let stopInterrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
let stopTerminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
for source in [stopInterrupt, stopTerminate] {
    source.setEventHandler { es_delete_client(client); exit(0) }
    source.resume()
}
dispatchMain()
