import Foundation
import Darwin

struct AnalyzedFile: Identifiable {
    let url: URL
    let size: Int64
    var id: String { url.path }
}

struct StorageCategory: Identifiable {
    let name: String
    let size: Int64
    let count: Int
    var id: String { name }
}


enum FilesystemPath {
    /// Resolve ancestors while keeping a changed leaf itself, including a new symlink.
    static func eventLocation(_ url: URL) -> URL {
        guard url.path != "/" else { return url }
        return canonical(url.deletingLastPathComponent()).appendingPathComponent(url.lastPathComponent)
    }

    static func canonical(_ url: URL) -> URL {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            missing.append(existing.lastPathComponent); existing.deleteLastPathComponent()
        }
        let resultPath: String
        if let resolved = realpath(existing.path, nil) {
            resultPath = String(cString: resolved); free(resolved)
        } else { resultPath = existing.resolvingSymlinksInPath().path }
        var result = URL(fileURLWithPath: resultPath)
        for component in missing.reversed() { result.appendPathComponent(component) }
        return result
    }
}

/// Path-only hints: never reads content or resolves a path against the current filesystem.
enum AuditPathRules {
    static func sensitiveReason(path: String, destination: String? = nil) -> String? {
        for candidate in [path, destination].compactMap({ $0 }) {
            let components = candidate.lowercased().split(separator: "/").map(String.init)
            let name = components.last ?? ""
            if components.contains(".ssh") || components.contains(".gnupg") { return "密钥目录" }
            if components.contains("keychains") { return "钥匙串目录" }
            if components.contains(".aws") || components.contains(".azure") || components.contains(".kube") ||
                components.contains(".docker") || zip(components, components.dropFirst()).contains(where: { $0 == ".config" && $1 == "gcloud" }) {
                return "云服务 / 容器凭据目录"
            }
            if [".git-credentials", ".netrc", ".npmrc", ".pypirc", "credentials", "id_rsa", "id_ed25519"].contains(name) ||
                name == ".env" || name.hasPrefix(".env.") { return "可能含凭据" }
            let browserRoot = candidate.lowercased()
            let browser = browserRoot.contains("/library/application support/google/chrome/") ||
                browserRoot.contains("/library/application support/microsoft edge/") ||
                browserRoot.contains("/library/application support/bravesoftware/brave-browser/") ||
                browserRoot.contains("/library/application support/firefox/profiles/") ||
                browserRoot.contains("/library/safari/") || browserRoot.contains("/library/cookies/")
            let databases = ["login data", "cookies", "cookies.binarycookies", "history", "history.db", "logins.json", "key4.db", "cookies.sqlite", "places.sqlite", "web data"]
            if browser && databases.contains(where: { name == $0 || name == $0 + "-wal" || name == $0 + "-shm" }) {
                return "浏览器登录 / 会话 / 历史数据"
            }
            if ["pem", "key", "p12", "pfx"].contains(URL(fileURLWithPath: candidate).pathExtension.lowercased()) { return "证书 / 私钥文件" }
        }
        return nil
    }
    /// Credential folders whose listing by an AI tree is reported even when no file inside is opened. Docker and
    /// Kubernetes folders are absent: their CLIs list them on every run (plugins, caches).
    static let credentialDirectories = [".ssh", ".gnupg", ".aws", ".azure", ".config/gcloud"]
    /// Process behaviour kinds reported by the extension carry their own reason; the path alone is not the signal.
    static let behaviorKinds: Set<String> = ["exec", "socket", "privilege", "signal", "inject", "dequarantine", "mount", "unmount", "launch-item", "launch-item-removed",
                                             "permission", "exec-downloaded", "listing", "authorization"]
    /// System-wide security timeline kinds; reported for every process, with AI attribution attached when known.
    static let securityKinds: Set<String> = ["privilege", "mount", "unmount", "kextload", "authentication", "login", "session", "screenshare", "ssh",
                                             "profile", "account", "malware", "gatekeeper", "tcc", "launch-item", "launch-item-removed", "authorization"]
    /// File events that change what is stored at a path; plain opens and closes are not modifications.
    static let modificationKinds: Set<String> = ["write", "create", "rename", "truncate", "clone", "copyfile", "link", "exchangedata"]
    /// Files that make code run later or change how tools behave: shell startup scripts, Git configuration and hooks,
    /// launchd folders. Opening them is routine (every shell reads .zshrc), so only modifications are flagged.
    static func persistenceReason(path: String) -> String? {
        let canonical = path.hasPrefix(AuditProtectionPolicy.dataVolume + "/") ? String(path.dropFirst(AuditProtectionPolicy.dataVolume.count)) : path
        let components = canonical.lowercased().split(separator: "/").map(String.init)
        guard let name = components.last else { return nil }
        let inHome = components.count == 3 && components[0] == "users"
        let shellFiles: Set<String> = [".zshrc", ".zprofile", ".zshenv", ".zlogin", ".zlogout", ".bashrc", ".bash_profile", ".bash_login", ".profile"]
        if inHome && shellFiles.contains(name) { return "Shell 启动脚本" }
        if components.suffix(3) == [".config", "fish", "config.fish"] { return "Shell 启动脚本" }
        if components.count == 3, components[0] == "private", components[1] == "etc", ["zshrc", "zprofile", "zshenv", "profile", "bashrc"].contains(name) { return "Shell 启动脚本" }
        if (inHome && name == ".gitconfig") || components.suffix(3) == [".config", "git", "config"] { return "Git 全局配置" }
        // `git init` and `git clone` write *.sample hooks, which never run.
        if components.count >= 3, components[components.count - 2] == "hooks", components[components.count - 3] == ".git", !name.hasSuffix(".sample") {
            return "Git 钩子（git 操作时自动执行）"
        }
        if components.contains("launchagents") || components.contains("launchdaemons") { return "启动项目录（开机自启）" }
        return nil
    }
    /// Removable disks, disk images and network shares are all mounted under /Volumes.
    static func externalVolume(path: String) -> Bool { path.hasPrefix("/Volumes/") }
    static func behaviorReason(kind: String, path: String) -> String? {
        switch kind {
        case "exec": return AuditNotableCommands.title(path)
        case "socket": return "凭据代理 / 容器 socket"
        case "privilege": return "提权"
        case "signal": return "干预其他进程"
        case "inject": return "调试 / 注入其他进程"
        case "dequarantine": return "移除隔离属性"
        case "mount": return "挂载卷"
        case "unmount": return nil
        case "launch-item": return "新增启动项（持久化）"
        case "launch-item-removed": return "移除启动项"
        case "kextload": return "加载内核扩展"
        case "screenshare": return "远程屏幕共享"
        case "ssh": return "SSH 远程登录"
        case "profile": return "描述文件变更"
        case "account": return "账户 / 用户组变更"
        case "malware": return "XProtect 恶意软件事件"
        case "gatekeeper": return "越过 Gatekeeper"
        case "tcc": return "隐私权限变更"
        case "permission": return "修改权限 / 属主"
        case "exec-downloaded": return "执行刚下载的文件"
        case "listing": return "列出凭据目录"
        case "authorization": return "请求管理员授权"
        case "tamper": return "试图关闭或篡改 AI Lock"
        default: return nil
        }
    }
}

