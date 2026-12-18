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
    static func evidence(executable: String, signingID: String, script: String?) -> String? {
        if matches(executable) { return "executable" }
        if matches(signingID) { return "signingID" }
        if let script, matches(script) { return "script" }
        return nil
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
    let processMetadata: [String: String]
    let application: String
    let isAI: Bool
    let sensitiveReason: String?
    private enum CodingKeys: String, CodingKey { case id, date, kind, operation, pid, executable, path, destination, attribution, decision, action, processMetadata }
    static func applicationName(for executable: String) -> String {
        let parts = executable.split(separator: "/").map(String.init)
        if let app = parts.first(where: { $0.lowercased().hasSuffix(".app") }) { return String(app.dropLast(4)) }
        return URL(fileURLWithPath: executable).lastPathComponent
    }
    private static func isAI(attribution: AuditAttribution?, executable: String, signingID: String?) -> Bool {
        if let attribution { return attribution.rootKey != nil }
        return AuditAIRules.matches(executable + " " + (signingID ?? ""))
    }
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
        processMetadata = try values.decode([String: String].self, forKey: .processMetadata)
        application = Self.applicationName(for: executable)
        isAI = Self.isAI(attribution: attribution, executable: executable, signingID: processMetadata["signingID"])
        sensitiveReason = AuditPathRules.sensitiveReason(path: path, destination: destination)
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
        default: return nil
        }
    }
    var explanation: String {
        switch kind {
        case "open": return "系统报告文件被打开；不代表读取了正文，也不能证明上传。"
        case "write": return "系统报告写入事件；记录不包含写入内容。"
        case "close": return operation == "修改后关闭" ? "系统报告关闭时文件有修改。" : "关闭事件未报告修改；不能据此判断是否读取。"
        case "unlink": return "系统报告移除文件路径；历史记录不能恢复被删除的文件。"
        case "rename": return "系统报告重命名或移动；源路径和目标路径都参与敏感判断。"
        case "create": return "系统报告文件创建事件；记录不包含文件正文。"
        case "auth": return decision == "denied"
            ? "AI 进程树中的程序访问受保护的凭据位置，已按保护策略拒绝；该程序会收到“不允许操作”错误。拒绝不代表此前没有读取。"
            : "演练模式：此访问按保护策略本应被拒绝，实际已放行。"
        default: return "系统文件事件；需结合进程身份核实。"
        }
    }
    init?(_ payload: [String: Any]) {
        guard let kind = payload["kind"] as? String, let path = payload["path"] as? String,
              let executable = payload["executable"] as? String, let timestamp = payload["receivedAt"] as? Double else { return nil }
        self.id = (payload["eventID"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID(); self.kind = kind; self.path = path; self.executable = executable; self.date = Date(timeIntervalSince1970: timestamp)
        self.pid = String(describing: payload["pid"] ?? "?"); self.destination = payload["destinationPath"] as? String
        var metadata: [String: String] = [:]
        for key in ["pidVersion", "parentPID", "signingID", "teamID", "codeSigningFlags", "platformBinary", "openFlags"] {
            if let value = payload[key] { metadata[key] = String(describing: value) }
        }
        self.processMetadata = metadata
        self.attribution = AuditAttribution(payload)
        self.decision = payload["decision"] as? String
        self.action = payload["authEvent"] as? String
        application = Self.applicationName(for: executable)
        isAI = Self.isAI(attribution: attribution, executable: executable, signingID: metadata["signingID"])
        sensitiveReason = AuditPathRules.sensitiveReason(path: path, destination: destination)
        switch kind {
        case "open": operation = "打开（可能读取）"
        case "close": operation = payload["modified"] as? Bool == true ? "修改后关闭" : "关闭（未报告修改）"
        case "create": operation = "创建事件"
        case "write": operation = "写入事件"
        case "unlink": operation = "删除"
        case "rename": operation = "重命名 / 移动"
        case "auth": operation = payload["decision"] as? String == "denied" ? "已拦截访问" : "演练：本应拦截"
        default: operation = kind
        }
    }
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
    case off, observe, enforce
    var title: String {
        switch self {
        case .off: return "不保护"
        case .observe: return "演练（只记录）"
        case .enforce: return "拦截"
        }
    }
}

enum AuditProtectedCategory: String, Codable, CaseIterable, Identifiable {
    case ssh, cloud, gitCredentials, gpg, containers, packageTokens
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ssh: return "SSH 密钥目录（~/.ssh）"
        case .cloud: return "云服务凭据（AWS / Azure / GCloud）"
        case .gitCredentials: return "Git 与网络凭据文件（.git-credentials / .netrc）"
        case .gpg: return "GPG 密钥目录（~/.gnupg）"
        case .containers: return "容器与集群凭据（Docker / Kubernetes）"
        case .packageTokens: return "包管理器令牌（.npmrc / .pypirc）"
        }
    }
    var enabledByDefault: Bool { [.ssh, .cloud, .gitCredentials].contains(self) }
    func targets(home: String) -> (directories: [String], files: [String]) {
        switch self {
        case .ssh: return ([home + "/.ssh"], [])
        case .cloud: return ([home + "/.aws", home + "/.azure", home + "/.config/gcloud"], [])
        case .gitCredentials: return ([], [home + "/.git-credentials", home + "/.netrc"])
        case .gpg: return ([home + "/.gnupg"], [])
        case .containers: return ([home + "/.docker", home + "/.kube"], [])
        case .packageTokens: return ([], [home + "/.npmrc", home + "/.pypirc"])
        }
    }
}