/// Name heuristics only; a match is not code-signing authentication of an AI vendor.
enum AuditAIRules {
    static let keywords = ["chatgpt", "claude", "codex", "cursor", "windsurf", "ollama", "lm studio", "lmstudio", "copilot", "gemini", "trae"]
    static func matches(_ value: String) -> Bool {
        let lowered = value.lowercased()
        return keywords.contains { lowered.contains($0) }
    }
    /// Interpreters are identified by the script they run, not by the shared interpreter binary.
    static func isInterpreter(_ executable: String) -> Bool {
        let name = URL(fileURLWithPath: executable).lastPathComponent.lowercased()
        return ["node", "bun", "deno", "ruby"].contains(name) || name.hasPrefix("python")
    }
    /// Exact variable names that AI tools set for the commands they spawn. Names a user commonly
    /// exports themselves (CLAUDE_CONFIG_DIR, CODEX_HOME) are deliberately absent.
    static let environmentMarkers: Set<String> = ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID",
        "CURSOR_TRACE_ID", "CURSOR_AGENT", "CODEX_SANDBOX", "CODEX_SANDBOX_NETWORK_DISABLED", "GEMINI_CLI", "OPENCODE"]
    static func environmentMarker(name: String) -> Bool { environmentMarkers.contains(name) }
    static func evidence(executable: String, signingID: String, script: String?, environment: String? = nil) -> String? {
        if matches(executable) { return "executable" }
        if matches(signingID) { return "signingID" }
        if let script, matches(script) { return "script" }
        if environment != nil { return "environment" }
        return nil
    }
}

/// Commands worth recording whenever an AI process tree runs them, regardless of the protection mode.
/// Paths are the sealed system volume locations; the extension matches the exec target literally.
enum AuditNotableCommands {
    static let privilege = ["/usr/bin/sudo", "/usr/bin/su", "/usr/bin/dscl", "/usr/sbin/sysadminctl", "/usr/sbin/visudo"]
    static let credentials = ["/usr/bin/security", "/usr/bin/ssh-add"]
    static let systemConfiguration = ["/bin/launchctl", "/usr/bin/profiles", "/usr/sbin/spctl", "/usr/bin/tccutil", "/usr/sbin/nvram",
        "/usr/sbin/systemsetup", "/usr/bin/kmutil", "/usr/bin/csrutil", "/usr/bin/crontab"]
    static let automation = ["/usr/bin/osascript", "/usr/bin/xattr"]
    static let all: Set<String> = Set(privilege + credentials + systemConfiguration + automation)
    static func title(_ executable: String) -> String? {
        if privilege.contains(executable) { return "提权 / 账户命令" }
        if credentials.contains(executable) { return "钥匙串 / 密钥代理命令" }
        if systemConfiguration.contains(executable) { return "系统配置 / 持久化命令" }
        if automation.contains(executable) { return "自动化 / 属性修改命令" }
        return nil
    }
}

/// A UNIX socket that hands out credentials without exposing the key files. `name` is a file-name prefix
/// because launchd and gpg-agent append random directory names or suffixes.
struct AuditSocketRule: Codable, Equatable, Hashable {
    let prefix: String
    let name: String
    func matches(_ path: String) -> Bool {
        let path = path.hasPrefix(AuditProtectionPolicy.dataVolume + "/") ? String(path.dropFirst(AuditProtectionPolicy.dataVolume.count)) : path
        guard path.hasPrefix(prefix) else { return false }
        return name.isEmpty || URL(fileURLWithPath: path).lastPathComponent.hasPrefix(name)
    }
    /// Display form, also the key of remembered answers; `*` stands for the part launchd or the agent randomises.
    var pattern: String { name.isEmpty ? prefix : prefix.hasSuffix("/") ? prefix + name + "*" : prefix + "*/" + name }
    /// Sockets worth recording without a policy: key agents, Docker daemons and anything inside a sensitive
    /// folder. Every other UNIX socket (IDE IPC, mDNSResponder, notifyd) is routine and would flood the history.
    static func isCredentialSocket(_ path: String) -> Bool {
        let name = URL(fileURLWithPath: path).lastPathComponent
        if name == "Listeners" && path.contains("/com.apple.launchd.") { return true }
        if name.hasPrefix("S.gpg-agent") || name == "agent.sock" || name == "docker.sock" { return true }
        if path.hasSuffix("/var/run/docker.sock") || path.hasSuffix("/.orbstack/run/docker.sock") { return true }
        return AuditPathRules.sensitiveReason(path: path) != nil
    }
}

/// Process-tree attribution reported by the extension; absent for records from older extensions.
struct AuditAttribution: Codable, Equatable {
    let kind: String
    let rootPID: String?
    let rootKey: String?
    let rootExecutable: String?
    let evidence: String?
    let lineage: [String]
    init?(_ payload: [String: Any]) {
        guard let kind = payload["attribution"] as? String else { return nil }
        self.kind = kind
        rootPID = payload["aiRootPID"].map { String(describing: $0) }
        rootKey = payload["aiRootKey"] as? String
        rootExecutable = payload["aiRootExecutable"] as? String
        evidence = payload["aiRootEvidence"] as? String
        lineage = Array(((payload["lineage"] as? [String]) ?? []).prefix(10))
    }
}