/// Host-side settings; the extension only receives the expanded AuditProtectionPolicy.
struct AuditProtectionSettings: Codable, Equatable {
    var mode: AuditProtectionMode = .off
    var categories: [AuditProtectedCategory] = AuditProtectedCategory.allCases.filter(\.enabledByDefault)
    var exceptions: [String] = ["/usr/bin/ssh"]
    func policy(home: String) -> AuditProtectionPolicy {
        let selected = AuditProtectedCategory.allCases.filter(categories.contains).map { $0.targets(home: home) }
        return AuditProtectionPolicy(mode: mode, directories: selected.flatMap(\.directories), files: selected.flatMap(\.files), exceptions: exceptions)
    }
}

enum AuditProtectionDecision: Equatable { case allow, observe, deny }

struct AuditProtectionPolicy: Codable, Equatable {
    var mode: AuditProtectionMode
    var directories: [String]
    var files: [String]
    var exceptions: [String]
    struct Invalid: LocalizedError { let errorDescription: String? }
    /// Shallow roots are rejected: every open under a protected prefix waits for an AUTH decision.
    func validated() throws -> AuditProtectionPolicy {
        func valid(_ path: String, depth: Int) -> Bool {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            return path.hasPrefix("/") && path.utf8.count <= 1024 && !path.contains("\0") && parts.count >= depth
                && !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
        }
        guard directories.count <= 32, files.count <= 32, exceptions.count <= 64 else { throw Invalid(errorDescription: "保护规则数量超过上限") }
        guard (directories + files).allSatisfy({ valid($0, depth: 3) }) else { throw Invalid(errorDescription: "受保护位置必须是用户目录下的绝对路径") }
        guard exceptions.allSatisfy({ valid($0, depth: 2) }) else { throw Invalid(errorDescription: "例外程序必须是绝对路径") }
        guard mode == .off || !(directories.isEmpty && files.isEmpty) else { throw Invalid(errorDescription: "请至少选择一类受保护位置") }
        return self
    }
    /// Paths under /Users may also be reported through the Data volume firmlink.
    static let dataVolume = "/System/Volumes/Data"
    func protects(_ path: String) -> Bool {
        let path = path.hasPrefix(Self.dataVolume + "/") ? String(path.dropFirst(Self.dataVolume.count)) : path
        return files.contains(path) || directories.contains { path.hasPrefix($0 + "/") }
    }
    func decision(paths: [String], executable: String, attributedToAI: Bool) -> AuditProtectionDecision {
        guard mode != .off, attributedToAI, paths.contains(where: protects), !exceptions.contains(executable) else { return .allow }
        return mode == .enforce ? .deny : .observe
    }
}