/// Heuristic labels aid review; they do not prove application identity or content disclosure.
/// Derived labels are computed once: the activity page re-renders on every delivery and must not rescan paths.
struct FileAuditRecord: Identifiable, Codable {
    let id: UUID
    let date: Date
    let kind: String
    let operation: String
    let pid: String
    let executable: String
    let path: String
    let destination: String?
    let attribution: AuditAttribution?
    /// Protection decisions only: "denied" or "would-deny", and the ES action that was evaluated.
    let decision: String?
    let action: String?
    /// Short extension-supplied context for behaviour events (signal name, sudo target user, mounted device). Never arguments.
    let detail: String?
    /// "security" for system-wide timeline events that are not tied to the AI focus.
    let category: String?
    let processMetadata: [String: String]
    let application: String
    let isAI: Bool
    let sensitiveReason: String?
    private enum CodingKeys: String, CodingKey { case id, date, kind, operation, pid, executable, path, destination, attribution, decision, action, detail, category, processMetadata }
    static func applicationName(for executable: String) -> String {
        let parts = executable.split(separator: "/").map(String.init)
        if let app = parts.first(where: { $0.lowercased().hasSuffix(".app") }) { return String(app.dropLast(4)) }
        return URL(fileURLWithPath: executable).lastPathComponent
    }
    private static func isAI(attribution: AuditAttribution?, executable: String, signingID: String?) -> Bool {
        if let attribution { return attribution.rootKey != nil }
        return AuditAIRules.matches(executable + " " + (signingID ?? ""))
    }
    private static func reason(kind: String, action: String?, path: String, destination: String?, isAI: Bool) -> String? {
        if let reason = AuditPathRules.sensitiveReason(path: path, destination: destination)
            ?? AuditPathRules.behaviorReason(kind: kind == "auth" ? Self.behaviorKind(action) : kind, path: path) { return reason }
        guard isAI, AuditPathRules.modificationKinds.contains(kind) else { return nil }
        let paths = [path, destination].compactMap { $0 }
        if let persistence = paths.lazy.compactMap(AuditPathRules.persistenceReason).first { return persistence }
        return paths.contains(where: AuditPathRules.externalVolume) ? "写入外部卷 / 网络共享" : nil
    }
    /// AUTH actions aimed at AI Lock itself rather than at a file.
    static let tamperActions: Set<String> = ["signal", "proc_suspend_resume", "get_task", "preferences"]
    private static func behaviorKind(_ action: String?) -> String {
        switch action {
        case "exec": return "exec"
        case "uipc_connect": return "socket"
        case let action? where tamperActions.contains(action): return "tamper"
        default: return "auth"
        }
    }
    /// Behaviour events describe what a process did rather than which file it touched.
    var isBehavior: Bool {
        AuditPathRules.behaviorKinds.contains(kind) || (kind == "auth" && action.map { ["exec", "uipc_connect"].contains($0) || Self.tamperActions.contains($0) } == true)
    }
    var isSecurity: Bool { category == "security" || AuditPathRules.securityKinds.contains(kind) }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        date = try values.decode(Date.self, forKey: .date)
        kind = try values.decode(String.self, forKey: .kind)
        operation = try values.decode(String.self, forKey: .operation)
        pid = try values.decode(String.self, forKey: .pid)
        executable = try values.decode(String.self, forKey: .executable)
        path = try values.decode(String.self, forKey: .path)
        destination = try values.decodeIfPresent(String.self, forKey: .destination)
        attribution = try values.decodeIfPresent(AuditAttribution.self, forKey: .attribution)
        decision = try values.decodeIfPresent(String.self, forKey: .decision)
        action = try values.decodeIfPresent(String.self, forKey: .action)
        detail = try values.decodeIfPresent(String.self, forKey: .detail)
        category = try values.decodeIfPresent(String.self, forKey: .category)
        processMetadata = try values.decode([String: String].self, forKey: .processMetadata)
        application = Self.applicationName(for: executable)
        isAI = Self.isAI(attribution: attribution, executable: executable, signingID: processMetadata["signingID"])
        sensitiveReason = Self.reason(kind: kind, action: action, path: path, destination: destination, isAI: isAI)
    }
    var aiLabel: String? {
        guard isAI else { return nil }
        switch attribution?.kind {
        case nil: return "AI（推测）"
        case "self": return "AI 程序"
        default: return "AI 子进程"
        }
    }
    /// Chinese template plus arguments so the UI can localize it with L10n.format.
    var aiEvidenceParts: (template: String, arguments: [String]) {
        guard let attribution else {
            return (isAI ? "程序路径或签名标识匹配 AI 规则（推测）" : "未匹配 AI 规则；不能排除 AI 子进程", [])
        }
        let root = [attribution.rootExecutable.map(Self.applicationName) ?? "?", attribution.rootPID ?? "?"]
        switch attribution.kind {
        case "self" where attribution.evidence == "environment":
            return attribution.rootPID == pid ? ("程序环境带有 AI 工具为子进程设置的标记变量；这是启发式判断，不是签名认证", [])
                : ("程序环境带有 AI 工具的标记变量，并由 AI 进程 %{0}（PID %{1}）启动", root)
        case "self":
            return attribution.rootPID == pid ? ("程序本身匹配 AI 名称规则；规则按名称判断，不是签名认证", [])
                : ("程序本身匹配 AI 名称规则，并由 AI 进程 %{0}（PID %{1}）启动", root)
        case "descendant":
            return ("由 AI 进程 %{0}（PID %{1}）派生：%{2}。派生进程也可能来自用户在该应用中的手动操作", root + [attribution.lineage.joined(separator: " → ")])
        case "responsible":
            return ("系统记录的责任进程属于 AI 进程 %{0}（PID %{1}）", root)
        case "baseline":
            return ("审计开始前已运行；按开始时的父进程快照归属到 %{0}（PID %{1}），可靠性低于实时追踪", root)
        default:
            return ("已追踪进程启动与派生关系，未归属到 AI 进程树", [])
        }
    }
    var aiEvidence: String {
        let parts = aiEvidenceParts
        return parts.arguments.enumerated().reduce(parts.template) { $0.replacingOccurrences(of: "%{\($1.offset)}", with: $1.element) }
    }
    var actionTitle: String? {
        switch action {
        case "open": return "打开"
        case "create": return "创建"
        case "rename": return "重命名 / 移动"
        case "link": return "创建硬链接"
        case "clone": return "克隆"
        case "copyfile": return "复制"
        case "exchangedata": return "交换内容"
        case "unlink": return "删除"
        case "truncate": return "截断"
        case "exec": return "执行命令"
        case "uipc_connect": return "连接本机 socket"
        case "signal": return "向 AI Lock 发送信号"
        case "proc_suspend_resume": return "挂起 AI Lock"
        case "get_task": return "获取 AI Lock 任务端口"
        case "preferences": return "修改 AI Lock 偏好设置"
        default: return nil
        }
    }
    /// Answers in "ask" mode; "denied" and "would-deny" are the enforce and observe outcomes.
    static let promptDecisions: Set<String> = ["user-allowed", "user-denied", "timeout-allowed"]
    private var authExplanation: String {
        switch decision {
        case "user-allowed": return "询问模式：你允许了这次访问。若选择了在本会话中记住，同一 AI 进程对同一规则的后续访问不再询问。"
        case "user-denied": return "询问模式：你拒绝了这次访问，该程序收到“不允许操作”错误。若选择了在本会话中记住，同一 AI 进程对同一规则的后续访问直接拒绝。"
        case "timeout-allowed": return "询问模式：在系统规定的截止时间前没有得到回答，按设置放行并记录。截止时间由系统决定，过短时不弹出询问。"
        default: break
        }
        if let action, Self.tamperActions.contains(action) {
            return decision == "denied" ? "AI 进程树试图结束、挂起、调试 AI Lock 或修改其偏好设置，已按自我防护拒绝。" : "演练模式：AI 进程树试图结束、挂起、调试 AI Lock 或修改其偏好设置，按自我防护本应拒绝，实际已放行。"
        }
        if action == "exec" {
            return decision == "denied" ? "AI 进程树尝试执行受限命令，已按保护策略拒绝；该命令不会运行。" : "演练模式：AI 进程树执行了受限命令，按保护策略本应拒绝，实际已放行。"
        }
        if action == "uipc_connect" {
            return decision == "denied" ? "AI 进程树尝试连接凭据代理或容器 socket，已按保护策略拒绝。" : "演练模式：AI 进程树连接了凭据代理或容器 socket，按保护策略本应拒绝，实际已放行。"
        }
        return decision == "denied"
        ? "AI 进程树中的程序访问受保护的凭据位置，已按保护策略拒绝；该程序会收到“不允许操作”错误。拒绝不代表此前没有读取。"
        : "演练模式：此访问按保护策略本应被拒绝，实际已放行。"
    }
    var explanation: String {
        switch kind {
        case "open": return "系统报告文件被打开；不代表读取了正文，也不能证明上传。"
        case "write": return "系统报告写入事件；记录不包含写入内容。"
        case "close": return operation == "修改后关闭" ? "系统报告关闭时文件有修改。" : "关闭事件未报告修改；不能据此判断是否读取。"
        case "unlink": return "系统报告移除文件路径；历史记录不能恢复被删除的文件。"
        case "rename": return "系统报告重命名或移动；源路径和目标路径都参与敏感判断。"
        case "create": return "系统报告文件创建事件；记录不包含文件正文。"
        case "truncate": return "系统报告文件被截断；原有内容无法从记录恢复。"
        case "clone", "copyfile", "link", "exchangedata": return "系统报告按文件系统级复制、克隆、硬链接或交换内容；这些方式会绕过只看路径名的规则，源与目标都参与敏感判断。"
        case "exec": return "AI 进程树执行了值得注意的系统命令；记录只含命令路径和首个子命令，不含参数值。执行本身不代表恶意，需结合上下文核实。"
        case "socket": return "AI 进程树连接了凭据代理或容器守护进程的本机 socket。通过 ssh-agent、gpg-agent 使用密钥时不会读取密钥文件，这是绕开目录保护的常见路径。"
        case "privilege": return "系统报告提权相关事件（sudo、su 或切换到 root）。成功与否见详情；提权后的操作不再受普通用户权限限制。"
        case "signal": return "AI 进程树向进程树以外的进程发送了信号。结束或暂停他人进程可能是正常运维，也可能是干扰安全软件。"
        case "inject": return "AI 进程树获取了其他进程的任务端口、附加调试器或创建远程线程。这是读取或修改其他进程内存的前提，正常开发中多见于调试器。"
        case "dequarantine": return "AI 进程树移除了文件的隔离属性（com.apple.quarantine），该文件随后打开时将不再经过 Gatekeeper 检查。"
        case "mount": return "系统报告挂载了卷或磁盘映像；挂载来源见详情。由 AI 进程树发起时会带 AI 标签。"
        case "unmount": return "系统报告卷被卸载。"
        case "kextload": return "系统加载了内核扩展。现代 macOS 很少需要第三方内核扩展，新出现的标识符值得核实。"
        case "authentication": return "系统记录了一次身份认证（密码、Touch ID、智能卡或 Apple Watch 解锁）。失败的认证连续出现可能是撞密码。"
        case "login": return "登录窗口记录了用户登录或登出。"
        case "session": return "图形会话登录、登出、锁屏或解锁。"
        case "screenshare": return "有屏幕共享 / 远程管理会话接入或断开。接入来源见目标列；不认识的来源应立即核实。"
        case "ssh": return "sshd 记录了远程登录或登出。来源地址见目标列；失败的登录可能是扫描或暴力破解。"
        case "profile": return "安装、更新或移除了配置描述文件。描述文件可以改变系统策略、证书信任和网络设置。"
        case "account": return "目录服务记录了用户或用户组变更（创建、删除、改密、启停用、加入或移出用户组）。"
        case "malware": return "XProtect 检出或处置了恶意软件。路径为被检出的文件。"
        case "gatekeeper": return "用户在系统设置中越过 Gatekeeper，允许打开被拦下的软件。详情含签名身份；未签名软件风险更高。"
        case "tcc": return "隐私权限（摄像头、麦克风、完全磁盘访问、辅助功能等）被授予、修改或撤销。目标为获得权限的应用，详情含服务与结果。"
        case "launch-item": return "系统后台任务管理记录了新的启动项（LaunchAgent、LaunchDaemon 或登录项）。详情含类型与注册它的程序；这是软件常见的开机自启注册，也是持久化驻留的常用手法，请确认它来自你认识的应用。"
        case "launch-item-removed": return "系统后台任务管理记录了启动项被移除。通常来自卸载或用户在系统设置中关闭，也可能是程序清理自身痕迹。"
        case "permission": return "AI 进程树修改了文件权限、属主或 ACL：对象是凭据位置、刚下载的文件，或设置了 setuid / setgid 位，或把属主改为 root。给下载的文件加执行权限通常是运行它的前一步。"
        case "exec-downloaded": return "AI 进程树执行了同一进程树刚用下载工具（curl、wget、scp 等）写入的文件，详情含下载工具与是否加过执行权限。这是“下载后执行”的典型链路；自己编译后运行的程序不在此列。"
        case "listing": return "AI 进程树列出了凭据目录（如 ~/.ssh、~/.aws）的内容。只列目录不读取文件内容，但常是查找密钥的第一步；在用户目录中全盘搜索时也会经过这些目录。"
        case "authorization": return "有程序请求了需要用户认证的系统授权（例如管理员权限），系统会为此弹出密码或 Touch ID 对话框。详情含权限名称与是否授予。"
        case "auth": return authExplanation
        default: return "系统文件事件；需结合进程身份核实。"
        }
    }
    init?(_ payload: [String: Any]) {
        guard let kind = payload["kind"] as? String, let path = payload["path"] as? String,
              let executable = payload["executable"] as? String, let timestamp = payload["receivedAt"] as? Double else { return nil }
        self.id = (payload["eventID"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID(); self.kind = kind; self.path = path; self.executable = executable; self.date = Date(timeIntervalSince1970: timestamp)
        self.pid = String(describing: payload["pid"] ?? "?"); self.destination = payload["destinationPath"] as? String
        var metadata: [String: String] = [:]
        for key in ["pidVersion", "parentPID", "signingID", "teamID", "codeSigningFlags", "platformBinary", "openFlags", "cwd", "tty"] {
            if let value = payload[key] { metadata[key] = String(describing: value) }
        }
        self.processMetadata = metadata
        self.attribution = AuditAttribution(payload)
        self.decision = payload["decision"] as? String
        self.action = payload["authEvent"] as? String
        self.detail = (payload["detail"] as? String).map { String($0.prefix(160)) }
        self.category = payload["category"] as? String
        application = Self.applicationName(for: executable)
        isAI = Self.isAI(attribution: attribution, executable: executable, signingID: metadata["signingID"])
        sensitiveReason = Self.reason(kind: kind, action: action, path: path, destination: destination, isAI: isAI)
        switch kind {
        case "open": operation = "打开（可能读取）"
        case "close": operation = payload["modified"] as? Bool == true ? "修改后关闭" : "关闭（未报告修改）"
        case "create": operation = "创建事件"
        case "write": operation = "写入事件"
        case "unlink": operation = "删除"
        case "rename": operation = "重命名 / 移动"
        case "truncate": operation = "截断"
        case "clone": operation = "克隆"
        case "copyfile": operation = "文件系统复制"
        case "link": operation = "创建硬链接"
        case "exchangedata": operation = "交换内容"
        case "exec": operation = "执行命令"
        case "socket": operation = "连接本机 socket"
        case "privilege": operation = "提权"
        case "signal": operation = "发送信号"
        case "inject": operation = "调试 / 注入"
        case "dequarantine": operation = "移除隔离属性"
        case "mount": operation = "挂载"
        case "unmount": operation = "卸载卷"
        case "kextload": operation = "加载内核扩展"
        case "authentication": operation = "身份认证"
        case "login": operation = "登录 / 登出"
        case "session": operation = "会话"
        case "screenshare": operation = "屏幕共享"
        case "ssh": operation = "SSH"
        case "profile": operation = "描述文件"
        case "account": operation = "账户变更"
        case "malware": operation = "XProtect"
        case "gatekeeper": operation = "Gatekeeper 覆盖"
        case "tcc": operation = "隐私权限"
        case "launch-item": operation = "新增启动项"
        case "launch-item-removed": operation = "移除启动项"
        case "permission": operation = "修改权限"
        case "exec-downloaded": operation = "下载后执行"
        case "listing": operation = "列出目录"
        case "authorization": operation = "系统授权"
        case "auth":
            switch payload["decision"] as? String {
            case "denied": operation = "已拦截访问"
            case "user-allowed": operation = "询问：已允许"
            case "user-denied": operation = "询问：已拒绝"
            case "timeout-allowed": operation = "询问超时：已放行"
            default: operation = "演练：本应拦截"
            }
        default: operation = kind
        }
    }
}

/// One running process as described by the extension: libproc facts gathered as root plus whatever the
/// Endpoint Security process tree learned at exec time. `start` (microseconds since 1970) pairs with `pid`
/// to identify the instance; hosts must match both before trusting the row.
struct AuditProcessDescriptor: Codable, Equatable, Identifiable {
    var id: String { "\(pid)@\(start)" }
    let pid: Int32
    let parentPID: Int32
    let uid: UInt32
    let start: Int64
    let executable: String
    /// Leading arguments, each cut to a bounded length; absent when the process could not be inspected.
    var arguments: [String]? = nil
    var signingID: String? = nil
    var teamID: String? = nil
    var platformBinary: Bool? = nil
    var codeSigningFlags: UInt32? = nil
    /// "es" when learned from the exec event, "security" when read back from the running process, nil when unknown.
    var identitySource: String? = nil
    var attribution: String? = nil
    var aiRootPID: Int32? = nil
    var aiRootExecutable: String? = nil
    var lineage: [String]? = nil
    var cwd: String? = nil
    var tty: String? = nil
    var listeningPorts: [Int]? = nil
    var isUnsigned: Bool { identitySource != nil && (signingID ?? "").isEmpty && (teamID ?? "").isEmpty }
    /// CS_ADHOC = 0x2 in cs_blobs.h.
    var isAdHoc: Bool { (codeSigningFlags ?? 0) & 0x2 != 0 }
    var isAttributedToAI: Bool { aiRootPID != nil }
}

struct AuditProcessSnapshot: Codable, Equatable {
    let generatedAt: Double
    /// Listening ports are refreshed less often than the rest; nil when ports were not scanned at all.
    let portsScannedAt: Double?
    let processes: [AuditProcessDescriptor]
}

/// One socket of one process, from the extension's root-level libproc scan. Replaces `lsof` output on hosts
/// with the extension: complete across users, with full executable paths and AI attribution.
struct AuditConnectionDescriptor: Codable, Equatable {
    let pid: Int32
    let start: Int64
    let executable: String
    let protocolName: String
    let local: String
    /// "*" for unconnected UDP sockets and listening TCP sockets.
    let remote: String
    let state: String
    let descriptor: Int32
    var aiRootExecutable: String? = nil
    var attribution: String? = nil
}

struct AuditConnectionSnapshot: Codable, Equatable {
    let generatedAt: Double
    let connections: [AuditConnectionDescriptor]
}

/// A connection first observed for a process in an AI process tree. Sampled, so very short connections can be missed.
struct NetworkAuditRecord: Identifiable, Codable {
    let id: UUID
    let date: Date
    let pid: String
    let executable: String
    let protocolName: String
    let local: String
    let remote: String
    let state: String
    let rootKey: String?
    let rootPID: String?
    let rootExecutable: String?
    /// Already open when auditing started, so its start time is unknown.
    let preexisting: Bool
    var application: String { FileAuditRecord.applicationName(for: executable) }
    var isLoopback: Bool { remote.hasPrefix("127.") || remote.hasPrefix("[::1]") || remote.hasPrefix("[::ffff:127.") }
    init?(_ payload: [String: Any]) {
        guard payload["kind"] as? String == "network", let remote = payload["remote"] as? String,
              let executable = payload["executable"] as? String, let timestamp = payload["receivedAt"] as? Double else { return nil }
        id = (payload["eventID"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        date = Date(timeIntervalSince1970: timestamp)
        pid = String(describing: payload["pid"] ?? "?")
        self.executable = executable
        protocolName = payload["protocol"] as? String ?? "TCP"
        local = payload["local"] as? String ?? ""
        self.remote = remote
        state = payload["state"] as? String ?? ""
        rootKey = payload["aiRootKey"] as? String
        rootPID = payload["aiRootPID"].map { String(describing: $0) }
        rootExecutable = payload["aiRootExecutable"] as? String
        preexisting = payload["preexisting"] as? Bool ?? false
    }
}

/// Timing only: a later connection from the same AI process tree is not evidence that file content was sent.
enum AuditCorrelation {
    static let window: TimeInterval = 120
    static func networkAfter(_ record: FileAuditRecord, in network: [NetworkAuditRecord]) -> [NetworkAuditRecord] {
        guard let key = record.attribution?.rootKey else { return [] }
        let end = record.date.addingTimeInterval(window)
        return network.filter { !$0.preexisting && $0.rootKey == key && $0.date >= record.date && $0.date <= end }
            .sorted { $0.date < $1.date }
    }
    static func correlatedIDs(files: [FileAuditRecord], network: [NetworkAuditRecord]) -> Set<UUID> {
        var dates: [String: [Date]] = [:]
        for record in network where !record.preexisting {
            if let key = record.rootKey { dates[key, default: []].append(record.date) }
        }
        for key in dates.keys { dates[key]?.sort() }
        var result = Set<UUID>()
        for record in files {
            guard let key = record.attribution?.rootKey, let list = dates[key] else { continue }
            var low = 0, high = list.count
            while low < high { let middle = (low + high) / 2; if list[middle] < record.date { low = middle + 1 } else { high = middle } }
            if low < list.count, list[low] <= record.date.addingTimeInterval(window) { result.insert(record.id) }
        }
        return result
    }
}

enum AuditRetention {
    /// Newest-first input. Ordinary events give way first so sensitive and blocked accesses survive bursts.
    static func trim(_ events: [FileAuditRecord], limit: Int, now: Date = Date(), days: Double = 7) -> [FileAuditRecord] {
        let cutoff = now.addingTimeInterval(-days * 86400)
        var kept = events.filter { $0.date > cutoff }
        var excess = kept.count - limit
        guard excess > 0 else { return kept }
        var dropped = Set<Int>()
        for index in kept.indices.reversed() where excess > 0 && kept[index].kind != "auth" && kept[index].sensitiveReason == nil {
            dropped.insert(index); excess -= 1
        }
        kept = kept.enumerated().filter { !dropped.contains($0.offset) }.map(\.element)
        return Array(kept.prefix(limit))
    }
}

enum AuditProtectionMode: String, Codable, CaseIterable {
    case off, observe, ask, enforce
    var title: String {
        switch self {
        case .off: return "不保护"
        case .observe: return "演练（只记录）"
        case .ask: return "询问"
        case .enforce: return "拦截"
        }
    }
}

enum AuditProtectedCategory: String, Codable, CaseIterable, Identifiable {
    case ssh, cloud, gitCredentials, gpg, containers, packageTokens, launchItems
    case agentSockets, dockerSocket
    case privilegeCommands, credentialCommands, systemConfigurationCommands, automationCommands
    case selfProtection
    enum Kind: String, CaseIterable { case location, socket, command, tamper
        var title: String {
            switch self {
            case .location: return "受保护位置"
            case .socket: return "凭据代理与容器 socket"
            case .command: return "受限命令"
            case .tamper: return "AI Lock 自身"
            }
        }
    }
    var id: String { rawValue }
    var kind: Kind {
        switch self {
        case .ssh, .cloud, .gitCredentials, .gpg, .containers, .packageTokens, .launchItems: return .location
        case .agentSockets, .dockerSocket: return .socket
        case .privilegeCommands, .credentialCommands, .systemConfigurationCommands, .automationCommands: return .command
        case .selfProtection: return .tamper
        }
    }
    var title: String {
        switch self {
        case .ssh: return "SSH 密钥目录（~/.ssh）"
        case .cloud: return "云服务凭据（AWS / Azure / GCloud）"
        case .gitCredentials: return "Git 与网络凭据文件（.git-credentials / .netrc）"
        case .gpg: return "GPG 密钥目录（~/.gnupg）"
        case .containers: return "容器与集群凭据（Docker / Kubernetes）"
        case .packageTokens: return "包管理器令牌（.npmrc / .pypirc）"
        case .launchItems: return "启动项目录（LaunchAgents / LaunchDaemons，只限写入）"
        case .agentSockets: return "密钥代理 socket（ssh-agent / gpg-agent / 1Password）"
        case .dockerSocket: return "Docker 守护进程 socket（等同 root 权限）"
        case .privilegeCommands: return "提权与账户命令（sudo / su / dscl / sysadminctl）"
        case .credentialCommands: return "钥匙串与密钥代理命令（security / ssh-add）"
        case .systemConfigurationCommands: return "系统配置与持久化命令（launchctl / profiles / spctl / tccutil / crontab…）"
        case .automationCommands: return "自动化与属性命令（osascript / xattr）"
        case .selfProtection: return "防止 AI 结束或篡改 AI Lock"
        }
    }
    /// Commands that AI tools legitimately run for themselves (Claude Code stores its login in the keychain via
    /// `security`; agents commonly call launchctl and osascript) stay off until the user opts in. Self-protection is
    /// off because deploying or restarting AI Lock from an AI tool is exactly what it refuses.
    var enabledByDefault: Bool { [.ssh, .cloud, .gitCredentials, .launchItems, .agentSockets, .privilegeCommands].contains(self) }
    var note: String? {
        switch self {
        case .launchItems: return "AI 仍可读取和列出启动项配置；拒绝的是创建、改写、重命名或删除，即植入开机自启的常见手法。"
        case .agentSockets: return "ssh 默认在例外列表中，因此 AI 发起的 git push 仍可通过代理认证；拦截的是 AI 直接连接代理（如 ssh-add -l）。"
        case .dockerSocket: return "开启拦截后 AI 进程树无法使用 docker 命令。"
        case .credentialCommands: return "Claude Code 等工具自身也用 security 读写登录凭据；开启拦截可能影响其登录。"
        case .systemConfigurationCommands: return "包含 launchctl / profiles / spctl / tccutil / nvram / systemsetup / kmutil / csrutil / crontab。"
        case .selfProtection: return "阻止 AI 进程树结束、挂起或调试 AI Lock 与审计扩展，改写应用包、历史数据和偏好设置。在 AI 工具中部署或重启 AI Lock 前请先取消此项；用 AppleScript 让应用退出不在拦截范围内。"
        default: return nil
        }
    }
    /// `appBundle` is the running host bundle, so a development build protects itself rather than /Applications.
    func targets(home: String, appBundle: String = "/Applications/AILock.app") -> AuditProtectionTargets {
        switch self {
        case .ssh: return AuditProtectionTargets(directories: [home + "/.ssh"])
        case .cloud: return AuditProtectionTargets(directories: [home + "/.aws", home + "/.azure", home + "/.config/gcloud"])
        case .gitCredentials: return AuditProtectionTargets(files: [home + "/.git-credentials", home + "/.netrc"])
        case .gpg: return AuditProtectionTargets(directories: [home + "/.gnupg"])
        case .containers: return AuditProtectionTargets(directories: [home + "/.docker", home + "/.kube"])
        case .packageTokens: return AuditProtectionTargets(files: [home + "/.npmrc", home + "/.pypirc"])
        case .launchItems: return AuditProtectionTargets(writeDirectories: [home + "/Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons"])
        case .agentSockets:
            // launchd publishes ssh-agent under a random per-session directory; the name is stable.
            return AuditProtectionTargets(sockets: [
                AuditSocketRule(prefix: "/private/var/run/com.apple.launchd.", name: "Listeners"),
                AuditSocketRule(prefix: "/private/tmp/com.apple.launchd.", name: "Listeners"),
                AuditSocketRule(prefix: home + "/.gnupg/", name: "S.gpg-agent"),
                AuditSocketRule(prefix: "/private/var/run/user/", name: "S.gpg-agent"),
                AuditSocketRule(prefix: home + "/Library/Group Containers/2BUA8C4S2C.com.1password/t/", name: "agent.sock"),
                AuditSocketRule(prefix: home + "/.1password/", name: "agent.sock")
            ])
        case .dockerSocket:
            return AuditProtectionTargets(sockets: [
                AuditSocketRule(prefix: "/private/var/run/docker.sock", name: ""),
                AuditSocketRule(prefix: home + "/.docker/run/", name: "docker.sock"),
                AuditSocketRule(prefix: home + "/.colima/", name: "docker.sock"),
                AuditSocketRule(prefix: home + "/.orbstack/run/", name: "docker.sock"),
                AuditSocketRule(prefix: home + "/.rd/", name: "docker.sock")
            ])
        case .privilegeCommands: return AuditProtectionTargets(executables: AuditNotableCommands.privilege)
        case .credentialCommands: return AuditProtectionTargets(executables: AuditNotableCommands.credentials)
        case .systemConfigurationCommands: return AuditProtectionTargets(executables: AuditNotableCommands.systemConfiguration)
        case .automationCommands: return AuditProtectionTargets(executables: AuditNotableCommands.automation)
        case .selfProtection:
            // The preference file is written by cfprefsd on behalf of `defaults`, so the command line is guarded too.
            // The agent-hook database is written by AI Lock's hook helper, which runs inside the AI tree by design.
            let data = home + "/Library/Application Support/AILock"
            return AuditProtectionTargets(files: [home + "/Library/Preferences/" + AuditPreferenceCommand.hostDomain + ".plist"],
                                          writeDirectories: [appBundle, data],
                                          writeExemptions: [data + "/agent-hook-history.sqlite3"],
                                          processes: [appBundle + "/Contents/MacOS/AILock"],
                                          preferenceDomains: [AuditPreferenceCommand.hostDomain, "AILock"])
        }
    }
}

struct AuditProtectionTargets {
    var directories: [String] = []
    var files: [String] = []
    /// Reading stays allowed; creating, rewriting, renaming, linking into or deleting is restricted.
    var writeDirectories: [String] = []
    /// Path prefixes inside write-only directories that stay writable (a database and its -wal / -shm siblings).
    var writeExemptions: [String] = []
    var sockets: [AuditSocketRule] = []
    var executables: [String] = []
    /// Executables of processes that must not be signalled, suspended or inspected.
    var processes: [String] = []
    var preferenceDomains: [String] = []
}

/// Host-side settings; the extension only receives the expanded AuditProtectionPolicy.
struct AuditProtectionSettings: Codable, Equatable {
    var mode: AuditProtectionMode = .off
    var categories: [AuditProtectedCategory] = AuditProtectedCategory.allCases.filter(\.enabledByDefault)
    var exceptions: [String] = ["/usr/bin/ssh"]
    func policy(home: String, appBundle: String = "/Applications/AILock.app") -> AuditProtectionPolicy {
        let selected = AuditProtectedCategory.allCases.filter(categories.contains).map { $0.targets(home: home, appBundle: appBundle) }
        return AuditProtectionPolicy(mode: mode, directories: selected.flatMap(\.directories), files: selected.flatMap(\.files), exceptions: exceptions,
                                     sockets: selected.flatMap(\.sockets), executables: selected.flatMap(\.executables),
                                     writeDirectories: selected.flatMap(\.writeDirectories), writeExemptions: selected.flatMap(\.writeExemptions),
                                     processes: selected.flatMap(\.processes), preferenceDomains: selected.flatMap(\.preferenceDomains))
    }
}

enum AuditProtectionDecision: Equatable { case allow, observe, ask, deny }

/// What an AUTH event asks permission for: a read-only open, any other file access (write, create, rename,
/// link, clone, copy, delete, truncate), the program about to be executed, the socket being connected, a signal,
/// suspension or task-port request aimed at a process (named by its executable), or a `defaults` change of a domain.
enum AuditProtectionRequest: Equatable {
    case read([String])
    case files([String])
    case exec(String)
    case socket(String)
    case process(String)
    case preferences(String)
    var paths: [String] {
        switch self {
        case .read(let paths), .files(let paths): return paths
        case .exec(let path), .socket(let path), .process(let path), .preferences(let path): return [path]
        }
    }
}

/// `defaults` changes preferences through cfprefsd, so the preference file is written by cfprefsd rather than by
/// the process that asked for the change; only the command line names the domain.
enum AuditPreferenceCommand {
    static let executable = "/usr/bin/defaults"
    static let hostDomain = "com.laogu.ailock"
    private static let mutatingVerbs: Set<String> = ["write", "delete", "rename", "import"]
    /// `defaults [-currentHost | -host name] verb (domain | -app name | path.plist) …` → the domain or app name a
    /// mutating invocation targets; nil for reads and for command lines that cannot be parsed.
    static func mutatedDomain(_ arguments: [String]) -> String? {
        var index = 1
        while index < arguments.count, arguments[index].hasPrefix("-") { index += arguments[index] == "-host" ? 2 : 1 }
        guard index + 1 < arguments.count, mutatingVerbs.contains(arguments[index]) else { return nil }
        let target = arguments[index + 1]
        if target == "-app" {
            guard index + 2 < arguments.count else { return nil }
            let name = URL(fileURLWithPath: arguments[index + 2]).lastPathComponent
            return name.lowercased().hasSuffix(".app") ? String(name.dropLast(4)) : name
        }
        if target == "-g" || target == "-globalDomain" { return "NSGlobalDomain" }
        guard target.contains("/") else { return target }
        let file = URL(fileURLWithPath: target).lastPathComponent
        return file.hasSuffix(".plist") ? String(file.dropLast(6)) : file
    }
}

struct AuditProtectionPolicy: Codable, Equatable {
    var mode: AuditProtectionMode
    var directories: [String]
    var files: [String]
    var exceptions: [String]
    var sockets: [AuditSocketRule] = []
    var executables: [String] = []
    var writeDirectories: [String] = []
    var writeExemptions: [String] = []
    var processes: [String] = []
    var preferenceDomains: [String] = []
    struct Invalid: LocalizedError { let errorDescription: String? }
    private enum CodingKeys: String, CodingKey { case mode, directories, files, exceptions, sockets, executables, writeDirectories, writeExemptions, processes, preferenceDomains }
    init(mode: AuditProtectionMode, directories: [String], files: [String], exceptions: [String], sockets: [AuditSocketRule] = [], executables: [String] = [],
         writeDirectories: [String] = [], writeExemptions: [String] = [], processes: [String] = [], preferenceDomains: [String] = []) {
        self.mode = mode; self.directories = directories; self.files = files; self.exceptions = exceptions
        self.sockets = sockets; self.executables = executables; self.writeDirectories = writeDirectories; self.writeExemptions = writeExemptions
        self.processes = processes; self.preferenceDomains = preferenceDomains
    }
    /// Policies from an older host omit the socket, command, write-only and self-protection rules; they must still decode.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = try values.decode(AuditProtectionMode.self, forKey: .mode)
        directories = try values.decode([String].self, forKey: .directories)
        files = try values.decode([String].self, forKey: .files)
        exceptions = try values.decode([String].self, forKey: .exceptions)
        sockets = try values.decodeIfPresent([AuditSocketRule].self, forKey: .sockets) ?? []
        executables = try values.decodeIfPresent([String].self, forKey: .executables) ?? []
        writeDirectories = try values.decodeIfPresent([String].self, forKey: .writeDirectories) ?? []
        writeExemptions = try values.decodeIfPresent([String].self, forKey: .writeExemptions) ?? []
        processes = try values.decodeIfPresent([String].self, forKey: .processes) ?? []
        preferenceDomains = try values.decodeIfPresent([String].self, forKey: .preferenceDomains) ?? []
    }
    /// Shallow roots are rejected: every open under a protected prefix waits for an AUTH decision.
    func validated() throws -> AuditProtectionPolicy {
        func valid(_ path: String, depth: Int) -> Bool {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            return path.hasPrefix("/") && path.utf8.count <= 1024 && !path.contains("\0") && parts.count >= depth
                && !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
        }
        guard directories.count <= 32, files.count <= 32, exceptions.count <= 64, sockets.count <= 32, executables.count <= 64, writeDirectories.count <= 32,
              writeExemptions.count <= 16, processes.count <= 8, preferenceDomains.count <= 8 else {
            throw Invalid(errorDescription: "保护规则数量超过上限")
        }
        guard (directories + files).allSatisfy({ valid($0, depth: 3) }) else { throw Invalid(errorDescription: "受保护位置必须是用户目录下的绝对路径") }
        // /Library/LaunchAgents is two levels deep; its opens are rare enough that a shallower root is acceptable.
        guard writeDirectories.allSatisfy({ valid($0, depth: 2) }) else { throw Invalid(errorDescription: "受保护位置必须是用户目录下的绝对路径") }
        guard writeExemptions.allSatisfy({ valid($0, depth: 3) }) else { throw Invalid(errorDescription: "受保护位置必须是用户目录下的绝对路径") }
        guard exceptions.allSatisfy({ valid($0, depth: 2) }) else { throw Invalid(errorDescription: "例外程序必须是绝对路径") }
        guard executables.allSatisfy({ valid($0, depth: 2) }) else { throw Invalid(errorDescription: "受限命令必须是绝对路径") }
        guard processes.allSatisfy({ valid($0, depth: 2) }) else { throw Invalid(errorDescription: "受保护进程必须是绝对路径") }
        let domainCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_ ")
        guard preferenceDomains.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 255 && $0.unicodeScalars.allSatisfy(domainCharacters.contains) }) else {
            throw Invalid(errorDescription: "偏好设置域名无效")
        }
        // Socket prefixes may end inside a file name (launchd.<random>), so only the leading directories are checked.
        guard sockets.allSatisfy({ rule in
            guard rule.prefix.hasPrefix("/"), rule.prefix.utf8.count <= 1024, !rule.prefix.contains("\0"), !rule.name.contains("/"), !rule.name.contains("\0"),
                  let slash = rule.prefix.lastIndex(of: "/") else { return false }
            let directory = rule.prefix.hasSuffix("/") ? String(rule.prefix.dropLast()) : String(rule.prefix[..<slash])
            return valid(directory, depth: 2)
        }) else { throw Invalid(errorDescription: "socket 规则必须是绝对路径前缀") }
        guard mode == .off || !(directories.isEmpty && files.isEmpty && sockets.isEmpty && executables.isEmpty && writeDirectories.isEmpty
                                && processes.isEmpty && preferenceDomains.isEmpty) else {
            throw Invalid(errorDescription: "请至少选择一类受保护位置")
        }
        return self
    }
    /// Paths under /Users may also be reported through the Data volume firmlink.
    static let dataVolume = "/System/Volumes/Data"
    private static func canonical(_ path: String) -> String {
        path.hasPrefix(dataVolume + "/") ? String(path.dropFirst(dataVolume.count)) : path
    }
    private func readRule(_ path: String) -> String? {
        let path = Self.canonical(path)
        return files.contains(path) ? path : directories.first { path.hasPrefix($0 + "/") }
    }
    private func writeRule(_ path: String) -> String? {
        let path = Self.canonical(path)
        guard !writeExemptions.contains(where: { path.hasPrefix($0) }) else { return nil }
        return writeDirectories.first { path.hasPrefix($0 + "/") }
    }
    func protects(_ path: String) -> Bool { readRule(path) != nil }
    func protectsWrites(_ path: String) -> Bool { writeRule(path) != nil }
    func restricts(socket path: String) -> Bool { rule(for: .socket(path)) != nil }
    func restricts(executable path: String) -> Bool { executables.contains(path) }
    /// The configured rule a request falls under, or nil when none applies. It is what the user is asked about in
    /// "ask" mode and the key a remembered answer is stored under.
    func rule(for request: AuditProtectionRequest) -> String? {
        switch request {
        case .read(let paths): return paths.lazy.compactMap(readRule).first
        case .files(let paths): return paths.lazy.compactMap { readRule($0) ?? writeRule($0) }.first
        case .exec(let target): return executables.contains(target) ? target : nil
        case .socket(let path): return sockets.first { $0.matches(path) }?.pattern ?? readRule(path)
        case .process(let path): let path = Self.canonical(path); return processes.contains(path) ? path : nil
        case .preferences(let domain): return preferenceDomains.first { $0.caseInsensitiveCompare(domain) == .orderedSame }
        }
    }
    func decision(paths: [String], executable: String, attributedToAI: Bool) -> AuditProtectionDecision {
        decision(.files(paths), executable: executable, attributedToAI: attributedToAI)
    }
    func decision(_ request: AuditProtectionRequest, executable: String, attributedToAI: Bool) -> AuditProtectionDecision {
        guard mode != .off, attributedToAI, !exceptions.contains(executable), rule(for: request) != nil else { return .allow }
        switch mode {
        case .enforce: return .deny
        case .ask: return .ask
        case .observe, .off: return .observe
        }
    }
}

/// A protected access waiting for the user's answer in "ask" mode, as announced by the extension.
struct AuditPrompt: Identifiable, Equatable {
    let id: String
    /// The extension answers on its own shortly after this; the panel counts down to it.
    let respondBy: Date
    let application: String
    let executable: String
    let path: String
    let destination: String?
    let action: String
    let rule: String
    let lineage: [String]
    init?(_ payload: [String: Any]) {
        guard payload["kind"] as? String == "auth-prompt", let id = payload["promptID"] as? String, let respondBy = payload["respondBy"] as? Double,
              let record = FileAuditRecord(payload.merging(["kind": "auth"]) { $1 }) else { return nil }
        self.id = id
        self.respondBy = Date(timeIntervalSince1970: respondBy)
        application = record.attribution?.rootExecutable.map(FileAuditRecord.applicationName) ?? record.application
        executable = record.executable
        path = record.path
        destination = record.destination
        action = record.actionTitle ?? record.kind
        rule = payload["rule"] as? String ?? record.path
        lineage = record.attribution?.lineage ?? []
    }
}
