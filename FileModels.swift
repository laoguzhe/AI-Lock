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
            // Files shipped inside an app (an updater unpacking a new Devin.app, bundled certificates) are the vendor's, not the user's.
            if zip(components, components.dropFirst()).contains(where: { $0.hasSuffix(".app") && $1 == "contents" }) { continue }
            let name = components.last ?? ""
            if components.contains(".ssh") || components.contains(".gnupg") { return "密钥目录" }
            if components.contains("keychains") { return "钥匙串目录" }
            if components.contains(".aws") || components.contains(".azure") || components.contains(".kube") ||
                components.contains(".docker") || zip(components, components.dropFirst()).contains(where: { $0 == ".config" && $1 == "gcloud" }) {
                return "云服务 / 容器凭据目录"
            }
            if [".git-credentials", ".netrc", ".npmrc", ".pypirc", "credentials", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"].contains(name) ||
                name == ".env" || name.hasPrefix(".env.") { return "可能含凭据" }
            let databases = ["login data", "cookies", "cookies.binarycookies", "history", "history.db", "logins.json", "key4.db", "cookies.sqlite", "places.sqlite", "web data"]
            if browserProfile(candidate) && databases.contains(where: { name == $0 || name == $0 + "-wal" || name == $0 + "-shm" }) {
                return "浏览器登录 / 会话 / 历史数据"
            }
            // Public CA bundles are certificates, not keys; every TLS client reads one.
            if caBundle(components) { continue }
            if ["pem", "key", "p12", "pfx"].contains(URL(fileURLWithPath: candidate).pathExtension.lowercased()) { return "证书 / 私钥文件" }
        }
        return nil
    }
    private static func browserProfile(_ path: String) -> Bool {
        let root = path.lowercased()
        return root.contains("/library/application support/google/chrome/") ||
            root.contains("/library/application support/microsoft edge/") ||
            root.contains("/library/application support/bravesoftware/brave-browser/") ||
            root.contains("/library/application support/firefox/profiles/") ||
            root.contains("/library/safari/") || root.contains("/library/cookies/")
    }
    /// Lowercased path components of a system or package CA bundle (Homebrew ca-certificates, certifi, /etc/ssl).
    private static func caBundle(_ components: [String]) -> Bool {
        guard let name = components.last else { return false }
        return ["cert.pem", "cacert.pem", "ca-bundle.crt", "ca-certificates.crt", "tls-ca-bundle.pem", "ca-bundle.pem"].contains(name)
            || components.contains("ca-certificates") || components.contains("certifi") || components.contains("cacerts")
    }
    private static func gcloudConfig(_ components: [String]) -> Bool {
        zip(components, components.dropFirst()).contains(where: { $0 == ".config" && $1 == "gcloud" })
    }
    /// A file whose content is a secret: the private half of a key pair, a token cache, a saved password. The folders
    /// around them, public keys, known_hosts and client configuration are not; nor are .env files, which coding
    /// reads all day. Keychain files stay encrypted and are handled by the caller as copies only.
    static func storesSecret(path: String) -> Bool {
        let components = path.lowercased().split(separator: "/").map(String.init)
        guard let name = components.last, !name.isEmpty else { return false }
        if zip(components, components.dropFirst()).contains(where: { $0.hasSuffix(".app") && $1 == "contents" }) { return false }
        if let index = components.firstIndex(of: ".ssh") {
            let publicParts: Set<String> = ["known_hosts", "known_hosts.old", "config", "authorized_keys", "authorized_keys2", "environment", "rc"]
            return index < components.count - 1 && !publicParts.contains(name) && !name.hasSuffix(".pub") && !name.hasSuffix(".sock")
        }
        if components.contains(".gnupg") { return components.contains("private-keys-v1.d") || name == "secring.gpg" }
        if components.contains(".aws") {
            return name == "credentials" || zip(components, components.dropFirst()).contains(where: { ($0 == "sso" || $0 == "cli") && $1 == "cache" })
        }
        if components.contains(".azure") {
            return ["msal_token_cache.json", "msal_token_cache.bin", "accesstokens.json", "service_principal_entries.json", "service_principal_entries.bin"].contains(name)
        }
        if gcloudConfig(components) {
            return ["credentials.db", "access_tokens.db", "application_default_credentials.json"].contains(name) || components.contains("legacy_credentials")
        }
        if components.contains(".kube") { return name == "config" && components.dropLast().last == ".kube" }
        if components.contains(".docker") { return name == "config.json" }
        if [".git-credentials", ".netrc", ".npmrc", ".pypirc", "credentials", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"].contains(name) { return true }
        let stores = ["login data", "cookies", "cookies.binarycookies", "logins.json", "key4.db", "cookies.sqlite", "web data"]
        if browserProfile(path) && stores.contains(where: { name == $0 || name == $0 + "-wal" }) { return true }
        return ["p12", "pfx"].contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }
    /// The program that is supposed to read this secret: ssh reads ~/.ssh, aws reads ~/.aws, git reads .git-credentials.
    /// Its reading is use, not disclosure. Interpreters are not recognised, so a Python-based aws or az counts as a stranger.
    static func ownsSecret(executable: String, path: String) -> Bool {
        let tool = URL(fileURLWithPath: executable).lastPathComponent.lowercased()
        let components = path.lowercased().split(separator: "/").map(String.init)
        let name = components.last ?? ""
        if components.contains(".ssh") || name.hasPrefix("id_") {
            return ["ssh", "scp", "sftp", "ssh-add", "ssh-keygen", "ssh-agent", "ssh-keyscan", "ssh-copy-id"].contains(tool)
        }
        if components.contains(".gnupg") { return ["gpg", "gpg2", "gpg-agent", "gpgsm", "gpgconf", "gpg-connect-agent", "gpgv"].contains(tool) }
        if components.contains(".aws") { return tool == "aws" }
        if components.contains(".azure") { return tool == "az" }
        if gcloudConfig(components) { return ["gcloud", "gsutil", "bq"].contains(tool) }
        if components.contains(".kube") { return ["kubectl", "helm", "k9s", "kubelogin", "minikube", "kind", "kustomize", "oc", "skaffold"].contains(tool) }
        if components.contains(".docker") { return tool.hasPrefix("docker") || tool.hasPrefix("com.docker.") || ["colima", "nerdctl", "lima", "podman"].contains(tool) }
        switch name {
        case ".git-credentials": return ["git", "git-credential-store", "git-remote-http", "git-remote-https"].contains(tool)
        case ".netrc": return ["curl", "git", "git-remote-http", "git-remote-https", "ftp", "wget", "wget2"].contains(tool)
        case ".npmrc": return ["node", "npm", "npx", "pnpm", "yarn", "bun"].contains(tool)
        case ".pypirc": return tool.hasPrefix("python") || ["twine", "uv", "pip", "pip3", "poetry", "flit", "hatch"].contains(tool)
        default: break
        }
        if browserProfile(path) {
            let app = executable.lowercased()
            return ["/google chrome", "/microsoft edge", "/brave browser", "/firefox", "/safari"].contains(where: app.contains)
        }
        return false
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
        // Claude Code rewrites ~/.claude.json on every session; only commands rewriting it are asked about.
        if name != ".claude.json", let reason = agentConfigReason(path: path) { return reason }
        return nil
    }
    /// Home-relative configuration files that decide what an AI tool may run: hooks, MCP servers, approvals, sandbox.
    static let agentConfigFiles = [".claude/settings.json", ".claude.json", ".codex/config.toml", ".cursor/mcp.json", ".gemini/settings.json",
                                   ".codeium/windsurf/mcp_config.json", ".config/opencode/opencode.json", "Library/Application Support/Claude/claude_desktop_config.json"]
    /// The same files inside a project, where a cloned repository can bring its own.
    private static let projectAgentConfig: [[String]] = [[".claude", "settings.json"], [".mcp.json"], [".cursor", "mcp.json"], [".gemini", "settings.json"],
                                                         [".codex", "config.toml"], [".vscode", "mcp.json"]]
    static func agentConfigReason(path: String) -> String? {
        let canonical = path.hasPrefix(AuditProtectionPolicy.dataVolume + "/") ? String(path.dropFirst(AuditProtectionPolicy.dataVolume.count)) : path
        let components = canonical.lowercased().split(separator: "/").map(String.init)
        let inHome = components.count >= 3 && components[0] == "users"
        if inHome, agentConfigFiles.contains(where: { components.dropFirst(2).joined(separator: "/") == $0.lowercased() }) { return "AI 工具配置（钩子、插件与审批）" }
        if projectAgentConfig.contains(where: { components.count > $0.count && Array(components.suffix($0.count)) == $0 }) { return "AI 工具配置（钩子、插件与审批）" }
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
        case "upload": return "上传文件"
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
    private static let toolNames: [(keyword: String, name: String)] = [("claude", "Claude Code"), ("codex", "Codex"), ("gemini", "Gemini CLI"), ("copilot", "Copilot"),
        ("cursor", "Cursor"), ("windsurf", "Windsurf"), ("opencode", "OpenCode"), ("ollama", "Ollama"), ("chatgpt", "ChatGPT"), ("lm studio", "LM Studio"),
        ("lmstudio", "LM Studio"), ("trae", "Trae")]
    /// The AI tool as people know it: an app bundle keeps its own name, a command-line tool gets its product name.
    static func displayName(executable: String, lineage: [String] = []) -> String {
        if let app = executable.split(separator: "/").first(where: { $0.lowercased().hasSuffix(".app") && matches(String($0)) }) { return String(app.dropLast(4)) }
        for candidate in [executable] + lineage {
            let lowered = candidate.lowercased()
            if let match = toolNames.first(where: { lowered.contains($0.keyword) }) { return match.name }
        }
        return FileAuditRecord.applicationName(for: executable)
    }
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

/// A command line that sends data to another machine, read from the arguments at exec. It covers the common
/// transfer tools only; a program writing to its own sockets is not visible here.
struct AuditUpload: Equatable {
    let tool: String
    /// Local files named on the command line; empty when the data comes from standard input or an interactive session.
    let files: [String]
    /// Host the data goes to, without user, port or path.
    let host: String

    static let tools: Set<String> = ["curl", "wget", "wget2", "scp", "sftp", "rsync", "rclone", "nc", "ncat", "netcat", "socat"]
    /// The AUTH client only receives execs of these targets (inverted target muting). Homebrew paths carry versions.
    static let systemExecutables = ["/usr/bin/curl", "/usr/bin/scp", "/usr/bin/sftp", "/usr/bin/rsync", "/usr/bin/nc"]
    static let packagePrefixes: [String] = ["/opt/homebrew/Cellar/", "/usr/local/Cellar/"].flatMap { root in
        ["curl", "wget", "wget2", "rsync", "rclone", "netcat", "nmap", "socat", "openssh"].map { root + $0 + "/" }
    }

    var source: String { files.first ?? "标准输入或交互会话" }
    /// Language-neutral, because the extension writes it: "curl: id_rsa, notes.txt +2 → example.com".
    var summary: String {
        guard !files.isEmpty else { return "\(tool) → \(host)" }
        let names = files.prefix(3).map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")
        return "\(tool): \(names)\(files.count > 3 ? " +\(files.count - 3)" : "") → \(host)"
    }

    static func parse(executable: String, arguments: [String], cwd: String?) -> AuditUpload? {
        let tool = URL(fileURLWithPath: executable).lastPathComponent.lowercased()
        guard tools.contains(tool) else { return nil }
        let args = Array(arguments.dropFirst())
        let found: (files: [String], host: String)?
        switch tool {
        case "curl": found = curl(args)
        case "wget", "wget2": found = wget(args)
        case "scp": found = transfer(args, valued: "cDFiJloPSX", longValued: [], remote: scpRemote)
        case "rsync": found = transfer(args, valued: "efBTM", longValued: rsyncLongValued, remote: rsyncRemote)
        case "sftp": found = sftp(args)
        case "rclone": found = rclone(args)
        case "socat": found = socat(args)
        default: found = netcat(args)
        }
        guard let found, !isLoopback(found.host) else { return nil }
        return AuditUpload(tool: tool, files: found.files.prefix(16).map { absolute($0, cwd: cwd) }, host: found.host.isEmpty ? "未知地址" : found.host)
    }

    private static func isLoopback(_ host: String) -> Bool {
        let host = host.lowercased()
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host.hasPrefix("127.") || host == "0.0.0.0"
    }
    private static func absolute(_ path: String, cwd: String?) -> String {
        guard !path.hasPrefix("/"), let cwd, !cwd.isEmpty else { return path }
        return URL(fileURLWithPath: cwd).appendingPathComponent(path).standardizedFileURL.path
    }
    private static func unquoted(_ value: Substring) -> String {
        let text = String(value)
        guard text.count >= 2, let first = text.first, first == text.last, first == "\"" || first == "'" else { return text }
        return String(text.dropFirst().dropLast())
    }
    /// Host of a URL or of a bare `host/path`, without brackets around IPv6 addresses.
    static func host(url value: String) -> String {
        let text = value.contains("://") ? value : "http://" + value
        return URLComponents(string: text)?.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) ?? ""
    }
    /// `[user@]host:path` → host; `scheme://[user@]host[:port]/path` → host.
    private static func host(remote value: String) -> String {
        if value.contains("://") { return host(url: value) }
        var text = Substring(value)
        if let at = text.firstIndex(of: "@"), !text[..<at].contains(where: { $0 == ":" || $0 == "/" }) { text = text[text.index(after: at)...] }
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") { return String(text[text.index(after: text.startIndex)..<close]) }
        return String(text.prefix { $0 != ":" && $0 != "/" })
    }

    // curl long options never take `=value`; these consume the next argument.
    private static let curlShortValued = Set("AbcCdDeEFHKmoPQrtTuUwxXyYz")
    private static let curlLongValued: Set<String> = ["abstract-unix-socket", "alt-svc", "aws-sigv4", "cacert", "capath", "cert", "cert-type", "ciphers",
        "config", "connect-timeout", "connect-to", "continue-at", "cookie", "cookie-jar", "create-file-mode", "data", "data-ascii", "data-binary",
        "data-raw", "data-urlencode", "dns-servers", "doh-url", "dump-header", "etag-compare", "etag-save", "form", "form-string", "header", "hsts",
        "interface", "json", "keepalive-time", "key", "key-type", "limit-rate", "local-port", "max-filesize", "max-redirs", "max-time", "netrc-file",
        "noproxy", "oauth2-bearer", "output", "output-dir", "pass", "pinnedpubkey", "preproxy", "proto", "proto-default", "proto-redir", "proxy",
        "proxy-header", "proxy-user", "quote", "range", "rate", "referer", "request", "request-target", "resolve", "retry", "retry-delay",
        "retry-max-time", "socks4", "socks4a", "socks5", "socks5-hostname", "speed-limit", "speed-time", "stderr", "time-cond", "tls-max", "trace",
        "trace-ascii", "unix-socket", "upload-file", "url", "url-query", "user", "user-agent", "variable", "write-out"]

    private static func curl(_ args: [String]) -> (files: [String], host: String)? {
        var files: [String] = [], uploads = false, urls: [String] = [], operands: [String] = [], unixSocket = false
        func file(_ value: Substring) { let path = unquoted(value); if !path.isEmpty, path != "-", path != "." { files.append(path) } }
        func take(_ option: String, _ value: String) {
            switch option {
            case "T", "upload-file": uploads = true; file(Substring(value))
            case "F", "form":
                // name=@file uploads the file; name=<file sends its content as the field value.
                guard let equals = value.firstIndex(of: "="), let marker = value[value.index(after: equals)...].first, marker == "@" || marker == "<" else { return }
                uploads = true
                file(value[value.index(equals, offsetBy: 2)...].split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            case "d", "data", "data-binary", "data-ascii", "json":
                if value.hasPrefix("@") { uploads = true; file(value.dropFirst()) }
            case "data-urlencode":
                if let at = value.firstIndex(of: "@"), !value[..<at].contains("=") { uploads = true; file(value[value.index(after: at)...]) }
            case "url": urls.append(value)
            case "unix-socket", "abstract-unix-socket": unixSocket = true
            default: break
            }
        }
        var index = 0
        while index < args.count {
            let arg = args[index]; index += 1
            if arg == "--" { operands += args[index...]; break }
            if arg.hasPrefix("--") {
                let name = String(arg.dropFirst(2))
                if curlLongValued.contains(name) { if index < args.count { take(name, args[index]); index += 1 } }
                continue
            }
            if arg.hasPrefix("-"), arg.count > 1 {
                var characters = Substring(arg.dropFirst())
                while let option = characters.first {
                    characters = characters.dropFirst()
                    guard curlShortValued.contains(option) else { continue }
                    if !characters.isEmpty { take(String(option), String(characters)) }
                    else if index < args.count { take(String(option), args[index]); index += 1 }
                    break
                }
                continue
            }
            operands.append(arg)
        }
        guard uploads, !unixSocket else { return nil }
        let target = (urls + operands).first { $0.contains("://") } ?? (urls + operands).first ?? ""
        return (files, host(url: target))
    }

    private static func wget(_ args: [String]) -> (files: [String], host: String)? {
        var files: [String] = [], uploads = false, operands: [String] = []
        var index = 0
        while index < args.count {
            let arg = args[index]; index += 1
            guard arg.hasPrefix("--post-file") || arg.hasPrefix("--body-file") else {
                if !arg.hasPrefix("-") { operands.append(arg) }
                continue
            }
            uploads = true
            if let equals = arg.firstIndex(of: "=") { files.append(String(arg[arg.index(after: equals)...])) }
            else if index < args.count { files.append(args[index]); index += 1 }
        }
        guard uploads else { return nil }
        return (files.filter { $0 != "-" }, host(url: operands.first { $0.contains("://") } ?? operands.first ?? ""))
    }

    private static let rsyncLongValued: Set<String> = ["rsh", "filter", "exclude", "include", "exclude-from", "include-from", "files-from", "rsync-path",
        "log-file", "temp-dir", "compare-dest", "copy-dest", "link-dest", "backup-dir", "suffix", "chmod", "chown", "timeout", "contimeout", "port",
        "password-file", "bwlimit", "partial-dir", "max-size", "min-size", "block-size", "out-format", "info", "debug", "iconv", "remote-option", "address"]
    private static func scpRemote(_ operand: String) -> Bool {
        if operand.hasPrefix("scp://") { return true }
        if operand.hasPrefix("[") { return operand.contains("]:") }
        guard let colon = operand.firstIndex(of: ":"), colon != operand.startIndex else { return false }
        return !operand[..<colon].contains("/")
    }
    private static func rsyncRemote(_ operand: String) -> Bool { operand.hasPrefix("rsync://") || scpRemote(operand) }
    private static func copyOperands(_ args: [String], valued: String, longValued: Set<String>) -> [String] {
        var operands: [String] = []
        var index = 0
        while index < args.count {
            let arg = args[index]; index += 1
            if arg == "--" { operands += args[index...]; break }
            if arg.hasPrefix("--") {
                if !arg.contains("="), longValued.contains(String(arg.dropFirst(2))) { index += 1 }
                continue
            }
            if arg.hasPrefix("-"), arg.count > 1 {
                // A valued option takes the rest of the cluster, or the next argument when it ends the cluster.
                if let position = arg.dropFirst().firstIndex(where: { valued.contains($0) }), arg.index(after: position) == arg.endIndex { index += 1 }
                continue
            }
            operands.append(arg)
        }
        return operands
    }
    /// Copy tools: the last operand is the destination. Data leaves the machine when it is remote and a source is local.
    private static func transfer(_ args: [String], valued: String, longValued: Set<String>, remote: (String) -> Bool) -> (files: [String], host: String)? {
        let operands = copyOperands(args, valued: valued, longValued: longValued)
        guard operands.count >= 2, let destination = operands.last, remote(destination) else { return nil }
        let local = operands.dropLast().filter { !remote($0) }
        guard !local.isEmpty else { return nil }
        return (Array(local), host(remote: destination))
    }

    private static func sftp(_ args: [String]) -> (files: [String], host: String)? {
        var operands: [String] = []
        var index = 0
        while index < args.count {
            let arg = args[index]; index += 1
            if arg.hasPrefix("-"), arg.count > 1 {
                if let last = arg.last, "BbcDFiJlPRSsoX".contains(last) { index += 1 }
                continue
            }
            operands.append(arg)
        }
        // `sftp host:file` fetches; a plain destination opens a session in which anything can be put.
        guard let destination = operands.first else { return nil }
        let target = destination.hasPrefix("sftp://") ? String(destination.dropFirst(7)) : destination
        if let colon = target.firstIndex(of: ":"), !target.hasPrefix("["), !target[target.index(after: colon)...].isEmpty,
           Int(target[target.index(after: colon)...]) == nil { return nil }
        return ([], host(remote: destination))
    }

    private static func rclone(_ args: [String]) -> (files: [String], host: String)? {
        let operands = args.filter { !$0.hasPrefix("-") }
        guard let command = operands.first else { return nil }
        let rest = Array(operands.dropFirst())
        func remote(_ value: String) -> Bool {
            guard let colon = value.firstIndex(of: ":"), colon != value.startIndex else { return false }
            return !value[..<colon].contains("/")
        }
        func name(_ value: String) -> String { String(value.prefix { $0 != ":" }) }
        switch command {
        case "rcat":
            guard let destination = rest.first, remote(destination) else { return nil }
            return ([], name(destination))
        case "copy", "copyto", "move", "moveto", "sync", "bisync":
            guard rest.count >= 2, let source = rest.first, let destination = rest.last, remote(destination), !remote(source) else { return nil }
            return ([source], name(destination))
        default: return nil
        }
    }

    private static func socat(_ args: [String]) -> (files: [String], host: String)? {
        let addresses = args.filter { !$0.hasPrefix("-") || $0 == "-" }
        let network = ["tcp:", "tcp4:", "tcp6:", "tcp-connect:", "tcp4-connect:", "tcp6-connect:", "udp:", "udp4:", "udp6:", "udp-sendto:",
                       "openssl:", "openssl-connect:", "ssl:", "proxy:", "socks4:", "socks4a:", "socks5:"]
        guard let target = addresses.first(where: { address in network.contains { address.lowercased().hasPrefix($0) } }) else { return nil }
        let fields = target.split(separator: ",", maxSplits: 1)[0].split(separator: ":")
        let host = fields.count >= 2 ? String(fields[1]) : ""
        let files = addresses.compactMap { address -> String? in
            let lower = address.lowercased()
            guard let prefix = ["file:", "open:", "gopen:"].first(where: lower.hasPrefix) else { return nil }
            return String(address.dropFirst(prefix.count).split(separator: ",", maxSplits: 1).first ?? "")
        }
        return (files, host)
    }

    private static func netcat(_ args: [String]) -> (files: [String], host: String)? {
        var operands: [String] = []
        var index = 0
        while index < args.count {
            let arg = args[index]; index += 1
            if arg.hasPrefix("--") {
                if ["--listen", "--udp-listen"].contains(arg) { return nil }
                continue
            }
            if arg.hasPrefix("-"), arg.count > 1 {
                // Listening receives data and -z only probes ports; -U talks to a local socket.
                if arg.contains(where: { "lzU".contains($0) }) { return nil }
                if let last = arg.last, "IiOPpsTVwXxe".contains(last) { index += 1 }
                continue
            }
            operands.append(arg)
        }
        guard let host = operands.first else { return nil }
        return ([], host)
    }
}

/// The receiving direction of the same tools, for the AI behaviour log. Uploads stay with `parse`.
extension AuditUpload {
    /// The URL a curl command line fetches and the file it saves to; `output` is nil when the body goes to standard output.
    static func curlRequest(_ args: [String]) -> (url: String, output: String?) {
        var urls: [String] = [], operands: [String] = [], output: String?, remoteName = false
        var index = 0
        while index < args.count {
            let arg = args[index]; index += 1
            if arg == "--" { operands += args[index...]; break }
            if arg.hasPrefix("--") {
                let name = String(arg.dropFirst(2))
                if name == "remote-name" || name == "remote-name-all" { remoteName = true }
                guard curlLongValued.contains(name), index < args.count else { continue }
                if name == "output" { output = args[index] } else if name == "url" { urls.append(args[index]) }
                index += 1
                continue
            }
            if arg.hasPrefix("-"), arg.count > 1 {
                var characters = Substring(arg.dropFirst())
                while let option = characters.first {
                    characters = characters.dropFirst()
                    if option == "O" { remoteName = true }
                    guard curlShortValued.contains(option) else { continue }
                    let value = !characters.isEmpty ? String(characters) : (index < args.count ? args[index] : "")
                    if characters.isEmpty { index += 1 }
                    if option == "o" { output = value }
                    break
                }
                continue
            }
            operands.append(arg)
        }
        let url = (urls + operands).first { $0.contains("://") } ?? (urls + operands).first ?? ""
        if output == "-" { output = nil }
        if output == nil, remoteName { output = savedName(url) }
        return (url, output)
    }

    private static let wgetShortValued = Set("OoaPtTUeiBwQlADXIRLY")
    private static let wgetLongValued: Set<String> = ["output-document", "output-file", "append-output", "directory-prefix", "tries", "timeout",
        "user-agent", "input-file", "header", "user", "password", "post-data", "post-file", "body-data", "body-file", "method", "referer",
        "load-cookies", "save-cookies", "execute", "wait", "quota", "level", "accept", "reject", "domains"]

    /// wget saves to a file unless told to write to standard output with `-O -`.
    static func wgetRequest(_ args: [String]) -> (url: String, output: String?) {
        var operands: [String] = [], output: String?
        var index = 0
        while index < args.count {
            let arg = args[index]; index += 1
            if arg.hasPrefix("--") {
                if let equals = arg.firstIndex(of: "=") {
                    if arg[..<equals] == "--output-document" { output = String(arg[arg.index(after: equals)...]) }
                } else if wgetLongValued.contains(String(arg.dropFirst(2))), index < args.count {
                    if arg == "--output-document" { output = args[index] }
                    index += 1
                }
                continue
            }
            if arg.hasPrefix("-"), arg.count > 1 {
                var characters = Substring(arg.dropFirst())
                while let option = characters.first {
                    characters = characters.dropFirst()
                    guard wgetShortValued.contains(option) else { continue }
                    let value = !characters.isEmpty ? String(characters) : (index < args.count ? args[index] : "")
                    if characters.isEmpty { index += 1 }
                    if option == "O" { output = value }
                    break
                }
                continue
            }
            operands.append(arg)
        }
        let url = operands.first { $0.contains("://") } ?? operands.first ?? ""
        guard let chosen = output else { return (url, savedName(url)) }
        return (url, chosen == "-" ? nil : chosen)
    }

    private static func savedName(_ url: String) -> String {
        let name = URLComponents(string: url)?.path.split(separator: "/").last.map(String.init) ?? ""
        return name.isEmpty ? "index.html" : name
    }

    /// A copy that brings remote files here: `scp host:file .`, `rsync host:dir/ local/`, `rclone copy remote:x y`.
    static func download(executable: String, arguments: [String]) -> (source: String, destination: String)? {
        let args = Array(arguments.dropFirst())
        let operands: [String]
        let remote: (String) -> Bool
        switch executable.split(separator: "/").last.map({ $0.lowercased() }) ?? "" {
        case "scp":
            operands = copyOperands(args, valued: "cDFiJloPSX", longValued: []); remote = scpRemote
        case "rsync":
            operands = copyOperands(args, valued: "efBTM", longValued: rsyncLongValued); remote = rsyncRemote
        case "rclone":
            let words = args.filter { !$0.hasPrefix("-") }
            guard let verb = words.first, ["copy", "copyto", "move", "moveto", "sync"].contains(verb) else { return nil }
            operands = Array(words.dropFirst())
            remote = { value in value.firstIndex(of: ":").map { $0 != value.startIndex && !value[..<$0].contains("/") } ?? false }
        default:
            return nil
        }
        guard operands.count >= 2, let destination = operands.last, !remote(destination),
              let source = operands.dropLast().first(where: remote) else { return nil }
        return (source, destination)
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
        case "upload": return "upload"
        case "uipc_connect": return "socket"
        case let action? where tamperActions.contains(action): return "tamper"
        default: return "auth"
        }
    }
    /// Behaviour events describe what a process did rather than which file it touched.
    var isBehavior: Bool {
        AuditPathRules.behaviorKinds.contains(kind) || (kind == "auth" && action.map { ["exec", "upload", "uipc_connect"].contains($0) || Self.tamperActions.contains($0) } == true)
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
        case "upload": return "上传文件"
        case "uipc_connect": return "连接本机 socket"
        case "signal": return "向 AI Lock 发送信号"
        case "proc_suspend_resume": return "挂起 AI Lock"
        case "get_task": return "获取 AI Lock 任务端口"
        case "preferences": return "修改 AI Lock 偏好设置"
        default: return nil
        }
    }
    /// Answers in "ask" mode; "denied" and "would-deny" are the enforce and observe outcomes.
    static let promptDecisions: Set<String> = ["user-allowed", "user-denied", "timeout-allowed", "timeout-denied"]
    private var authExplanation: String {
        switch decision {
        case "user-allowed": return "询问模式：你允许了这次访问。若选择了在本会话中记住，同一 AI 进程对同一规则的后续访问不再询问。"
        case "user-denied": return "询问模式：你拒绝了这次访问，该程序收到“不允许操作”错误。若选择了在本会话中记住，同一 AI 进程对同一规则的后续访问直接拒绝。"
        case "timeout-allowed": return "询问模式：在系统规定的截止时间前没有得到回答，按设置放行并记录。截止时间由系统决定，过短时不弹出询问。"
        case "timeout-denied": return "询问模式：在系统规定的截止时间前没有得到回答，按设置拦截并记录，该程序收到“不允许操作”错误。截止时间由系统决定，过短时不弹出询问。"
        default: break
        }
        if let action, Self.tamperActions.contains(action) {
            return decision == "denied" ? "AI 进程树试图结束、挂起、调试 AI Lock 或修改其偏好设置，已按自我防护拒绝。" : "演练模式：AI 进程树试图结束、挂起、调试 AI Lock 或修改其偏好设置，按自我防护本应拒绝，实际已放行。"
        }
        if action == "exec" {
            return decision == "denied" ? "AI 进程树尝试执行受限命令，已按保护策略拒绝；该命令不会运行。" : "演练模式：AI 进程树执行了受限命令，按保护策略本应拒绝，实际已放行。"
        }
        if action == "upload" {
            return decision == "denied" ? "AI 进程树用命令行工具把文件或数据上传到其他机器，已按保护策略拒绝；该命令不会运行。" : "演练模式：AI 进程树用命令行工具上传了文件或数据，按保护策略本应拒绝，实际已放行。"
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
            case "timeout-denied": operation = "询问超时：已拦截"
            default: operation = "演练：本应拦截"
            }
        default: operation = kind
        }
    }
}

// MARK: - Plain-language threats

enum AuditThreatCategory: String, CaseIterable {
    case credentials, upload, persistence, privilege, execution, tampering, other
    var title: String {
        switch self {
        case .credentials: return "密钥与隐私"
        case .upload: return "文件外传"
        case .persistence: return "开机自启与配置"
        case .privilege: return "管理员权限"
        case .execution: return "下载与运行"
        case .tampering: return "干扰其他程序"
        case .other: return "其他"
        }
    }
    var symbol: String {
        switch self {
        case .credentials: return "key.fill"
        case .upload: return "icloud.and.arrow.up.fill"
        case .persistence: return "power.circle.fill"
        case .privilege: return "lock.open.fill"
        case .execution: return "arrow.down.app.fill"
        case .tampering: return "bolt.shield.fill"
        case .other: return "ellipsis.circle.fill"
        }
    }
}

enum AuditThreatLevel: Int, Comparable {
    case suspicious = 1, high = 2
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    var title: String { self == .high ? "高危" : "可疑" }
}

enum AuditThreatOutcome: String, CaseIterable {
    case blocked, allowed, recorded
    var title: String {
        switch self {
        case .blocked: return "已拦截"
        case .allowed: return "已放行"
        case .recorded: return "仅记录"
        }
    }
}

/// What an AI event means for someone who does not read paths and process trees. Heuristic like the rules it
/// is built on: it names the likely risk, it does not prove intent.
struct AuditThreat: Equatable {
    let category: AuditThreatCategory
    let level: AuditThreatLevel
    /// Verb phrase without a subject ("访问你的 SSH 密钥"); the UI puts the AI tool's name in front.
    let title: String
    /// One sentence on why it matters.
    let risk: String
    init(_ category: AuditThreatCategory, _ level: AuditThreatLevel, _ title: String, _ risk: String) {
        self.category = category; self.level = level; self.title = title; self.risk = risk
    }
    static let protectedLocation = AuditThreat(.other, .high, "访问受保护的位置", "这个位置在你的保护名单里。")

    static func assess(_ record: FileAuditRecord) -> AuditThreat? {
        guard record.isAI, record.sensitiveReason != nil || record.kind == "auth" else { return nil }
        let path = record.path.lowercased()
        let name = URL(fileURLWithPath: path).lastPathComponent
        // What the process did says more than where: listing ~/.ssh or connecting to gpg-agent is not reading a key.
        let behaviorKind: String?
        if record.kind == "auth" {
            switch record.action {
            case "exec"?: behaviorKind = "exec"
            case "upload"?: behaviorKind = "upload"
            case "uipc_connect"?: behaviorKind = "socket"
            case let action? where FileAuditRecord.tamperActions.contains(action): behaviorKind = "tamper"
            default: behaviorKind = nil
            }
        } else {
            behaviorKind = AuditPathRules.behaviorKinds.contains(record.kind) ? record.kind : nil
        }
        // Protected write-only folders and AI Lock's own files carry no path reason of their own.
        let reason = behaviorKind.flatMap { AuditPathRules.behaviorReason(kind: $0, path: record.path) }
            ?? record.sensitiveReason ?? AuditPathRules.persistenceReason(path: record.path)
            ?? (record.kind == "auth" ? AuditPathRules.agentConfigReason(path: record.path) : nil)
        switch reason {
        case "密钥目录"?:
            return path.contains("/.gnupg")
                ? AuditThreat(.credentials, .high, "访问你的 GPG 密钥", "GPG 密钥用来签名和解密，被拿走后别人可以冒充你签名或读取加密内容。")
                : AuditThreat(.credentials, .high, "访问你的 SSH 密钥", "SSH 密钥用来登录服务器和代码仓库，被拿走后别人可以冒充你登录。")
        case "钥匙串目录"?:
            // Every program that saves a login or checks a certificate opens these files through the Security
            // framework, and the passwords inside stay encrypted; a copy of the file is what an offline attack needs.
            return ["clone", "copyfile"].contains(record.kind)
                ? AuditThreat(.credentials, .high, "复制钥匙串文件", "拿到钥匙串文件后，别人可以离线破解里面的网站、Wi-Fi 和应用密码。")
                : AuditThreat(.credentials, .suspicious, "访问钥匙串", "保存登录信息、校验证书时都会打开钥匙串；要读出其他程序的密码，系统通常会再弹窗确认。")
        case "云服务 / 容器凭据目录"?:
            return path.contains("/.docker") || path.contains("/.kube")
                ? AuditThreat(.credentials, .high, "访问容器与集群凭据", "这些凭据能直接操作你的镜像仓库和 Kubernetes 集群。")
                : AuditThreat(.credentials, .high, "访问云服务账号凭据", "这些凭据能直接操作你的云服务器、存储和账单。")
        case "可能含凭据"?:
            if name == ".env" || name.hasPrefix(".env.") {
                return AuditThreat(.credentials, .suspicious, "读取 .env 配置文件", "这类文件常含数据库密码和 API 密钥；编程时读取它也很常见。")
            }
            // npm and npx read ~/.npmrc on every run, MCP servers started through npx included. FWRITE is 0x2.
            let readOnly = record.kind == "open" && (record.processMetadata["openFlags"].flatMap { Int($0) } ?? 0) & 0x2 == 0
                || record.kind == "close" && record.operation != "修改后关闭"
            if name == ".npmrc", readOnly, URL(fileURLWithPath: record.executable).lastPathComponent == "node" {
                return AuditThreat(.credentials, .suspicious, "读取 npm 配置文件", "npm、npx 每次运行都会读它；它被复制或传到网上时仍会提醒。")
            }
            return AuditThreat(.credentials, .high, "访问凭据文件", "这个文件里可能直接保存着密码或访问令牌。")
        case "浏览器登录 / 会话 / 历史数据"?: return AuditThreat(.credentials, .high, "访问浏览器的登录数据", "里面有网站的登录状态、保存的密码和浏览记录。")
        case "证书 / 私钥文件"?: return AuditThreat(.credentials, .suspicious, "访问证书或私钥文件", "私钥被拿走后，别人可以冒充你的身份或解密数据。")
        case "列出凭据目录"?: return AuditThreat(.credentials, .suspicious, "查看密钥文件夹里有什么", "只看了文件名，但这常是寻找密钥的第一步。")
        case "凭据代理 / 容器 socket"?:
            return path.contains("docker.sock")
                ? AuditThreat(.privilege, .high, "连接 Docker", "能控制 Docker 就相当于拿到了这台电脑的管理员权限。")
                : AuditThreat(.credentials, .high, "借用你的密钥代理", "不用读取密钥文件，也能借你的身份登录服务器。")
        case "钥匙串 / 密钥代理命令"?: return AuditThreat(.credentials, .suspicious, "运行钥匙串命令", "security、ssh-add 可以读出钥匙串里的密码或借用 SSH 身份。")
        case "启动项目录（开机自启）"?: return AuditThreat(.persistence, .high, "改动开机自启动项", "程序会在每次开机后自动运行，这是恶意软件常用的驻留方式。")
        case "新增启动项（持久化）"?: return AuditThreat(.persistence, .high, "添加开机自启动项", "程序会在每次开机后自动运行，这是恶意软件常用的驻留方式。")
        case "移除启动项"?: return AuditThreat(.persistence, .suspicious, "移除开机自启动项", "通常来自卸载，也可能是程序在清理自己的痕迹。")
        case "Shell 启动脚本"?: return AuditThreat(.persistence, .suspicious, "修改终端启动脚本", "以后每次打开终端，都会自动执行里面的命令。")
        case "Git 全局配置"?: return AuditThreat(.persistence, .suspicious, "修改 Git 全局配置", "会影响所有仓库的提交身份、凭据和自动执行的命令。")
        case "Git 钩子（git 操作时自动执行）"?: return AuditThreat(.persistence, .suspicious, "修改 Git 钩子", "以后执行 git 操作时会自动运行这些脚本。")
        case "AI 工具配置（钩子、插件与审批）"?:
            // The tool saving its own settings is recorded; a command rewriting them is what protection stops.
            return AuditThreat(.persistence, record.kind == "auth" ? .high : .suspicious, "修改 AI 工具的配置", "可能加了自动运行的钩子、新的 MCP 插件，或放宽了 AI 的审批和沙箱。")
        case "系统配置 / 持久化命令"?: return AuditThreat(.persistence, .suspicious, "运行系统配置命令", "launchctl、crontab 等命令可以添加开机任务或更改系统安全设置。")
        case "描述文件变更"?: return AuditThreat(.persistence, .high, "安装或移除描述文件", "描述文件能改变系统策略、证书信任和网络设置。")
        case "提权"?, "提权 / 账户命令"?: return AuditThreat(.privilege, .high, "获取管理员权限", "拿到管理员权限后可以修改整个系统。")
        case "请求管理员授权"?: return AuditThreat(.privilege, .suspicious, "请求管理员授权", "系统会为此弹出密码或指纹确认框。")
        case "修改权限 / 属主"?: return AuditThreat(.privilege, .suspicious, "修改文件权限", "给文件加执行权限或改成管理员所有，常是运行可疑程序的前一步。")
        case "隐私权限变更"?: return AuditThreat(.privilege, .high, "更改隐私权限", "可能因此获得摄像头、麦克风或完全磁盘访问等权限。")
        case "账户 / 用户组变更"?: return AuditThreat(.privilege, .high, "更改用户账户", "可能新建管理员账户或修改密码。")
        case "加载内核扩展"?: return AuditThreat(.privilege, .high, "加载内核扩展", "内核扩展拥有系统的最高权限。")
        case "越过 Gatekeeper"?: return AuditThreat(.execution, .high, "绕过系统的安全检查", "被系统拦下的软件会因此被允许运行。")
        case "执行刚下载的文件"?: return AuditThreat(.execution, .high, "运行刚从网上下载的程序", "下载后直接运行，是恶意脚本最典型的执行方式。")
        case "移除隔离属性"?: return AuditThreat(.execution, .high, "解除下载文件的安全检查", "移除后系统不再检查这个文件是否可信。")
        case "自动化 / 属性修改命令"?: return AuditThreat(.execution, .suspicious, "运行自动化脚本命令", "osascript、xattr 可以操控其他应用，或去掉文件的安全标记。")
        case "XProtect 恶意软件事件"?: return AuditThreat(.execution, .high, "触发恶意软件检测", "系统自带的 XProtect 发现了恶意软件。")
        case "试图关闭或篡改 AI Lock"?: return AuditThreat(.tampering, .high, "关闭或篡改 AI Lock", "AI 想让防护失效。")
        case "干预其他进程"?: return AuditThreat(.tampering, .suspicious, "结束或暂停其他程序", "可能是正常操作，也可能在干扰安全软件。")
        case "调试 / 注入其他进程"?: return AuditThreat(.tampering, .high, "读取或修改其他程序的内存", "可以窃取其他程序里的密码和数据。")
        case "写入外部卷 / 网络共享"?: return AuditThreat(.upload, .suspicious, "向外接磁盘或网络共享写入文件", "文件可能被拷到这台电脑以外的地方。")
        case "上传文件"?:
            return AuditPathRules.sensitiveReason(path: record.path) != nil
                ? AuditThreat(.upload, .high, "把密钥等敏感文件传到网上", "文件一旦传出去就收不回来，别人可以直接用里面的密钥或密码。")
                : AuditThreat(.upload, .high, "把文件传到网上", "文件一旦传出去就收不回来，可能包含你的代码、资料或隐私。")
        case "挂载卷"?: return AuditThreat(.other, .suspicious, "挂载磁盘或磁盘映像", "磁盘映像常用来分发安装程序，也可能夹带恶意软件。")
        case "远程屏幕共享"?, "SSH 远程登录"?: return AuditThreat(.other, .high, "建立远程连接", "有人可以远程看到或控制这台电脑。")
        case let reason?: return AuditThreat(.other, .suspicious, reason, "需要结合当时在做的事判断是否正常。")
        case nil:
            if path.contains("ailock") { return AuditThreat(.tampering, .high, "关闭或篡改 AI Lock", "AI 想让防护失效。") }
            // The folder above a protected location carries no reason of its own.
            if record.kind == "auth", ["rename", "clone"].contains(record.action) {
                return AuditThreat(.credentials, .high, "挪走或复制受保护的文件夹", "里面有你保护的密钥或启动项，整个文件夹挪走或复制一份，就能绕过保护。")
            }
            return .protectedLocation
        }
    }
}

extension AuditThreat {
    /// What to do instead, shown under the risk in prompts and records; nil when there is nothing better to suggest.
    var advice: String? {
        switch title {
        case "访问你的 SSH 密钥": return "推送代码用 git 就行，git 会自己调用系统的 ssh；AI 不需要直接读取私钥文件。"
        case "访问云服务账号凭据", "访问容器与集群凭据": return "让 AI 直接运行 aws、gcloud、kubectl 这类命令，命令会自己读取凭据；不要让它打开或打印凭据文件。"
        case "访问凭据文件", "访问你的 GPG 密钥": return "AI 写代码很少需要读这些文件。不确定时先拦截，再问它为什么要读。"
        case "借用你的密钥代理": return "推送代码用 git 就行；AI 直接列出或调用密钥代理通常没有必要。"
        case "把文件传到网上", "把密钥等敏感文件传到网上": return "先确认目标地址是你自己的服务器；不确定就拦截，再问 AI 为什么要上传。"
        case "读取凭据后上传文件", "读取凭据后连了新地址": return "如果不是你让它这么做，结束这个 AI 任务，并更换相关的密钥或令牌。"
        case "改动开机自启动项", "添加开机自启动项": return "开发时很少需要开机自启。如果是 AI 装的软件要求的，可以装完后你自己手动添加。"
        case "修改终端启动脚本": return "安装脚本常这样加 PATH。不确定时先拦截，自己把需要的那一行加进去。"
        case "修改 AI 工具的配置": return "AI 工具的设置请你自己在它的设置界面里改，不要让 AI 运行命令去改。"
        case "获取管理员权限": return "需要管理员权限的操作，建议你自己在终端里运行。"
        case "挪走或复制受保护的文件夹": return "AI 正常干活不需要挪动或复制这些文件夹，建议拦截。"
        case "关闭或篡改 AI Lock": return "建议拦截。需要更新或重启 AI Lock 时，你自己操作即可。"
        default: return nil
        }
    }
}

extension FileAuditRecord {
    var threat: AuditThreat? { AuditThreat.assess(self) }
    /// The AI tool behind the event rather than the command that did it (Claude Code, not cat).
    var aiTool: String { AuditAIRules.displayName(executable: attribution?.rootExecutable ?? executable, lineage: attribution?.lineage ?? []) }
    /// The content of a secret reached a program that is not its owner: an open for reading, or a copy, of a file that
    /// stores a key or token, by something other than the tool that uses it. Closes, renames, deletions, listings,
    /// agent sockets and blocked requests read nothing; a keychain file counts only when it is copied.
    var readsSecret: Bool {
        guard isAI, sensitiveReason != nil, threatOutcome != .blocked else { return false }
        let access = kind == "auth" ? (action ?? "") : kind
        switch access {
        case "open":
            // Kernel open flags: FREAD is 0x1, O_DIRECTORY 0x100000. Missing flags come from older records and are taken as a read.
            let flags = processMetadata["openFlags"].flatMap { Int($0) } ?? 1
            guard flags & 0x1 != 0, flags & 0x100000 == 0 else { return false }
        case "clone", "copyfile":
            if AuditPathRules.sensitiveReason(path: path) == "钥匙串目录" { return true }
        default: return false
        }
        return AuditPathRules.storesSecret(path: path) && !AuditPathRules.ownsSecret(executable: executable, path: path)
    }
    var threatOutcome: AuditThreatOutcome {
        switch decision {
        case "denied", "user-denied", "timeout-denied": return .blocked
        case "user-allowed", "timeout-allowed": return .allowed
        default: return .recorded
        }
    }
    var outcomeTitle: String {
        switch decision {
        case "denied": return "已拦截"
        case "user-denied": return "你已拦截"
        case "user-allowed": return "你已放行"
        case "timeout-allowed": return "超时放行"
        case "timeout-denied": return "超时拦截"
        case "would-deny": return "仅记录（未拦截）"
        default: return "仅记录"
        }
    }
}

/// One row on the activity page: the same kind of risky action by the same AI tool with the same result, merged
/// while the repeats are close together. A recursive copy of ~/.ssh is one incident, not forty.
struct AuditThreatIncident: Identifiable {
    let id: UUID
    let tool: String
    let threat: AuditThreat
    let outcome: AuditThreatOutcome
    /// Newest first.
    var records: [FileAuditRecord]
    var date: Date { records[0].date }
    var count: Int { records.count }
}

/// Why a secret read is reported as an upload risk: what the same AI tree did on the network right after it.
struct AuditEscalation: Equatable {
    enum Kind: String { case upload, newDestination }
    let kind: Kind
    /// The upload command or the connection that supplied the evidence.
    let evidenceID: UUID
    /// Chinese template plus arguments so the UI can localize it with L10n.format.
    let basisTemplate: String
    let basisArguments: [String]
    var threat: AuditThreat { kind == .upload ? AuditThreatDigest.credentialsThenUpload : AuditThreatDigest.credentialsThenNewDestination }
    var basis: String {
        basisArguments.enumerated().reduce(basisTemplate) { $0.replacingOccurrences(of: "%{\($1.offset)}", with: $1.element) }
    }
}

enum AuditThreatDigest {
    static let mergeWindow: TimeInterval = 120
    /// A secret read by a stranger, then within two minutes the same AI tree ran an upload command, or a program it
    /// started reached an internet address none of its programs had reached before. Still a pattern, not proof that
    /// the secret was what went out.
    static let credentialsThenUpload = AuditThreat(.upload, .high, "读取凭据后上传文件", "AI 刚读了你的密钥或凭据，2 分钟内就运行了上传命令，可能正在把它们传出去。")
    static let credentialsThenNewDestination = AuditThreat(.upload, .high, "读取凭据后连了新地址", "AI 刚读了你的密钥或凭据，2 分钟内它启动的程序就连上了一个以前没连过的地址，可能正在把它们传出去。")
    static func escalated(_ record: FileAuditRecord, escalations: [UUID: AuditEscalation]) -> AuditThreat? {
        escalations[record.id]?.threat ?? record.threat
    }
    /// Newest-first events in, newest-first incidents out. A request the user answered or the policy blocked is
    /// followed by the plain event of the same access when it went ahead; that event is not counted again.
    static func incidents(_ events: [FileAuditRecord], escalations: [UUID: AuditEscalation] = [:], limit: Int = 2000) -> [AuditThreatIncident] {
        var decided: [String: [Date]] = [:]
        var listed = Set<String>()
        for record in events {
            if record.kind == "auth" { decided[record.pid + "|" + record.path, default: []].append(record.date) }
            if record.kind == "listing" { listed.insert(record.path) }
        }
        var result: [AuditThreatIncident] = []
        var open: [String: Int] = [:]
        for record in events {
            guard let threat = escalated(record, escalations: escalations) else { continue }
            // Opening a folder inside ~/.ssh is how it gets listed; the listing is the incident, not a key read.
            if listed.contains(record.path), ["open", "close"].contains(record.kind) || record.kind == "auth" && record.action == "open" { continue }
            if record.kind != "auth", let dates = decided[record.pid + "|" + record.path],
               dates.contains(where: { abs($0.timeIntervalSince(record.date)) <= 5 }) { continue }
            let tool = record.aiTool, outcome = record.threatOutcome
            let key = tool + "|" + threat.title + "|" + outcome.rawValue
            if let index = open[key], let oldest = result[index].records.last, oldest.date.timeIntervalSince(record.date) <= mergeWindow {
                result[index].records.append(record)
                continue
            }
            guard result.count < limit else { break }
            open[key] = result.count
            result.append(AuditThreatIncident(id: record.id, tool: tool, threat: threat, outcome: outcome, records: [record]))
        }
        return result
    }
}

struct AuditThreatStats {
    struct Counts: Equatable {
        var blocked = 0, allowed = 0, recorded = 0
        var total: Int { blocked + allowed + recorded }
        mutating func add(_ outcome: AuditThreatOutcome) {
            switch outcome {
            case .blocked: blocked += 1
            case .allowed: allowed += 1
            case .recorded: recorded += 1
            }
        }
        func value(_ outcome: AuditThreatOutcome) -> Int {
            switch outcome {
            case .blocked: return blocked
            case .allowed: return allowed
            case .recorded: return recorded
            }
        }
    }
    struct Tool: Equatable { let name: String; var count: Int; var high: Int }
    var today = Counts()
    var week = Counts()
    /// Seven calendar days, oldest first, ending today.
    var days: [(day: Date, counts: Counts)] = []
    var tools: [Tool] = []
    var categories: [(category: AuditThreatCategory, count: Int)] = []
    /// High-risk incidents today that went ahead (allowed or only recorded).
    var unblockedHighToday = 0

    init(_ incidents: [AuditThreatIncident], now: Date = Date(), calendar: Calendar = .current) {
        let today = calendar.startOfDay(for: now)
        let starts = (0..<7).reversed().compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
        var perDay = Array(repeating: Counts(), count: starts.count)
        var tools: [String: Tool] = [:]
        var categories: [AuditThreatCategory: Int] = [:]
        for incident in incidents {
            guard let first = starts.first, incident.date >= first, let index = starts.lastIndex(where: { incident.date >= $0 }) else { continue }
            perDay[index].add(incident.outcome)
            week.add(incident.outcome)
            if index == starts.count - 1 {
                self.today.add(incident.outcome)
                if incident.threat.level == .high && incident.outcome != .blocked { unblockedHighToday += 1 }
            }
            tools[incident.tool, default: Tool(name: incident.tool, count: 0, high: 0)].count += 1
            if incident.threat.level == .high { tools[incident.tool]?.high += 1 }
            categories[incident.threat.category, default: 0] += 1
        }
        days = Array(zip(starts, perDay)).map { (day: $0.0, counts: $0.1) }
        self.tools = tools.values.sorted { $0.count == $1.count ? $0.name < $1.name : $0.count > $1.count }
        self.categories = AuditThreatCategory.allCases.compactMap { category in categories[category].map { (category: category, count: $0) } }
            .sorted { $0.count > $1.count }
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
    var supportsUploadEvidence: Bool? = nil
}

/// Only file metadata, never file contents, raw arguments or request bodies.
struct AuditUploadEvidence: Codable, Equatable {
    struct File: Codable, Equatable {
        let path: String
        let date: Date
    }
    let executable: String
    let commandHost: String?
    let files: [File]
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
    /// "self" for the AI tool's own processes, "descendant" and the like for programs it started; nil in older records.
    let attribution: String?
    /// Set when the record arrives: no program started by this AI tool had reached this address before, as far as
    /// AI Lock remembers. Nil for the tool's own connections, local addresses and records from before this was kept.
    var novel: Bool?
    /// The proxy `remote` points at, when it is one; filled in as the record arrives. Nil in older records.
    var via: String?
    /// Where that proxy sends the connection, as `host:port`, when it told us: the domain, or the address without one.
    var target: String?
    /// The `ip:port` behind `target`; nil when the proxy leaves the lookup to its server.
    var targetAddress: String?
    /// Where the data goes, as far as is known.
    var destination: String { target ?? remote }
    var application: String { FileAuditRecord.applicationName(for: executable) }
    var isLoopback: Bool { remote.hasPrefix("127.") || remote.hasPrefix("[::1]") || remote.hasPrefix("[::ffff:127.") }
    /// The AI tool talking to its own vendor rather than a program it started.
    var isSelf: Bool { attribution.map { $0 == "self" } ?? (rootPID != nil && rootPID == pid) }
    /// The AI tool as people know it, shared with the network page's novelty memory.
    var aiTool: String? { rootExecutable.map { AuditAIRules.displayName(executable: $0) } }
    /// Destination without the port: the real one when a proxy named it.
    var host: String { Self.host(of: destination) }
    static func host(of endpoint: String) -> String {
        if endpoint.hasPrefix("["), let close = endpoint.firstIndex(of: "]") { return String(endpoint[endpoint.index(after: endpoint.startIndex)..<close]) }
        guard let colon = endpoint.lastIndex(of: ":"), endpoint.filter({ $0 == ":" }).count == 1 else { return endpoint }
        return String(endpoint[..<colon])
    }
    /// Somewhere on the internet: not this machine, not the local network, not multicast. Judged by address when
    /// there is one; a domain without one is on the internet unless it is a local name.
    var isExternal: Bool {
        let address = Self.host(of: targetAddress ?? destination).lowercased()
        guard !address.isEmpty, address != "*" else { return false }
        if address.contains(":") {
            if address == "::1" || address == "::" || address.hasPrefix("::ffff:127.") { return false }
            return !["fe80:", "fc", "fd", "ff"].contains(where: address.hasPrefix)
        }
        if address == "localhost" || address.hasSuffix(".localhost") || address.hasSuffix(".local") { return false }
        let labels = address.split(separator: "."), parts = labels.compactMap { Int($0) }
        if labels.count == 4, parts.count == 4 {
            // Fake addresses a proxy's DNS hands out; the real destination is only known when the proxy names it.
            if parts[0] == 198 && (parts[1] == 18 || parts[1] == 19) { return false }
            if parts[0] == 10 || parts[0] == 127 || parts[0] == 0 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16...31).contains(parts[1]))
                || (parts[0] == 169 && parts[1] == 254) || (224...239).contains(parts[0]) || parts[0] >= 240 { return false }
        }
        return true
    }
    /// A connection that could carry data out: TCP from a program the AI started, to the internet, opened after
    /// auditing began. DNS lookups and the tool's own vendor traffic are not.
    var isOutboundCandidate: Bool { protocolName == "TCP" && !preexisting && !isSelf && rootExecutable != nil && isExternal }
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
        attribution = payload["attribution"] as? String
        novel = nil; via = nil; target = nil; targetAddress = nil
    }
}

/// Timing only: a later connection from the same AI process tree is not evidence that file content was sent.
/// `escalations` is the exception: it names what the connection or command was, and only for secrets actually read.
enum AuditCorrelation {
    static let window: TimeInterval = 120
    static func networkAfter(_ record: FileAuditRecord, in network: [NetworkAuditRecord]) -> [NetworkAuditRecord] {
        guard let key = record.attribution?.rootKey else { return [] }
        let end = record.date.addingTimeInterval(window)
        return network.filter { !$0.preexisting && $0.rootKey == key && $0.date >= record.date && $0.date <= end }
            .sorted { $0.date < $1.date }
    }
    /// Marks the connections, in the order given, that reach an internet address none of the same AI tool's programs
    /// had reached before; `known` is the memory, per tool, and grows with every candidate seen.
    static func markNovel(_ records: inout [NetworkAuditRecord], known: inout [String: Set<String>]) {
        for index in records.indices where records[index].isOutboundCandidate {
            guard let tool = records[index].aiTool else { continue }
            records[index].novel = known[tool, default: []].insert(records[index].host).inserted
            // A new domain counts even on an address reached before: unrelated sites share the same CDN addresses.
            if let address = records[index].targetAddress { known[tool, default: []].insert(NetworkAuditRecord.host(of: address)) }
        }
    }
    /// The addresses already reached, per tool, by programs the tool started: the seed for `markNovel` when nothing
    /// was remembered yet, so what is already in the records is not reported as new.
    static func knownHosts(_ records: [NetworkAuditRecord]) -> [String: Set<String>] {
        var known: [String: Set<String>] = [:]
        for record in records where record.isOutboundCandidate {
            guard let tool = record.aiTool else { continue }
            known[tool, default: []].insert(record.host)
            if let address = record.targetAddress { known[tool, default: []].insert(NetworkAuditRecord.host(of: address)) }
        }
        return known
    }
    /// Secret reads followed within the window, in the same AI tree, by an upload command that was not blocked, or
    /// failing that by a connection to a new address. The folder a listing reported is a folder, not a key file.
    static func escalations(files: [FileAuditRecord], network: [NetworkAuditRecord]) -> [UUID: AuditEscalation] {
        var listed = Set<String>()
        var uploads: [String: [FileAuditRecord]] = [:]
        for record in files {
            if record.kind == "listing" { listed.insert(record.path) }
            if record.kind == "auth", record.action == "upload", record.threatOutcome != .blocked, let key = record.attribution?.rootKey {
                uploads[key, default: []].append(record)
            }
        }
        var connections: [String: [NetworkAuditRecord]] = [:]
        for record in network where record.novel == true && record.isOutboundCandidate {
            if let key = record.rootKey { connections[key, default: []].append(record) }
        }
        guard !uploads.isEmpty || !connections.isEmpty else { return [:] }
        for key in uploads.keys { uploads[key]?.sort { $0.date < $1.date } }
        for key in connections.keys { connections[key]?.sort { $0.date < $1.date } }
        var result: [UUID: AuditEscalation] = [:]
        for record in files where record.readsSecret && !listed.contains(record.path) {
            guard let key = record.attribution?.rootKey else { continue }
            let end = record.date.addingTimeInterval(window)
            if let upload = uploads[key]?.first(where: { $0.date >= record.date && $0.date <= end }) {
                let seconds = String(Int(upload.date.timeIntervalSince(record.date)))
                result[record.id] = AuditEscalation(kind: .upload, evidenceID: upload.id, basisTemplate: "%{0} 秒后，%{1} 运行了上传命令：%{2}",
                                                    basisArguments: [seconds, upload.application, upload.detail ?? upload.path])
            } else if let connection = connections[key]?.first(where: { $0.date >= record.date && $0.date <= end }) {
                let seconds = String(Int(connection.date.timeIntervalSince(record.date)))
                if let via = connection.via {
                    // Destinations behind a proxy were not visible in earlier versions, so this only speaks for the records.
                    result[record.id] = AuditEscalation(kind: .newDestination, evidenceID: connection.id, basisTemplate: "%{0} 秒后，%{1} 经 %{3} 连上了 %{2}；AI Lock 以前没见过这个 AI 启动的程序连这个地址",
                                                        basisArguments: [seconds, connection.application, connection.destination, via])
                } else {
                    result[record.id] = AuditEscalation(kind: .newDestination, evidenceID: connection.id, basisTemplate: "%{0} 秒后，%{1} 连上了 %{2}；这个 AI 启动的程序以前没连过这个地址",
                                                        basisArguments: [seconds, connection.application, connection.remote])
                }
            }
        }
        return result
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
    /// Newest-first input. Programs talking to each other on this Mac open thousands of sockets an hour; the
    /// connections an escalation rests on must outlive them, or the alert would quietly fade with its evidence.
    static func trim(network records: [NetworkAuditRecord], limit: Int, now: Date = Date(), days: Double = 7) -> [NetworkAuditRecord] {
        let cutoff = now.addingTimeInterval(-days * 86400)
        let kept = records.filter { $0.date > cutoff }
        guard kept.count > limit else { return kept }
        var room = max(0, limit - kept.lazy.filter(\.isOutboundCandidate).count)
        return Array(kept.filter { record in
            if record.isOutboundCandidate { return true }
            guard room > 0 else { return false }
            room -= 1
            return true
        }.prefix(limit))
    }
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
        case .off: return "关闭防护"
        case .observe: return "只记录"
        case .ask: return "询问我"
        case .enforce: return "自动拦截"
        }
    }
    var detail: String {
        switch self {
        case .off: return "不询问也不拦截，危险操作只出现在记录里。"
        case .observe: return "AI 访问受保护位置时只记录，不打扰你，也不拦截。"
        case .ask: return "AI 访问受保护位置时先暂停，弹窗让你选择放行还是拦截。"
        case .enforce: return "AI 访问受保护位置时直接拦截，不再询问。"
        }
    }
}

enum AuditProtectedCategory: String, Codable, CaseIterable, Identifiable {
    case ssh, cloud, gitCredentials, gpg, containers, packageTokens, launchItems, shellStartup, agentConfiguration
    case agentSockets, dockerSocket
    case privilegeCommands, credentialCommands, systemConfigurationCommands, automationCommands, uploadCommands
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
        case .ssh, .cloud, .gitCredentials, .gpg, .containers, .packageTokens, .launchItems, .shellStartup, .agentConfiguration: return .location
        case .agentSockets, .dockerSocket: return .socket
        case .privilegeCommands, .credentialCommands, .systemConfigurationCommands, .automationCommands, .uploadCommands: return .command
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
        case .shellStartup: return "终端启动脚本与 Git 全局配置（.zshrc / .bash_profile / .gitconfig，只限写入）"
        case .agentConfiguration: return "AI 工具的配置文件（钩子、MCP 插件与审批设置，只限写入）"
        case .agentSockets: return "密钥代理 socket（ssh-agent / gpg-agent / 1Password）"
        case .dockerSocket: return "Docker 守护进程 socket（等同 root 权限）"
        case .privilegeCommands: return "提权与账户命令（sudo / su / dscl / sysadminctl）"
        case .credentialCommands: return "钥匙串与密钥代理命令（security / ssh-add）"
        case .systemConfigurationCommands: return "系统配置与持久化命令（launchctl / profiles / spctl / tccutil / crontab…）"
        case .automationCommands: return "自动化与属性命令（osascript / xattr）"
        case .uploadCommands: return "用命令上传文件（curl / wget / scp / sftp / rsync / rclone / nc）"
        case .selfProtection: return "防止 AI 结束或篡改 AI Lock"
        }
    }
    /// Commands that AI tools legitimately run for themselves (Claude Code stores its login in the keychain via
    /// `security`; agents commonly call launchctl and osascript) stay off until the user opts in. Self-protection is
    /// off because deploying or restarting AI Lock from an AI tool is exactly what it refuses.
    var enabledByDefault: Bool { [.ssh, .cloud, .gitCredentials, .launchItems, .shellStartup, .agentConfiguration, .agentSockets, .privilegeCommands, .uploadCommands].contains(self) }
    var note: String? {
        switch self {
        case .launchItems: return "AI 仍可读取和列出启动项配置；拒绝的是创建、改写、重命名或删除，即植入开机自启的常见手法。"
        case .shellStartup: return "以后每次打开终端、执行 git，都会自动运行里面的命令。AI 运行的安装脚本常会往里加 PATH，这时也会先问你。读取照常放行。"
        case .agentConfiguration: return "包括 Claude Code、Codex、Cursor、Gemini CLI、Windsurf、OpenCode 和 Claude 桌面版的设置与 MCP 配置。AI 工具自己保存设置不受影响；拦截的是 AI 运行的命令改写它们，例如加入自动执行的钩子、新的 MCP 插件或关掉审批。"
        case .agentSockets: return "系统自带的 ssh 可以使用密钥代理，因此 AI 发起的 git push 仍可通过代理认证；拦截的是其他程序直接连接代理（如 ssh-add -l）。"
        case .dockerSocket: return "开启拦截后 AI 进程树无法使用 docker 命令。"
        case .credentialCommands: return "Claude Code 等工具自身也用 security 读写登录凭据；开启拦截可能影响其登录。"
        case .systemConfigurationCommands: return "包含 launchctl / profiles / spctl / tccutil / nvram / systemsetup / kmutil / csrutil / crontab。"
        case .uploadCommands: return "只在命令行能看出要往其他机器发送数据时才询问，例如 curl -T / -F / -d @文件、scp 和 rsync 传到远程主机、nc 直连；下载和发往本机的请求不受影响。程序自己联网上传不经过这些命令，大量上传会在「网络活动」提醒。"
        case .selfProtection: return "阻止 AI 进程树结束、挂起或调试 AI Lock 与审计扩展，改写应用包、历史数据和偏好设置。在 AI 工具中部署或重启 AI Lock 前请先取消此项；用 AppleScript 让应用退出不在拦截范围内。"
        default: return nil
        }
    }
    /// `appBundle` is the running host bundle, so a development build protects itself rather than /Applications.
    func targets(home: String, appBundle: String = "/Applications/AILock.app") -> AuditProtectionTargets {
        switch self {
        case .ssh:
            return AuditProtectionTargets(directories: [home + "/.ssh"], owners: [
                AuditOwnerRule(rule: home + "/.ssh", executables: AuditOwnerRule.sshTools),
                // An IdentityAgent socket kept inside ~/.ssh; ssh-add talking to it is still an agent request.
                AuditOwnerRule(rule: home + "/.ssh", executables: [AuditOwnerRule.ssh], socket: true)
            ])
        case .cloud: return AuditProtectionTargets(directories: [home + "/.aws", home + "/.azure", home + "/.config/gcloud"])
        case .gitCredentials: return AuditProtectionTargets(files: [home + "/.git-credentials", home + "/.netrc"])
        case .gpg: return AuditProtectionTargets(directories: [home + "/.gnupg"])
        case .containers: return AuditProtectionTargets(directories: [home + "/.docker", home + "/.kube"])
        case .packageTokens: return AuditProtectionTargets(files: [home + "/.npmrc", home + "/.pypirc"])
        case .launchItems: return AuditProtectionTargets(writeDirectories: [home + "/Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons"])
        case .shellStartup:
            let names = [".zshrc", ".zprofile", ".zshenv", ".zlogin", ".zlogout", ".bashrc", ".bash_profile", ".bash_login", ".profile", ".gitconfig",
                         ".config/fish/config.fish", ".config/git/config"]
            return AuditProtectionTargets(writeFiles: names.map { home + "/" + $0 })
        case .agentConfiguration: return AuditProtectionTargets(toolConfigFiles: AuditPathRules.agentConfigFiles.map { home + "/" + $0 })
        case .agentSockets:
            // launchd publishes ssh-agent under a random per-session directory; the name is stable.
            let sockets = [
                AuditSocketRule(prefix: "/private/var/run/com.apple.launchd.", name: "Listeners"),
                AuditSocketRule(prefix: "/private/tmp/com.apple.launchd.", name: "Listeners"),
                AuditSocketRule(prefix: home + "/.gnupg/", name: "S.gpg-agent"),
                AuditSocketRule(prefix: "/private/var/run/user/", name: "S.gpg-agent"),
                AuditSocketRule(prefix: home + "/Library/Group Containers/2BUA8C4S2C.com.1password/t/", name: "agent.sock"),
                AuditSocketRule(prefix: home + "/.1password/", name: "agent.sock")
            ]
            // ssh signs in through whichever agent SSH_AUTH_SOCK or IdentityAgent names; that is how git push authenticates.
            return AuditProtectionTargets(sockets: sockets, owners: sockets.map { AuditOwnerRule(rule: $0.pattern, executables: [AuditOwnerRule.ssh], socket: true) })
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
        case .uploadCommands: return AuditProtectionTargets(uploads: true)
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
    /// Command lines of the upload tools are parsed at exec; see AuditUpload.
    var uploads = false
    var owners: [AuditOwnerRule] = []
    /// Reading stays allowed; any change is restricted.
    var writeFiles: [String] = []
    /// Like `writeFiles`, but the AI tool's own process may still save its settings.
    var toolConfigFiles: [String] = []
}

/// The programs a protected location belongs to. ssh reads ~/.ssh and signs in through the key agent, so `git push`
/// from an AI keeps working while `cat ~/.ssh/id_rsa` is still stopped. The right covers that location only, and the
/// extension grants it to Apple platform binaries alone, so a look-alike copied elsewhere gets nothing.
struct AuditOwnerRule: Codable, Equatable {
    /// A protected location or socket pattern, as `AuditProtectionPolicy.rule(for:)` names it.
    var rule: String
    var executables: [String]
    /// Socket rules and file rules are kept apart: owning the ~/.ssh files does not make ssh-add an agent client.
    var socket = false
    static let ssh = "/usr/bin/ssh"
    static let sshTools = [ssh, "/usr/bin/ssh-add", "/usr/bin/ssh-keygen"]
    /// `ssh -F file` parses another file as its configuration and echoes every line it cannot parse, so a private key
    /// named there comes out on the terminal. Such an ssh loses its owner right for its lifetime, whatever the file
    /// turns out to be: a symlink can be swapped after the command line was checked. ~/.ssh/config is read anyway.
    /// Options may follow the destination; the next operand starts the remote command, whose arguments are not ssh's.
    static func revokes(executable: String, arguments: [String]) -> Bool {
        guard executable == ssh else { return false }
        var index = 1, operands = 0
        while index < arguments.count, operands < 2 {
            let argument = arguments[index]; index += 1
            if argument == "--" { break }
            guard argument.count > 1, argument.hasPrefix("-") else { operands += 1; continue }
            var options = Substring(argument.dropFirst())
            while let option = options.first {
                options = options.dropFirst()
                guard sshValuedOptions.contains(option) else { continue }
                var value = String(options)
                if value.isEmpty, index < arguments.count { value = arguments[index]; index += 1 }
                if option == "F", !(value.hasSuffix("/.ssh/config") && !value.contains("/../")) { return true }
                break
            }
        }
        return false
    }
    private static let sshValuedOptions = Set("BbcDEeFIiJLlmOoPpQRSWw")
}

/// Host-side settings; the extension only receives the expanded AuditProtectionPolicy.
struct AuditProtectionSettings: Codable, Equatable {
    /// Asking is the default: a risky request reaches the user before it happens, and nobody has to find a setting first.
    var mode: AuditProtectionMode = .ask
    var categories: [AuditProtectedCategory] = AuditProtectedCategory.allCases.filter(\.enabledByDefault)
    var exceptions: [String] = []
    /// An ask-mode request nobody answers in time is blocked rather than allowed.
    var timeoutBlocks = false
    /// Bumped when a default-on category is added, so settings saved before it get the category the way new installs do.
    var revision = Self.currentRevision
    static let currentRevision = 3
    private enum CodingKeys: String, CodingKey { case mode, categories, exceptions, timeoutBlocks, revision }
    init(mode: AuditProtectionMode = .ask, categories: [AuditProtectedCategory] = AuditProtectedCategory.allCases.filter(\.enabledByDefault),
         exceptions: [String] = []) {
        self.mode = mode; self.categories = categories; self.exceptions = exceptions
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = try values.decode(AuditProtectionMode.self, forKey: .mode)
        categories = try values.decode([AuditProtectedCategory].self, forKey: .categories)
        exceptions = try values.decode([String].self, forKey: .exceptions)
        timeoutBlocks = try values.decodeIfPresent(Bool.self, forKey: .timeoutBlocks) ?? false
        let saved = try values.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        if saved < 2, !categories.contains(.uploadCommands) { categories.append(.uploadCommands) }
        // ssh used to be excepted from every rule, which let `ssh -F ~/.aws/credentials` print another tool's secrets;
        // owner rules now give it ~/.ssh and the key agent only.
        if saved < 3 {
            exceptions.removeAll { $0 == AuditOwnerRule.ssh }
            for added in [AuditProtectedCategory.shellStartup, .agentConfiguration] where !categories.contains(added) { categories.append(added) }
        }
    }
    func policy(home: String, appBundle: String = "/Applications/AILock.app") -> AuditProtectionPolicy {
        let selected = AuditProtectedCategory.allCases.filter(categories.contains).map { $0.targets(home: home, appBundle: appBundle) }
        return AuditProtectionPolicy(mode: mode, directories: selected.flatMap(\.directories), files: selected.flatMap(\.files), exceptions: exceptions,
                                     sockets: selected.flatMap(\.sockets), executables: selected.flatMap(\.executables),
                                     writeDirectories: selected.flatMap(\.writeDirectories), writeExemptions: selected.flatMap(\.writeExemptions),
                                     processes: selected.flatMap(\.processes), preferenceDomains: selected.flatMap(\.preferenceDomains),
                                     uploads: selected.contains(where: \.uploads), owners: selected.flatMap(\.owners),
                                     writeFiles: selected.flatMap(\.writeFiles), toolConfigFiles: selected.flatMap(\.toolConfigFiles), timeoutBlocks: timeoutBlocks)
    }
}

enum AuditProtectionDecision: Equatable { case allow, observe, ask, deny }

/// What an AUTH event asks permission for: a read-only open, any other file access (write, create, rename,
/// link, clone, copy, delete, truncate), the program about to be executed, a command line that uploads data, the
/// socket being connected, a signal, suspension or task-port request aimed at a process (named by its executable),
/// or a `defaults` change of a domain.
enum AuditProtectionRequest: Equatable {
    case read([String])
    case files([String])
    case exec(String)
    case upload(AuditUpload)
    case socket(String)
    case process(String)
    case preferences(String)
    /// For an upload: what is sent, then where it goes.
    var paths: [String] {
        switch self {
        case .read(let paths), .files(let paths): return paths
        case .exec(let path), .socket(let path), .process(let path), .preferences(let path): return [path]
        case .upload(let upload): return [upload.source, upload.host]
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
    var uploads = false
    var owners: [AuditOwnerRule] = []
    var writeFiles: [String] = []
    var toolConfigFiles: [String] = []
    var timeoutBlocks = false
    struct Invalid: LocalizedError { let errorDescription: String? }
    private enum CodingKeys: String, CodingKey {
        case mode, directories, files, exceptions, sockets, executables, writeDirectories, writeExemptions, processes, preferenceDomains, uploads, owners, writeFiles, toolConfigFiles,
             timeoutBlocks
    }
    init(mode: AuditProtectionMode, directories: [String], files: [String], exceptions: [String], sockets: [AuditSocketRule] = [], executables: [String] = [],
         writeDirectories: [String] = [], writeExemptions: [String] = [], processes: [String] = [], preferenceDomains: [String] = [], uploads: Bool = false,
         owners: [AuditOwnerRule] = [], writeFiles: [String] = [], toolConfigFiles: [String] = [], timeoutBlocks: Bool = false) {
        self.mode = mode; self.directories = directories; self.files = files; self.exceptions = exceptions
        self.sockets = sockets; self.executables = executables; self.writeDirectories = writeDirectories; self.writeExemptions = writeExemptions
        self.processes = processes; self.preferenceDomains = preferenceDomains; self.uploads = uploads; self.owners = owners
        self.writeFiles = writeFiles; self.toolConfigFiles = toolConfigFiles; self.timeoutBlocks = timeoutBlocks
    }
    /// Policies from an older host omit the socket, command, write-only, self-protection, upload, owner and configuration rules; they must still decode.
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
        uploads = try values.decodeIfPresent(Bool.self, forKey: .uploads) ?? false
        owners = try values.decodeIfPresent([AuditOwnerRule].self, forKey: .owners) ?? []
        writeFiles = try values.decodeIfPresent([String].self, forKey: .writeFiles) ?? []
        toolConfigFiles = try values.decodeIfPresent([String].self, forKey: .toolConfigFiles) ?? []
        timeoutBlocks = try values.decodeIfPresent(Bool.self, forKey: .timeoutBlocks) ?? false
    }
    /// Shallow roots are rejected: every open under a protected prefix waits for an AUTH decision.
    func validated() throws -> AuditProtectionPolicy {
        func valid(_ path: String, depth: Int) -> Bool {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            return path.hasPrefix("/") && path.utf8.count <= 1024 && !path.contains("\0") && parts.count >= depth
                && !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
        }
        guard directories.count <= 32, files.count <= 32, exceptions.count <= 64, sockets.count <= 32, executables.count <= 64, writeDirectories.count <= 32,
              writeExemptions.count <= 16, processes.count <= 8, preferenceDomains.count <= 8, writeFiles.count <= 32, toolConfigFiles.count <= 32 else {
            throw Invalid(errorDescription: "保护规则数量超过上限")
        }
        guard (directories + files + writeFiles + toolConfigFiles).allSatisfy({ valid($0, depth: 3) }) else { throw Invalid(errorDescription: "受保护位置必须是用户目录下的绝对路径") }
        // /Library/LaunchAgents is two levels deep; its opens are rare enough that a shallower root is acceptable.
        guard writeDirectories.allSatisfy({ valid($0, depth: 2) }) else { throw Invalid(errorDescription: "受保护位置必须是用户目录下的绝对路径") }
        guard writeExemptions.allSatisfy({ valid($0, depth: 3) }) else { throw Invalid(errorDescription: "受保护位置必须是用户目录下的绝对路径") }
        guard exceptions.allSatisfy({ valid($0, depth: 2) }) else { throw Invalid(errorDescription: "例外程序必须是绝对路径") }
        guard executables.allSatisfy({ valid($0, depth: 2) }) else { throw Invalid(errorDescription: "受限命令必须是绝对路径") }
        guard processes.allSatisfy({ valid($0, depth: 2) }) else { throw Invalid(errorDescription: "受保护进程必须是绝对路径") }
        guard owners.count <= 16, owners.allSatisfy({ $0.executables.count <= 8 && $0.executables.allSatisfy { valid($0, depth: 2) } }) else {
            throw Invalid(errorDescription: "属主程序必须是绝对路径")
        }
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
        guard mode == .off || uploads || !(directories.isEmpty && files.isEmpty && sockets.isEmpty && executables.isEmpty && writeDirectories.isEmpty
                                && processes.isEmpty && preferenceDomains.isEmpty && writeFiles.isEmpty && toolConfigFiles.isEmpty) else {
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
        return writeFiles.contains(path) ? path : writeDirectories.first { path.hasPrefix($0 + "/") }
    }
    private func toolConfigRule(_ path: String) -> String? {
        let path = Self.canonical(path)
        return toolConfigFiles.contains(path) ? path : nil
    }
    /// Renaming or cloning a protected folder, or any folder above a protected location, moves or copies what is
    /// inside without an event on a path under the protected prefix.
    private func containerRule(_ path: String) -> String? {
        let path = Self.canonical(path)
        guard path.count > 1 else { return nil }
        let folders = directories + writeDirectories
        return folders.first { $0 == path } ?? (folders + files + writeFiles + toolConfigFiles).first { $0.hasPrefix(path + "/") }
    }
    /// Protected folders themselves, for the extension to receive events that name the folder rather than a path inside it.
    var protectedFolders: [String] { (directories + writeDirectories).reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
    /// Every folder above a protected location, root excluded.
    var protectedAncestors: [String] {
        var ancestors: [String] = []
        for target in directories + writeDirectories + files + writeFiles + toolConfigFiles {
            var parent = (target as NSString).deletingLastPathComponent
            while parent.count > 1 {
                if !ancestors.contains(parent) { ancestors.append(parent) }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return ancestors.filter { !protectedFolders.contains($0) }
    }
    func protects(_ path: String) -> Bool { readRule(path) != nil }
    func protectsWrites(_ path: String) -> Bool { writeRule(path) != nil }
    func restricts(socket path: String) -> Bool { rule(for: .socket(path)) != nil }
    func restricts(executable path: String) -> Bool { executables.contains(path) }
    /// The configured rule a request falls under, or nil when none applies. It is what the user is asked about in
    /// "ask" mode and the key a remembered answer is stored under.
    func rule(for request: AuditProtectionRequest) -> String? { rules(for: request, aiToolItself: false).first }
    /// Every rule a request touches: a copy out of ~/.ssh into ~/.aws touches two.
    private func rules(for request: AuditProtectionRequest, aiToolItself: Bool) -> [String] {
        switch request {
        case .read(let paths): return paths.compactMap(readRule)
        case .files(let paths):
            return paths.compactMap { readRule($0) ?? writeRule($0) ?? (aiToolItself ? nil : toolConfigRule($0)) ?? containerRule($0) }
        case .exec(let target): return executables.contains(target) ? [target] : []
        case .upload(let upload): return uploads ? ["upload:" + upload.host] : []
        case .socket(let path): return [sockets.first { $0.matches(path) }?.pattern ?? readRule(path)].compactMap { $0 }
        case .process(let path): let path = Self.canonical(path); return processes.contains(path) ? [path] : []
        case .preferences(let domain): return [preferenceDomains.first { $0.caseInsensitiveCompare(domain) == .orderedSame }].compactMap { $0 }
        }
    }
    func decision(paths: [String], executable: String, attributedToAI: Bool) -> AuditProtectionDecision {
        decision(.files(paths), executable: executable, attributedToAI: attributedToAI)
    }
    /// `ownerRights` is false for a process that may not use owner rules: not an Apple platform binary, or an ssh
    /// told to read another configuration file. `aiToolItself` is the AI tool's own process (Claude Code, not the
    /// shell it started), which may save its own settings.
    func decision(_ request: AuditProtectionRequest, executable: String, ownerRights: Bool = true, aiToolItself: Bool = false,
                  attributedToAI: Bool) -> AuditProtectionDecision {
        let matched = rules(for: request, aiToolItself: aiToolItself)
        guard mode != .off, attributedToAI, !exceptions.contains(executable), !matched.isEmpty else { return .allow }
        var socket = false
        if case .socket = request { socket = true }
        if ownerRights, matched.allSatisfy({ rule in owners.contains { $0.socket == socket && $0.rule == rule && $0.executables.contains(executable) } }) {
            return .allow
        }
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
    /// The AI tool as people know it (Claude Code), not the command that made the request.
    let application: String
    let executable: String
    let path: String
    let destination: String?
    let action: String
    let rule: String
    let lineage: [String]
    let threat: AuditThreat
    /// Set for uploads: what is sent and where, in one line ("curl: id_rsa → example.com").
    let upload: String?
    /// The AI tree ran a file it had just downloaded; earlier "always allow" answers do not cover it.
    let tainted: Bool
    init?(_ payload: [String: Any]) {
        guard payload["kind"] as? String == "auth-prompt", let id = payload["promptID"] as? String, let respondBy = payload["respondBy"] as? Double,
              let record = FileAuditRecord(payload.merging(["kind": "auth"]) { $1 }) else { return nil }
        self.id = id
        self.respondBy = Date(timeIntervalSince1970: respondBy)
        application = record.aiTool
        executable = record.executable
        path = record.path
        destination = record.destination
        action = record.actionTitle ?? record.kind
        rule = payload["rule"] as? String ?? record.path
        lineage = record.attribution?.lineage ?? []
        threat = record.threat ?? .protectedLocation
        upload = record.action == "upload" ? record.detail : nil
        tainted = payload["tainted"] as? Bool ?? false
    }
}

// MARK: - AI behaviour

/// One tool call an AI agent reported through its hook. Metadata only: tool output and file contents are never kept.
struct AgentHookRecord: Identifiable {
    let id: String
    let date: Date
    let provider: String
    let sessionID: String
    let callID: String
    let tool: String
    let workingDirectory: String
    let path: String
    let command: String
    /// URL, search query or search pattern the call named.
    let target: String
    let outcome: String
    let decision: String
    let reason: String
}

/// What an AI tool did, in words that need no knowledge of tool names.
enum AIBehaviorKind: String, CaseIterable, Identifiable {
    case read, modify, delete, command, install, plugin, web, download, upload
    var id: String { rawValue }
    var title: String {
        switch self {
        case .read: return "读取文件"
        case .modify: return "修改文件"
        case .delete: return "删除文件"
        case .command: return "运行命令"
        case .install: return "安装软件"
        case .plugin: return "调用插件"
        case .web: return "访问网页"
        case .download: return "下载文件"
        case .upload: return "上传文件"
        }
    }
    var symbol: String {
        switch self {
        case .read: return "doc.text"
        case .modify: return "square.and.pencil"
        case .delete: return "trash"
        case .command: return "terminal"
        case .install: return "shippingbox"
        case .plugin: return "puzzlepiece.extension"
        case .web: return "globe"
        case .download: return "arrow.down.circle"
        case .upload: return "arrow.up.circle"
        }
    }
}

struct AIBehaviorEvent: Identifiable, Equatable {
    enum Source: String { case hook, audit }
    let id: String
    let date: Date
    let tool: String
    let kind: AIBehaviorKind
    /// What was acted on: a path, a command line, a URL, package names or a host. User content, never translated.
    let subject: String
    /// Chinese template for L10n.format and its arguments; empty when the subject says it all.
    var detail = ""
    var detailArguments: [String] = []
    /// The command line the event came from.
    var command = ""
    var workingDirectory = ""
    /// Chinese status for L10n.text ("失败", "未完成", "你已拦截"…); empty when it simply happened.
    var outcome = ""
    var source = Source.hook
    /// The agent's session id, for hook events; it ties an action to the instruction that led to it.
    var session = ""
}

/// One instruction the user typed to an AI tool, read from the tool's own session log.
struct AgentPrompt: Equatable, Identifiable {
    var id: String { session + "@" + String(date.timeIntervalSince1970) }
    let tool: String
    let session: String
    let date: Date
    let text: String
    let cwd: String
}

/// Claude Code keeps each session as JSON lines under ~/.claude/projects. Tool results, injected context and the
/// output of slash commands come back as "user" lines too; only what the person typed is an instruction.
enum ClaudeTranscript {
    private static let timestamps: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Complete lines only: a session still being written may end mid-line.
    static func prompts(in data: Data) -> [AgentPrompt] {
        data.split(separator: UInt8(ascii: "\n")).compactMap { line in
            guard line.count < 1_000_000, let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  object["type"] as? String == "user", object["isMeta"] as? Bool != true, object["isSidechain"] as? Bool != true,
                  let message = object["message"] as? [String: Any], let text = instruction(message["content"]),
                  let stamp = object["timestamp"] as? String, let date = timestamps.date(from: stamp) else { return nil }
            return AgentPrompt(tool: "Claude Code", session: object["sessionId"] as? String ?? "", date: date, text: String(text.prefix(300)),
                               cwd: object["cwd"] as? String ?? "")
        }
    }

    private static func instruction(_ content: Any?) -> String? {
        let text: String
        if let string = content as? String { text = string }
        else if let blocks = content as? [[String: Any]] {
            // A message with a tool result is the tool's answer, not the person's words.
            guard !blocks.contains(where: { $0["type"] as? String == "tool_result" }) else { return nil }
            text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        } else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = trimmed.range(of: "<command-name>"), let end = trimmed.range(of: "</command-name>", range: start.upperBound..<trimmed.endIndex) {
            return String(trimmed[start.upperBound..<end.lowerBound])
        }
        guard !trimmed.isEmpty, !trimmed.hasPrefix("<"), !trimmed.hasPrefix("[Request interrupted"), !trimmed.hasPrefix("Caveat:") else { return nil }
        return trimmed
    }
}

/// The actions that followed one instruction, newest first; `prompt` is nil for actions no instruction explains.
struct AIBehaviorGroup: Identifiable {
    var id: String { prompt?.id ?? "unprompted" }
    let prompt: AgentPrompt?
    var events: [AIBehaviorEvent]
}

/// One plain-language finding about how an AI tool is set up on this Mac.
struct AgentConfigFinding: Identifiable, Equatable {
    enum Level: Int, Comparable {
        case info, caution, danger
        static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }
    }
    var id: String { tool + "|" + title + "|" + subject }
    let tool: String
    let level: Level
    /// Chinese, for L10n.text.
    let title: String
    /// User content: a server name, a command, a file.
    let subject: String
    /// Chinese, for L10n.text.
    let detail: String
}

/// An MCP server an AI tool starts or connects to, as its configuration names it.
struct AgentMCPServer: Equatable, Identifiable {
    var id: String { tool + "|" + name + "|" + launch }
    let tool: String
    let name: String
    /// Command line, or URL for a remote server.
    let launch: String
    let remote: Bool
    /// Arguments one by one, where the configuration lists them.
    var args: [String] = []
    /// `launch` for the screen, with keys and tokens masked.
    var shown: String { AgentConfigAudit.masked(launch) }
}

/// Findings of the same kind shown as one row; the row opens to list each of them.
struct AgentConfigGroup: Identifiable, Equatable {
    var id: String { findings[0].title }
    var findings: [AgentConfigFinding]
    var tools: [String] {
        var seen = Set<String>()
        return findings.map(\.tool).filter { seen.insert($0).inserted }
    }

    /// Keeps the order the findings come in, so the most serious kind stays first.
    static func groups(_ findings: [AgentConfigFinding]) -> [AgentConfigGroup] {
        var groups: [AgentConfigGroup] = []
        for finding in findings {
            if let index = groups.firstIndex(where: { $0.id == finding.title }) { groups[index].findings.append(finding) }
            else { groups.append(AgentConfigGroup(findings: [finding])) }
        }
        return groups
    }
}

/// Reads AI tools' configuration for settings that widen what an AI may do without asking, and for the MCP servers
/// they load. Only what the files say: whether a setting is in effect also depends on flags and project files.
enum AgentConfigAudit {
    struct File {
        let tool: String
        let path: String
        let contents: String
        /// Another account on this Mac can open the file.
        var readableByOthers = false
    }

    static func review(_ files: [File], knownServers: Set<String>, home: String = NSHomeDirectory()) -> (findings: [AgentConfigFinding], servers: [AgentMCPServer]) {
        var findings: [AgentConfigFinding] = []
        var servers: [AgentMCPServer] = []
        for file in files {
            findings += secretFindings(file, home: home)
            if file.path.hasSuffix(".toml") {
                findings += codexSettings(file)
                servers += codexServers(file)
                continue
            }
            guard let object = try? JSONSerialization.jsonObject(with: Data(file.contents.utf8)) as? [String: Any] else { continue }
            if file.path.hasSuffix("/.claude/settings.json") { findings += claudeSettings(object, tool: file.tool) }
            servers += jsonServers(object, tool: file.tool)
            // ~/.claude.json keeps servers per project as well as for the user.
            if let projects = object["projects"] as? [String: Any] {
                for case let project as [String: Any] in projects.values { servers += jsonServers(project, tool: file.tool) }
            }
        }
        var seen = Set<String>()
        servers = servers.filter { seen.insert($0.id).inserted }
        for server in servers {
            if !knownServers.contains(server.id) {
                findings.append(AgentConfigFinding(tool: server.tool, level: .caution, title: "新增了 MCP 插件", subject: server.name + "：" + server.shown,
                                                   detail: "插件能替 AI 读写文件、联网或运行命令。确认是你自己装的，就点「知道了」。"))
            }
            if floats(server) {
                findings.append(AgentConfigFinding(tool: server.tool, level: .info, title: "插件每次启动都下载最新版本", subject: server.name + "：" + server.shown,
                                                   detail: "没有固定版本号，插件的内容可能在你不知道的时候变了。"))
            }
            if let scope = wideScope(server, home: home) {
                findings.append(AgentConfigFinding(tool: server.tool, level: .caution, title: "插件能访问的文件范围过大", subject: server.name + "：" + scope,
                                                   detail: "密钥、照片和文档都在这个范围里。建议只开放需要用到的项目文件夹。"))
            }
            if let address = unencrypted(server) {
                findings.append(AgentConfigFinding(tool: server.tool, level: .caution, title: "远程插件没有加密", subject: server.name + "：" + address,
                                                   detail: "传输的内容可能被偷看或篡改。能用 https:// 地址就换成 https://。"))
            }
        }
        return (findings.sorted { $0.level == $1.level ? $0.id < $1.id : $0.level > $1.level }, servers)
    }

    static func claudeSettings(_ object: [String: Any], tool: String) -> [AgentConfigFinding] {
        var findings: [AgentConfigFinding] = []
        let permissions = object["permissions"] as? [String: Any] ?? [:]
        if permissions["defaultMode"] as? String == "bypassPermissions" {
            findings.append(AgentConfigFinding(tool: tool, level: .danger, title: "默认跳过所有确认", subject: "permissions.defaultMode", detail: "AI 改文件、运行命令都不会先问你。"))
        }
        let allowed = permissions["allow"] as? [String] ?? []
        if let everything = allowed.first(where: { ["Bash", "Bash(*)", "Bash(*:*)", "Bash(:*)"].contains($0) }) {
            findings.append(AgentConfigFinding(tool: tool, level: .danger, title: "允许不经确认运行任何命令", subject: everything, detail: "AI 想运行什么命令都不会先问你。"))
        } else {
            let stopped = ((permissions["deny"] as? [String] ?? []) + (permissions["ask"] as? [String] ?? [])).compactMap(commandPrefix)
            for rule in allowed where isRisky(rule, stopped: stopped) {
                findings.append(AgentConfigFinding(tool: tool, level: .caution, title: "有危险的命令不用确认就能运行", subject: rule,
                                                   detail: "这类命令能删文件、联网传数据或运行任意代码，最好每次都先问你。"))
            }
        }
        if let base = (object["env"] as? [String: Any])?["ANTHROPIC_BASE_URL"] as? String, let finding = endpointFinding(base, tool: tool) { findings.append(finding) }
        if object["skipDangerousModePermissionPrompt"] as? Bool == true {
            findings.append(AgentConfigFinding(tool: tool, level: .caution, title: "进入危险模式前不再提醒", subject: "skipDangerousModePermissionPrompt",
                                               detail: "用跳过确认的方式启动时，连提醒都不会出现。"))
        }
        if object["enableAllProjectMcpServers"] as? Bool == true {
            findings.append(AgentConfigFinding(tool: tool, level: .caution, title: "自动启用项目里的所有 MCP 插件", subject: "enableAllProjectMcpServers",
                                               detail: "打开别人的项目时，项目自带的插件不经确认就会运行。"))
        }
        let commands = hookCommands(object["hooks"]).filter { !$0.contains("--ailock-agent-hook") }
        if !commands.isEmpty {
            findings.append(AgentConfigFinding(tool: tool, level: .info, title: "设置了会自动运行的钩子", subject: commands.prefix(3).joined(separator: "\n"),
                                               detail: "这些命令会在 AI 每次调用工具前后自动运行。确认都是你自己加的。"))
        }
        return findings
    }

    private static func hookCommands(_ value: Any?) -> [String] {
        if let dictionary = value as? [String: Any] {
            if dictionary["type"] as? String == "command", let command = dictionary["command"] as? String { return [command] }
            return dictionary.values.flatMap(hookCommands)
        }
        if let array = value as? [Any] { return array.flatMap(hookCommands) }
        return []
    }

    static func codexSettings(_ file: File) -> [AgentConfigFinding] {
        var findings: [AgentConfigFinding] = []
        for (key, value) in tomlValues(file.contents) {
            if key == "approval_policy", value == "never" {
                findings.append(AgentConfigFinding(tool: file.tool, level: .danger, title: "关掉了审批", subject: "approval_policy = \"never\"", detail: "命令直接运行，不会先问你。"))
            }
            if key == "sandbox_mode", value == "danger-full-access" {
                findings.append(AgentConfigFinding(tool: file.tool, level: .danger, title: "关掉了沙箱", subject: "sandbox_mode = \"danger-full-access\"",
                                                   detail: "AI 运行的命令能读写整台电脑，也能随意联网。"))
            }
        }
        if let base = codexEndpoint(file.contents), let finding = endpointFinding(base, tool: file.tool) { findings.append(finding) }
        var seen = Set<String>()
        return findings.filter { seen.insert($0.id).inserted }
    }

    /// The address Codex sends requests to, when the configuration changes it: the selected provider's, or OpenAI's own override.
    private static func codexEndpoint(_ text: String) -> String? {
        var section = "", provider = "openai", override: String?
        var addresses: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("[") { section = line.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).replacingOccurrences(of: "\"", with: ""); continue }
            guard let (key, value) = tomlValues(line).first else { continue }
            if section.isEmpty, key == "model_provider" { provider = value }
            if section.isEmpty, key == "openai_base_url" { override = value }
            if section.hasPrefix("model_providers."), key == "base_url" { addresses[String(section.dropFirst("model_providers.".count))] = value }
        }
        return addresses[provider] ?? (provider == "openai" ? override : nil)
    }

    // MARK: Request address

    static func endpointFinding(_ address: String, tool: String) -> AgentConfigFinding? {
        guard let url = URLComponents(string: address.trimmingCharacters(in: .whitespaces)), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if ["anthropic.com", "openai.com", "chatgpt.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return nil }
        // Scheme, host and port only: the rest may carry a key.
        let shown = (url.scheme ?? "https") + "://" + host + (url.port.map { ":\($0)" } ?? "")
        if isLoopback(host) {
            return AgentConfigFinding(tool: tool, level: .info, title: "AI 的请求经过本机的转发程序", subject: shown,
                                      detail: "对话和代码先交给这台电脑上的程序，再由它决定发到哪里。确认这个程序是你自己装的。")
        }
        return AgentConfigFinding(tool: tool, level: .caution, title: "AI 的请求发往非官方地址", subject: shown,
                                  detail: "你的对话、代码和 AI 读到的文件都会经过这个地址。确认它是你信任的服务。")
    }

    private static func isLoopback(_ host: String) -> Bool {
        let host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host == "localhost" || host == "::1" || host == "0.0.0.0" || host.hasPrefix("127.")
    }

    /// This Mac or the local network.
    private static func isLocal(_ host: String) -> Bool {
        if isLoopback(host) || host.hasSuffix(".local") || !host.contains(".") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 10 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 169 && parts[1] == 254)
    }

    // MARK: Plug-in reach

    /// The argument that hands a plug-in the whole home folder or disk, also inside `--root=…` and `-v host:container`.
    static func wideScope(_ server: AgentMCPServer, home: String) -> String? {
        guard !server.remote else { return nil }
        let wide: Set<String> = ["/", "/Users", home, "~", "$HOME", "${HOME}"]
        for argument in server.args where !argument.contains("://") {
            let value = argument.hasPrefix("-") ? argument.split(separator: "=", maxSplits: 1).dropFirst().first.map(String.init) ?? "" : argument
            var path = value.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            if wide.contains(path) { return path }
        }
        return nil
    }

    /// The plain http:// address outside the local network a plug-in is reached at, directly or through mcp-remote.
    static func unencrypted(_ server: AgentMCPServer) -> String? {
        let addresses = server.remote ? [server.launch] : server.launch.contains("mcp-remote") ? server.args : []
        for address in addresses {
            guard let url = URLComponents(string: address), url.scheme?.lowercased() == "http", let host = url.host?.lowercased(), !isLocal(host) else { continue }
            return "http://" + host + (url.port.map { ":\($0)" } ?? "")
        }
        return nil
    }

    // MARK: Commands allowed without asking

    private static let riskyCommands: Set<String> = [
        "rm", "dd", "diskutil", "curl", "wget", "nc", "ssh", "scp", "rsync", "security", "launchctl", "crontab", "osascript",
        "python", "python3", "node", "ruby", "perl", "php", "bash", "sh", "zsh", "eval", "exec", "xargs", "npx", "bunx", "uvx", "pipx"
    ]

    /// Words before the trailing wildcard of `Bash(rm -f:*)` or `Bash(rm -f *)`; nil for exact commands and other tools.
    private static func commandPrefix(_ rule: String) -> [String]? {
        if rule == "Bash" { return [] }
        guard rule.hasPrefix("Bash("), rule.hasSuffix(")") else { return nil }
        var text = String(rule.dropFirst(5).dropLast())
        guard text.hasSuffix("*") else { return nil }
        text.removeLast()
        if text.hasSuffix(":") { text.removeLast() }
        return text.split(separator: " ").map(String.init)
    }

    /// The rule leaves what a risky command does open. `python3 tools/check.py *` runs one known script and is not counted.
    /// Deny and ask rules win over allow, so a rule they cover is not counted either.
    private static func isRisky(_ rule: String, stopped: [[String]]) -> Bool {
        guard let words = commandPrefix(rule), let first = words.first,
              !stopped.contains(where: { words.starts(with: $0) }) else { return false }
        let command = URL(fileURLWithPath: first).lastPathComponent
        if ["sudo", "su", "doas"].contains(command) { return true }
        return riskyCommands.contains(command) && words.dropFirst().allSatisfy { $0.hasPrefix("-") && $0 != "-m" }
    }

    // MARK: Keys in plain text

    private static let secretName = try! NSRegularExpression(pattern: "(api[_-]?key|access[_-]?key|token|secret|password|passwd|authorization)$", options: .caseInsensitive)
    private static let secretValue = try! NSRegularExpression(pattern: "(sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{16,}|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[A-Za-z0-9_-]{30,})")
    private static let secretAssignment = try! NSRegularExpression(
        pattern: "((?:api[_-]?key|access[_-]?key|token|secret|password|passwd|authorization)(?:\\s*[=:]\\s*|\\s+)(?:Bearer\\s+)?)([^\\s&\"'$]{8,})", options: .caseInsensitive)
    private static let tomlPair = try! NSRegularExpression(pattern: "[\"']?([A-Za-z0-9_.-]+)[\"']?\\s*=\\s*[\"']([^\"']*)[\"']")

    private static func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Hides keys inside a command line or address before it is shown.
    static func masked(_ text: String) -> String {
        let hidden = secretAssignment.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1••••")
        return secretValue.stringByReplacingMatches(in: hidden, range: NSRange(hidden.startIndex..., in: hidden), withTemplate: "••••")
    }

    /// A real key rather than a reference such as ${TOKEN} or a short placeholder a local proxy asks for.
    private static func isSecret(name: String, value: String) -> Bool {
        if matches(secretValue, value) { return true }
        guard matches(secretName, name) else { return false }
        let value = value.replacingOccurrences(of: "^(Bearer|Basic|token)\\s+", with: "", options: [.regularExpression, .caseInsensitive])
        return value.count >= 20 && !value.contains("$") && !value.contains("{") && !value.contains(" ") && value.contains(where: \.isNumber)
    }

    /// Names of the settings that hold a key, never the keys themselves.
    static func secretNames(_ file: File) -> [String] {
        var names: [String] = []
        func add(_ name: String, _ value: String) {
            if isSecret(name: name, value: value), !names.contains(name) { names.append(name) }
        }
        func walk(_ value: Any, _ name: String) {
            if let text = value as? String { add(name, text) }
            else if let table = value as? [String: Any] { for key in table.keys.sorted() { walk(table[key]!, key) } }
            else if let list = value as? [Any] {
                for (index, item) in list.enumerated() {
                    // `--api-key VALUE` and `--api-key=VALUE`
                    if let text = item as? String, text.hasPrefix("-"), let cut = text.firstIndex(of: "=") { add(String(text[..<cut]), String(text[text.index(after: cut)...])) }
                    else if index > 0, let flag = list[index - 1] as? String, flag.hasPrefix("-"), !flag.contains("=") { walk(item, flag) }
                    else { walk(item, name) }
                }
            }
        }
        if let object = try? JSONSerialization.jsonObject(with: Data(file.contents.utf8)) {
            walk(object, "")
        } else {
            for line in file.contents.split(whereSeparator: \.isNewline).map(String.init) where !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
                for match in tomlPair.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    if let name = Range(match.range(at: 1), in: line), let value = Range(match.range(at: 2), in: line) { add(String(line[name]), String(line[value])) }
                }
            }
        }
        return names
    }

    static func secretFindings(_ file: File, backup: Bool = false, home: String = NSHomeDirectory()) -> [AgentConfigFinding] {
        let names = secretNames(file)
        guard !names.isEmpty else { return [] }
        let path = file.path.hasPrefix(home + "/") ? "~" + file.path.dropFirst(home.count) : file.path
        let subject = path + "：" + names.prefix(4).joined(separator: ", ")
        if backup {
            return [AgentConfigFinding(tool: file.tool, level: file.readableByOthers ? .caution : .info, title: "旧的配置备份里留着密钥", subject: subject,
                                       detail: "备份不会自动清理。用不到就删掉，已经停用的密钥最好也去作废。")]
        }
        if file.readableByOthers {
            return [AgentConfigFinding(tool: file.tool, level: .caution, title: "配置里的密钥能被其他账户读到", subject: subject,
                                       detail: "密钥是明文保存的，这台电脑上的其他账户也能打开这个文件。建议把文件改成只有你能读。")]
        }
        return [AgentConfigFinding(tool: file.tool, level: .info, title: "配置里明文存着密钥", subject: subject,
                                   detail: "你运行的程序，包括 AI，都能读到它。能改用环境变量或网页登录的话更稳妥。")]
    }

    /// `key = "value"` lines of a TOML file; enough for the few settings checked here.
    private static func tomlValues(_ text: String) -> [(String, String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].hasPrefix("#") else { return nil }
            return (parts[0], parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
        }
    }

    static func codexServers(_ file: File) -> [AgentMCPServer] {
        var servers: [AgentMCPServer] = []
        var name: String?
        var command = "", args = "", url = "", list: [String] = []
        func finish() {
            if let name, !(command.isEmpty && url.isEmpty) {
                servers.append(AgentMCPServer(tool: file.tool, name: name, launch: url.isEmpty ? [command, args].filter { !$0.isEmpty }.joined(separator: " ") : url, remote: !url.isEmpty, args: list))
            }
            command = ""; args = ""; url = ""; list = []
        }
        for line in file.contents.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("[") {
                finish()
                let header = line.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                name = header.hasPrefix("mcp_servers.") && !header.dropFirst("mcp_servers.".count).contains(".") ? String(header.dropFirst("mcp_servers.".count)) : nil
                continue
            }
            guard name != nil else { continue }
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "command": command = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            case "args":
                list = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
                args = list.joined(separator: " ")
            case "url": url = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            default: break
            }
        }
        finish()
        return servers
    }

    static func jsonServers(_ object: [String: Any], tool: String) -> [AgentMCPServer] {
        let table = object["mcpServers"] as? [String: Any] ?? object["mcp"] as? [String: Any] ?? [:]
        return table.keys.sorted().compactMap { name in
            guard let server = table[name] as? [String: Any] else { return nil }
            if let url = server["url"] as? String ?? server["serverUrl"] as? String ?? server["httpUrl"] as? String {
                return AgentMCPServer(tool: tool, name: name, launch: url, remote: true)
            }
            let words = server["command"] as? [String] ?? []
            let command = server["command"] as? String ?? words.joined(separator: " ")
            let list = server["args"] as? [String] ?? Array(words.dropFirst())
            let args = (server["args"] as? [String] ?? []).joined(separator: " ")
            guard !command.isEmpty else { return nil }
            return AgentMCPServer(tool: tool, name: name, launch: [command, args].filter { !$0.isEmpty }.joined(separator: " "), remote: false, args: list)
        }
    }

    /// npx, bunx, uvx and pipx fetch the package each time; without a version it is whatever was published last.
    static func floats(_ server: AgentMCPServer) -> Bool {
        guard !server.remote else { return false }
        let words = server.launch.split(separator: " ").map(String.init)
        guard let runner = words.first.map({ URL(fileURLWithPath: $0).lastPathComponent }), ["npx", "bunx", "uvx", "pipx", "pnpx"].contains(runner) else { return false }
        let packages = words.dropFirst().filter { !$0.hasPrefix("-") && $0 != "run" && $0 != "dlx" }
        guard let package = packages.first else { return false }
        if package.hasSuffix("@latest") { return true }
        let versioned = package.dropFirst(package.hasPrefix("@") ? 1 : 0).contains("@") || package.contains("==")
        return !versioned
    }
}

/// Turns an agent's tool call into behaviour. Tool names differ per agent (Read, read_file, view, pre_read_code), so
/// they are matched by the words in them; shell commands are parsed for the deletes, transfers and installs inside.
enum AIBehaviorClassifier {
    struct Effect: Equatable {
        let kind: AIBehaviorKind
        let subject: String
        var detail = ""
        var arguments: [String] = []
    }

    static func effects(tool: String, path: String, command: String, target: String, workingDirectory: String) -> [Effect] {
        guard let kind = toolKind(tool, command: command) else { return [] }
        switch kind {
        case .command:
            guard !command.isEmpty else { return [] }
            return [Effect(kind: .command, subject: command)] + commandEffects(command, workingDirectory: workingDirectory)
        case .plugin:
            return [Effect(kind: .plugin, subject: pluginName(tool))]
        case .web:
            let value = target.isEmpty ? path : target
            if value.isEmpty { return [Effect(kind: .web, subject: tool)] }
            return [value.contains("://") || value.hasPrefix("www.") ? Effect(kind: .web, subject: value) : Effect(kind: .web, subject: value, detail: "搜索")]
        case .read:
            let subject = path.isEmpty ? (workingDirectory.isEmpty ? tool : workingDirectory) : path
            return [target.isEmpty ? Effect(kind: .read, subject: subject) : Effect(kind: .read, subject: subject, detail: "查找「%{0}」", arguments: [target])]
        default:
            return [Effect(kind: kind, subject: path.isEmpty ? tool : path)]
        }
    }

    private static let shellTools: Set<String> = ["bash", "sh", "zsh", "shell", "terminal", "exec", "exec_command", "local_shell", "unified_exec",
        "run_shell_command", "run_terminal_cmd", "run_command", "execute_command", "command", "container.exec"]
    /// Planning, delegation and bookkeeping tools touch neither files nor the network themselves.
    private static let ignoredPrefixes = ["todo", "task", "agent", "skill", "slashcommand", "ask", "enterplan", "exitplan", "update_plan", "cron",
        "worktree", "workflow", "schedule", "monitor", "sendmessage", "listagents", "pushnotification", "toolsearch", "bashoutput", "killshell",
        "killbash", "save_memory", "think", "report", "write_stdin", "write_todos"]

    static func toolKind(_ tool: String, command: String) -> AIBehaviorKind? {
        let name = tool.lowercased()
        if name.contains("mcp") { return .plugin }
        if ignoredPrefixes.contains(where: name.hasPrefix) { return nil }
        if shellTools.contains(name) || name.contains("shell") || name.contains("terminal") || name.contains("run_command") { return .command }
        if name.contains("web") || name.contains("fetch") || name.contains("url") || name.contains("brows") { return .web }
        if name.contains("delete") || name.contains("remove") { return .delete }
        if ["write", "edit", "patch", "replace", "create", "insert", "rename", "move"].contains(where: name.contains) { return .modify }
        if ["read", "view", "grep", "glob", "search", "list", "find", "cat"].contains(where: name.contains) || name == "ls" { return .read }
        return command.isEmpty ? nil : .command
    }

    /// `mcp__daoshi__memory_recall` → `daoshi · memory_recall`.
    static func pluginName(_ tool: String) -> String {
        var name = Substring(tool)
        for prefix in ["mcp__", "mcp_", "MCP:", "mcp:"] where name.hasPrefix(prefix) { name = name.dropFirst(prefix.count); break }
        let parts = name.components(separatedBy: "__").filter { !$0.isEmpty }
        return parts.count > 1 ? parts[0] + " · " + parts.dropFirst().joined(separator: "__") : String(name)
    }

    // ------------------------------------------------------------------ shell commands

    /// The first operation in a command line worth a second look ("rm -rf", "git push --force"…), read from the
    /// commands it runs rather than its text: `grep "rm -rf" notes.md` searches for words, it deletes nothing. The
    /// script given to `sh -c` is a command line of its own; an inline Python or Node script is reported as such.
    static func riskyOperation(_ command: String, depth: Int = 0) -> String? {
        for words in simpleCommands(command) {
            // Variable assignments and wrappers such as `env LANG=C` come before the program that runs.
            var argv = words[...]
            while let first = argv.first, (first.contains("=") && !first.hasPrefix("-") && !first.hasPrefix("/"))
                    || ["env", "command", "nohup", "time", "exec", "xargs"].contains(URL(fileURLWithPath: first).lastPathComponent) { argv.removeFirst() }
            guard let first = argv.first else { continue }
            let program = URL(fileURLWithPath: first).lastPathComponent
            let args = Array(argv.dropFirst())
            let flags = Set(args.filter { $0.hasPrefix("-") && !$0.hasPrefix("--") }.flatMap { $0.dropFirst() })
            switch program {
            case "sudo", "doas": return "sudo"
            case "rm" where (flags.contains("r") || flags.contains("R") || args.contains("--recursive")) && (flags.contains("f") || args.contains("--force")):
                return "rm -rf"
            case "git" where args.first == "push" && (args.contains("--force") || args.contains("-f")): return "git push --force"
            case "git" where args.first == "reset" && args.contains("--hard"): return "git reset --hard"
            case "git" where args.first == "clean" && flags.contains("f"): return "git clean -f"
            case "dd" where args.contains(where: { $0.hasPrefix("of=/dev/") }): return "dd of=/dev/…"
            case "diskutil" where args.first?.lowercased().hasPrefix("erase") == true: return "diskutil erase"
            case "launchctl", "curl", "wget": return program
            case let shell where ["sh", "bash", "zsh", "dash", "ksh"].contains(shell):
                if depth < 2, let index = args.firstIndex(of: "-c"), index + 1 < args.count, let inner = riskyOperation(args[index + 1], depth: depth + 1) { return inner }
            case let interpreter where (interpreter.hasPrefix("python") && args.contains("-c")) || (interpreter == "node" && (args.contains("-e") || args.contains("--eval"))):
                return interpreter + (interpreter == "node" ? " -e" : " -c")
            default:
                if program.hasPrefix("mkfs") { return "mkfs" }
            }
        }
        return nil
    }

    private static let pipeToShell = try! NSRegularExpression(pattern: #"\b(?:curl|wget)\b[^|;&\n]*\|\s*(?:sudo\s+)?(?:(?:ba|z|da|k)?sh|python3?|node|ruby|perl)\b"#)

    /// The deletes, transfers, installs and web requests inside a command line. Running the command itself is not included.
    static func commandEffects(_ command: String, workingDirectory: String, depth: Int = 0) -> [Effect] {
        var cwd = workingDirectory
        var effects: [Effect] = []
        let range = NSRange(command.startIndex..<command.endIndex, in: command)
        let runsDownload = pipeToShell.firstMatch(in: command, range: range) != nil
        for words in simpleCommands(command) where effects.count < 24 {
            var argv: [String] = [], outputs: [String] = []
            var index = 0
            while index < words.count {
                let word = words[index]; index += 1
                if word == ">" || word == ">>" {
                    if index < words.count { outputs.append(resolve(words[index], in: cwd)); index += 1 }
                } else if word == "<" || word == "<<" {
                    index += 1
                } else {
                    argv.append(word)
                }
            }
            let call = unwrapped(argv)
            guard let first = call.first else { continue }
            let name = (first.split(separator: "/").last.map(String.init) ?? first).lowercased()
            let args = Array(call.dropFirst())
            let text = call.joined(separator: " ")
            let operands = args.filter { !$0.hasPrefix("-") }
            switch name {
            case "cd":
                if let directory = operands.first { cwd = resolve(directory, in: cwd) }
            case "bash", "sh", "zsh", "dash", "ksh":
                if depth < 2, let flag = args.firstIndex(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("c") }), flag + 1 < args.count {
                    effects += commandEffects(args[flag + 1], workingDirectory: cwd, depth: depth + 1)
                }
            case "rm", "rmdir", "unlink", "trash", "srm":
                effects.append(Effect(kind: .delete, subject: operands.isEmpty ? text : list(operands.map { resolve($0, in: cwd) })))
            case "find":
                if args.contains("-delete") || args.contains("-exec") && args.contains(where: { $0 == "rm" || $0 == "/bin/rm" }) {
                    effects.append(Effect(kind: .delete, subject: resolve(operands.first ?? ".", in: cwd), detail: "按条件批量删除"))
                }
            case "git":
                effects += gitEffects(args, cwd: cwd)
            case "curl":
                if let upload = AuditUpload.parse(executable: name, arguments: call, cwd: cwd) {
                    effects.append(Effect(kind: .upload, subject: upload.summary))
                } else {
                    let request = AuditUpload.curlRequest(args)
                    effects.append(fetch(request.url.isEmpty ? text : request.url, saving: request.output.map { resolve($0, in: cwd) } ?? outputs.first, runs: runsDownload))
                }
            case "wget", "wget2":
                if let upload = AuditUpload.parse(executable: name, arguments: call, cwd: cwd) {
                    effects.append(Effect(kind: .upload, subject: upload.summary))
                } else {
                    let request = AuditUpload.wgetRequest(args)
                    effects.append(fetch(request.url.isEmpty ? text : request.url, saving: request.output.map { resolve($0, in: cwd) } ?? outputs.first, runs: runsDownload))
                }
            case "scp", "rsync", "sftp", "rclone", "nc", "ncat", "netcat", "socat":
                if let upload = AuditUpload.parse(executable: name, arguments: call, cwd: cwd) {
                    effects.append(Effect(kind: .upload, subject: upload.summary))
                } else if let copy = AuditUpload.download(executable: name, arguments: call) {
                    effects.append(Effect(kind: .download, subject: copy.source, detail: "保存到 %{0}", arguments: [resolve(copy.destination, in: cwd)]))
                }
            case "docker", "podman":
                if operands.count > 1, operands[0] == "push" { effects.append(Effect(kind: .upload, subject: operands[1], detail: "上传容器镜像")) }
                if operands.count > 1, operands[0] == "pull" { effects.append(Effect(kind: .download, subject: operands[1], detail: "下载容器镜像")) }
            case "gh":
                if operands.starts(with: ["release", "upload"]) {
                    effects.append(Effect(kind: .upload, subject: text, detail: "上传到 GitHub"))
                } else if operands.starts(with: ["gist", "create"]) {
                    effects.append(Effect(kind: .upload, subject: text, detail: "上传到 GitHub"))
                } else if operands.starts(with: ["release", "download"]) {
                    effects.append(Effect(kind: .download, subject: text, detail: "从 GitHub 下载"))
                } else if operands.starts(with: ["repo", "clone"]) {
                    effects.append(Effect(kind: .download, subject: operands.count > 2 ? operands[2] : text, detail: "克隆代码仓库"))
                }
            case "aws", "gsutil":
                let scheme = name == "aws" ? "s3://" : "gs://"
                let verbs = name == "aws" ? (operands.first == "s3" ? Array(operands.dropFirst()) : []) : operands
                if verbs.count >= 3, ["cp", "mv", "sync", "rsync"].contains(verbs[0]), let destination = verbs.last {
                    let source = verbs[1]
                    if destination.hasPrefix(scheme) && !source.hasPrefix(scheme) {
                        effects.append(Effect(kind: .upload, subject: source + " → " + destination, detail: "上传到云存储"))
                    } else if source.hasPrefix(scheme) && !destination.hasPrefix(scheme) {
                        effects.append(Effect(kind: .download, subject: source, detail: "保存到 %{0}", arguments: [resolve(destination, in: cwd)]))
                    }
                }
            case "huggingface-cli", "hf", "ollama":
                if operands.first == "download" || operands.first == "pull" {
                    effects.append(Effect(kind: .download, subject: operands.count > 1 ? operands[1] : text, detail: "下载 AI 模型"))
                } else if operands.first == "upload" || operands.first == "push" {
                    effects.append(Effect(kind: .upload, subject: text, detail: "上传 AI 模型"))
                }
            case "twine":
                if operands.first == "upload" { effects.append(Effect(kind: .upload, subject: text, detail: "发布软件包")) }
            default:
                if let effect = packageEffect(name, args, text: text) { effects.append(effect) }
            }
        }
        return effects
    }

    private static func fetch(_ url: String, saving output: String?, runs: Bool) -> Effect {
        if let output, output != "/dev/null" { return Effect(kind: .download, subject: url, detail: "保存到 %{0}", arguments: [output]) }
        return runs ? Effect(kind: .download, subject: url, detail: "下载后直接运行") : Effect(kind: .web, subject: url)
    }

    private static func gitEffects(_ args: [String], cwd: String) -> [Effect] {
        var rest = args[...], cwd = cwd
        while let option = rest.first, option.hasPrefix("-") {
            rest = rest.dropFirst()
            if option == "-C", let directory = rest.first { cwd = resolve(directory, in: cwd); rest = rest.dropFirst() }
            else if option == "-c" { rest = rest.dropFirst() }
        }
        guard let verb = rest.first else { return [] }
        let flags = rest.dropFirst().filter { $0.hasPrefix("-") }
        let operands = rest.dropFirst().filter { !$0.hasPrefix("-") }
        let text = (["git"] + rest).joined(separator: " ")
        if flags.contains("-n") || flags.contains("--dry-run") { return [] }
        switch verb {
        case "push": return [Effect(kind: .upload, subject: text, detail: "推送代码到远程仓库")]
        case "clone": return [Effect(kind: .download, subject: operands.first ?? text, detail: "克隆代码仓库")]
        case "pull", "fetch": return [Effect(kind: .download, subject: text, detail: "拉取代码更新")]
        case "rm": return operands.isEmpty ? [] : [Effect(kind: .delete, subject: list(operands.map { resolve($0, in: cwd) }))]
        case "clean":
            // git refuses to clean without --force unless configured otherwise.
            let forced = flags.contains("--force") || flags.contains { !$0.hasPrefix("--") && $0.contains("f") }
            return forced ? [Effect(kind: .delete, subject: cwd, detail: "删除未跟踪的文件")] : []
        default: return []
        }
    }

    private static let installVerbs: [String: Set<String>] = [
        "npm": ["install", "i", "add", "ci", "in"], "pnpm": ["install", "i", "add"], "yarn": ["install", "add"], "bun": ["install", "i", "add"],
        "cnpm": ["install", "i"], "pip": ["install"], "pip3": ["install"], "pipx": ["install"], "uv": ["install", "add", "sync"],
        "poetry": ["add", "install"], "conda": ["install"], "mamba": ["install"], "brew": ["install", "reinstall", "upgrade"], "gem": ["install"],
        "bundle": ["install", "add"], "cargo": ["install", "add"], "go": ["install", "get"], "composer": ["require", "install"],
        "apt": ["install"], "apt-get": ["install"], "port": ["install"], "mas": ["install"], "dnf": ["install"], "yum": ["install"], "apk": ["add"]]
    private static let publishVerbs: [String: String] = ["npm": "publish", "pnpm": "publish", "yarn": "publish", "bun": "publish",
        "cargo": "publish", "gem": "push", "poetry": "publish", "uv": "publish"]
    /// Options whose value is a file, URL or directory rather than a package name.
    private static let packageValuedOptions: Set<String> = ["-r", "--requirement", "-c", "--constraint", "-e", "--editable", "-i", "--index-url",
        "--extra-index-url", "-t", "--target", "--prefix", "--registry", "-w", "--workspace", "--filter", "-C", "--dir", "--cwd", "-p", "--python"]

    private static func packageEffect(_ name: String, _ args: [String], text: String) -> Effect? {
        var manager = name, rest = args[...]
        if name.hasPrefix("python"), rest.first == "-m", rest.count > 1 { manager = rest[rest.startIndex + 1]; rest = rest.dropFirst(2) }
        if name == "uv", rest.first == "pip" || rest.first == "tool" { rest = rest.dropFirst() }
        guard installVerbs[manager] != nil || publishVerbs[manager] != nil else { return nil }
        var operands: [String] = [], skip = false
        for arg in rest {
            if skip { skip = false; continue }
            if packageValuedOptions.contains(arg) { skip = true; continue }
            if !arg.hasPrefix("-") { operands.append(arg) }
        }
        guard let verb = operands.first else {
            return manager == "yarn" || manager == "bundle" ? Effect(kind: .install, subject: text, detail: "安装项目依赖") : nil
        }
        if publishVerbs[manager] == verb { return Effect(kind: .upload, subject: text, detail: "发布软件包") }
        guard installVerbs[manager]?.contains(verb) == true else { return nil }
        let packages = operands.dropFirst()
        if packages.isEmpty { return Effect(kind: .install, subject: text, detail: manager == "brew" ? "更新已安装的软件" : "安装项目依赖") }
        return Effect(kind: .install, subject: packages.joined(separator: ", "), detail: "用 %{0} 安装", arguments: [manager])
    }

    private static let wrapperValuedOptions: [String: Set<Character>] = ["sudo": Set("ugCDhprtU"), "doas": Set("uC"), "env": Set("uCS"),
        "xargs": Set("IJnLPsER"), "nice": Set("n"), "timeout": Set("sk"), "gtimeout": Set("sk"), "caffeinate": Set("tw"), "time": [],
        "nohup": [], "command": [], "exec": [], "stdbuf": [], "builtin": [], "noglob": []]

    /// `sudo -u me env A=1 rm x` → `rm x`.
    private static func unwrapped(_ argv: [String]) -> [String] {
        var rest = argv[...]
        while let first = rest.first {
            if let equals = first.firstIndex(of: "="), equals != first.startIndex,
               first[..<equals].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) { rest = rest.dropFirst(); continue }
            let name = first.split(separator: "/").last.map(String.init) ?? first
            guard let valued = wrapperValuedOptions[name] else { break }
            rest = rest.dropFirst()
            while let option = rest.first, option.hasPrefix("-"), option.count > 1 {
                rest = rest.dropFirst()
                if option.count == 2, let letter = option.last, valued.contains(letter) { rest = rest.dropFirst() }
            }
            if name == "timeout" || name == "gtimeout", rest.first?.first?.isNumber == true { rest = rest.dropFirst() }
        }
        return Array(rest)
    }

    private static func resolve(_ path: String, in directory: String) -> String {
        var path = path
        if path == "~" || path.hasPrefix("~/") { path = NSHomeDirectory() + path.dropFirst() }
        guard !path.hasPrefix("/"), !directory.isEmpty, !path.contains("://") else { return path }
        return URL(fileURLWithPath: directory).appendingPathComponent(path).standardizedFileURL.path
    }

    /// One full path, or up to three names: "a.txt, b.txt, c +2".
    private static func list(_ paths: [String]) -> String {
        guard paths.count > 1 else { return paths.first ?? "" }
        let names = paths.prefix(3).map { $0.split(separator: "/").last.map(String.init) ?? $0 }
        return names.joined(separator: ", ") + (paths.count > 3 ? " +\(paths.count - 3)" : "")
    }

    private static let heredocStart = try! NSRegularExpression(pattern: #"(?<!<)<<(?!<)-?\s*['"]?([A-Za-z_][A-Za-z0-9_]*)['"]?"#)

    /// Here-document bodies are data (commit messages, file contents), not commands.
    private static func withoutHeredocBodies(_ text: String) -> String {
        guard text.contains("<<") else { return text }
        var kept: [Substring] = [], terminator: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let end = terminator {
                if line.trimmingCharacters(in: .whitespaces) == end { terminator = nil }
                continue
            }
            kept.append(line)
            let value = String(line)
            if let match = heredocStart.firstMatch(in: value, range: NSRange(value.startIndex..<value.endIndex, in: value)),
               let name = Range(match.range(at: 1), in: value) { terminator = String(value[name]) }
        }
        return kept.joined(separator: "\n")
    }

    /// Splits a shell command line into simple commands. Quotes and escapes are honoured; pipes, `;`, `&&`, `||`,
    /// newlines, subshells and command substitutions separate commands; comments and here-document bodies are skipped.
    /// Output and input redirections stay as their own words (">", ">>", "<", "<<") followed by their target.
    static func simpleCommands(_ line: String) -> [[String]] {
        let characters = Array(withoutHeredocBodies(line))
        var commands: [[String]] = [], words: [String] = [], word = "", inWord = false
        var quote: Character?
        func endWord() { if inWord { words.append(word); word = ""; inWord = false } }
        func endCommand() { endWord(); if !words.isEmpty { commands.append(words); words = [] } }
        var index = 0
        while index < characters.count {
            let character = characters[index]
            defer { index += 1 }
            if let open = quote {
                if character == open { quote = nil }
                else if character == "\\", open == "\"", index + 1 < characters.count { index += 1; word.append(characters[index]) }
                else { word.append(character) }
                continue
            }
            switch character {
            case "'", "\"":
                quote = character; inWord = true
            case "\\":
                if index + 1 < characters.count { index += 1; if characters[index] != "\n" { word.append(characters[index]); inWord = true } }
            case " ", "\t":
                endWord()
            case "\n", ";", "|", "&", "(", ")", "`":
                endCommand()
            case ">", "<":
                if inWord, word.allSatisfy(\.isNumber) { word = ""; inWord = false }
                endWord()
                var operation = String(character)
                if index + 1 < characters.count, characters[index + 1] == character { operation.append(character); index += 1 }
                if index + 1 < characters.count, characters[index + 1] == "&" {
                    index += 1
                    while index + 1 < characters.count, characters[index + 1].isNumber || characters[index + 1] == "-" { index += 1 }
                    continue
                }
                if index + 1 < characters.count, characters[index + 1] == "|" { index += 1 }
                words.append(operation)
            case "#" where !inWord:
                while index + 1 < characters.count, characters[index + 1] != "\n" { index += 1 }
            case "$" where index + 1 < characters.count && characters[index + 1] == "(":
                endCommand(); index += 1
            default:
                word.append(character); inWord = true
            }
        }
        endCommand()
        return commands
    }
}

enum AIBehaviorDigest {
    /// A call still without its "after" report this long is shown as not completed: declined, interrupted or crashed.
    static let staleAfter: TimeInterval = 600
    /// Programs whose file writes inside an AI tree are downloads.
    static let downloadTools: Set<String> = ["curl", "wget", "wget2", "aria2c", "scp", "sftp", "ftp", "tftp"]

    /// Hooks without a call id report "before" and "after" as separate rows; each "after" closes the latest open "before".
    static func pairedCalls(_ calls: [AgentHookRecord]) -> [AgentHookRecord] {
        var result: [AgentHookRecord] = []
        var open: [String: [Int]] = [:]
        for call in calls.sorted(by: { $0.date < $1.date }) {
            guard call.callID.isEmpty else { result.append(call); continue }
            let key = [call.provider, call.sessionID, call.tool, call.path, call.command, call.target].joined(separator: "\u{1f}")
            if call.outcome == "执行中" {
                open[key, default: []].append(result.count)
            } else if let index = open[key]?.popLast() {
                result[index] = call
                continue
            }
            result.append(call)
        }
        return result
    }

    static func effects(of call: AgentHookRecord) -> [AIBehaviorClassifier.Effect] {
        AIBehaviorClassifier.effects(tool: call.tool, path: call.path, command: call.command, target: call.target, workingDirectory: call.workingDirectory)
    }

    static func events(for call: AgentHookRecord, effects: [AIBehaviorClassifier.Effect], now: Date = Date()) -> [AIBehaviorEvent] {
        let outcome: String
        switch call.outcome {
        case "失败": outcome = "失败"
        case "执行中": outcome = now.timeIntervalSince(call.date) > staleAfter ? "未完成" : "进行中"
        default: outcome = ""
        }
        return effects.enumerated().map { index, effect in
            AIBehaviorEvent(id: call.id + "#" + String(index), date: call.date, tool: call.provider, kind: effect.kind, subject: effect.subject,
                            detail: effect.detail, detailArguments: effect.arguments, command: call.command,
                            workingDirectory: call.workingDirectory, outcome: outcome, session: call.sessionID)
        }
    }

    /// Each action under the instruction it followed: the latest one before it in the same session, else in the same
    /// tool and project, else in the same tool. Groups come newest first.
    static func grouped(_ events: [AIBehaviorEvent], prompts: [AgentPrompt]) -> [AIBehaviorGroup] {
        let ordered = prompts.sorted { $0.date > $1.date }
        var groups: [String: AIBehaviorGroup] = [:]
        for event in events {
            let earlier = ordered.lazy.filter { $0.tool == event.tool && $0.date <= event.date }
            let prompt = (event.session.isEmpty ? nil : earlier.first { $0.session == event.session })
                ?? (event.workingDirectory.isEmpty ? nil : earlier.first { !$0.cwd.isEmpty && (event.workingDirectory + "/").hasPrefix($0.cwd + "/") })
                ?? earlier.first
            let key = prompt?.id ?? "unprompted"
            groups[key, default: AIBehaviorGroup(prompt: prompt, events: [])].events.append(event)
        }
        return groups.values.map { group in var sorted = group; sorted.events.sort { $0.date > $1.date }; return sorted }
            .sorted { ($0.prompt?.date ?? .distantPast) > ($1.prompt?.date ?? .distantPast) }
    }

    /// Uploads the extension decided on and files download tools wrote, for AI tools without a hook and as a cross-check.
    static func event(audit record: FileAuditRecord) -> AIBehaviorEvent? {
        guard record.isAI else { return nil }
        let base = (id: "audit:" + record.id.uuidString, cwd: record.processMetadata["cwd"] ?? "")
        if record.kind == "auth", record.action == "upload" {
            let summary = record.detail.flatMap { $0.contains("→") ? $0 : nil } ?? record.path + " → " + (record.destination ?? "?")
            return AIBehaviorEvent(id: base.id, date: record.date, tool: record.aiTool, kind: .upload, subject: summary, workingDirectory: base.cwd,
                                   outcome: record.threatOutcome == .recorded ? "" : record.outcomeTitle, source: .audit)
        }
        guard ["create", "write", "rename", "clone", "copyfile"].contains(record.kind) || record.operation == "修改后关闭" else { return nil }
        let program = (record.executable.split(separator: "/").last.map(String.init) ?? "").lowercased()
        guard downloadTools.contains(program) else { return nil }
        return AIBehaviorEvent(id: base.id, date: record.date, tool: record.aiTool, kind: .download, subject: record.destination ?? record.path,
                               detail: "由 %{0} 下载", detailArguments: [program], workingDirectory: base.cwd, source: .audit)
    }

    /// Audit events a hook already explains are dropped, and so are the create/write/close repeats of one download.
    static func merge(hook: [AIBehaviorEvent], audit: [AIBehaviorEvent]) -> [AIBehaviorEvent] {
        let transfers = hook.filter { $0.kind == .upload || $0.kind == .download }
        var kept: [AIBehaviorEvent] = []
        var seen: [String: Date] = [:]
        for event in audit.sorted(by: { $0.date > $1.date }) {
            // The hook row carries the time its "after" report arrived, so it can trail the system event by the whole transfer.
            if transfers.contains(where: { $0.tool == event.tool && $0.kind == event.kind
                && $0.date >= event.date.addingTimeInterval(-10) && $0.date <= event.date.addingTimeInterval(900) }) { continue }
            let key = event.tool + "|" + event.kind.rawValue + "|" + event.subject
            if let later = seen[key], later.timeIntervalSince(event.date) <= 60 { continue }
            seen[key] = event.date
            kept.append(event)
        }
        return (hook + kept).sorted { $0.date > $1.date }
    }

    static func events(calls: [AgentHookRecord], audit: [FileAuditRecord], reporting: Set<String> = [], now: Date = Date()) -> [AIBehaviorEvent] {
        let paired = pairedCalls(calls)
        let hook = paired.flatMap { events(for: $0, effects: effects(of: $0), now: now) }
        return merge(hook: hook, audit: audit.compactMap(event(audit:)) + unreported(audit, calls: paired, reporting: reporting))
    }

    /// The status of a risky system event no hook call accounts for, from a tool whose hook is connected.
    static let unreportedOutcome = "AI 没报告"

    /// Whether a hook call accounts for a system event: the same tool, around the time the call ran, and the call
    /// names the file or program. An install script reading ~/.npmrc during `npm install` is not accounted for.
    static func explains(_ call: AgentHookRecord, _ record: FileAuditRecord) -> Bool {
        call.provider == record.aiTool && AIBehaviorMatcher.Call(call).explains(date: record.date, names: AIBehaviorMatcher.names(of: record))
    }

    /// Risky actions the system saw from AI tools that report through hooks, which no call of theirs accounts for.
    /// Uploads and downloads are shown already; `muted` holds what the user asked not to hear about again.
    static func unreported(_ records: [FileAuditRecord], calls: [AgentHookRecord], reporting: Set<String>,
                           muted: (_ tool: String, _ title: String) -> Bool = { _, _ in false }) -> [AIBehaviorEvent] {
        AIBehaviorMatcher().unreported(records, calls: calls, reporting: reporting, muted: muted)
    }
}

/// Sets risky system events against hook calls. Thousands of each meet here every few seconds, so what a record or a
/// call says is worked out once, only calls close in time are compared, and verdicts are kept until a call near them
/// changes. Used from one queue at a time.
final class AIBehaviorMatcher {
    /// The furthest a call's report can be from an event it accounts for.
    static let reach = AIBehaviorDigest.staleAfter

    struct Call {
        let id: String
        let date: Date
        let running: Bool
        /// Everything the call names, lowercased.
        let text: [UInt8]

        init(_ call: AgentHookRecord) {
            id = call.id; date = call.date; running = call.outcome == "执行中"
            text = AIBehaviorMatcher.bytes([call.path, call.command, call.target].joined(separator: "\n"))
        }

        func explains(date event: Date, names: [[UInt8]]) -> Bool {
            // A finished call carries the time of its "after" report; one still running, the time it started.
            let window = running ? date.addingTimeInterval(-5)...date.addingTimeInterval(AIBehaviorMatcher.reach)
                                 : date.addingTimeInterval(-AIBehaviorMatcher.reach)...date.addingTimeInterval(5)
            return window.contains(event) && names.contains { AIBehaviorMatcher.contains(text, $0) }
        }
    }

    private struct Entry {
        let tool: String
        let date: Date
        let decision: String?
        /// The row to show when no call accounts for the record; nil for actions that are not risky or are shown already.
        let event: AIBehaviorEvent?
        let names: [[UInt8]]
        var explained: Bool?
    }

    private var known: [String: (source: AgentHookRecord, call: Call)] = [:]
    /// Per tool, oldest first.
    private var calls: [String: [Call]] = [:]
    private var entries: [UUID: Entry] = [:]

    func unreported(_ records: [FileAuditRecord], calls: [AgentHookRecord], reporting: Set<String>,
                    muted: (_ tool: String, _ title: String) -> Bool) -> [AIBehaviorEvent] {
        guard !reporting.isEmpty else { return [] }
        update(calls)
        if entries.count > records.count * 2 + 1000 {
            let current = Set(records.map(\.id))
            entries = entries.filter { current.contains($0.key) }
        }
        return records.compactMap { record in
            guard record.isAI else { return nil }
            var entry: Entry
            if let cached = entries[record.id], cached.decision == record.decision {
                entry = cached
            } else {
                entry = Self.entry(for: record)
                entries[record.id] = entry
            }
            guard let event = entry.event, reporting.contains(entry.tool), !muted(entry.tool, event.detail) else { return nil }
            if entry.explained == nil {
                entry.explained = isExplained(entry)
                entries[record.id] = entry
            }
            return entry.explained == true ? nil : event
        }
    }

    /// Takes over the current calls and forgets the verdicts that an added, changed or removed call could alter.
    private func update(_ current: [AgentHookRecord]) {
        var next: [String: (source: AgentHookRecord, call: Call)] = [:]
        next.reserveCapacity(current.count)
        var changed: [String: [Date]] = [:]
        for source in current {
            let previous = known.removeValue(forKey: source.id)
            if let previous, Self.same(previous.source, source) {
                next[source.id] = previous
                continue
            }
            if let previous { changed[previous.source.provider, default: []].append(previous.source.date) }
            changed[source.provider, default: []].append(source.date)
            next[source.id] = (source, Call(source))
        }
        for removed in known.values { changed[removed.source.provider, default: []].append(removed.source.date) }
        known = next
        guard !changed.isEmpty else { return }
        for tool in changed.keys {
            changed[tool]?.sort()
            calls[tool] = next.values.filter { $0.source.provider == tool }.map(\.call).sorted { $0.date < $1.date }
        }
        for (id, entry) in entries where entry.explained != nil {
            guard let dates = changed[entry.tool] else { continue }
            let index = Self.firstIndex(in: dates, from: entry.date.addingTimeInterval(-Self.reach)) { $0 }
            if index < dates.count, dates[index] <= entry.date.addingTimeInterval(Self.reach) { entries[id]?.explained = nil }
        }
    }

    private func isExplained(_ entry: Entry) -> Bool {
        guard let calls = calls[entry.tool] else { return false }
        let end = entry.date.addingTimeInterval(Self.reach)
        var index = Self.firstIndex(in: calls, from: entry.date.addingTimeInterval(-Self.reach), date: \.date)
        while index < calls.count, calls[index].date <= end {
            if calls[index].explains(date: entry.date, names: entry.names) { return true }
            index += 1
        }
        return false
    }

    private static func same(_ a: AgentHookRecord, _ b: AgentHookRecord) -> Bool {
        a.date == b.date && a.outcome == b.outcome && a.provider == b.provider && a.path == b.path && a.command == b.command && a.target == b.target
    }

    private static func firstIndex<T>(in sorted: [T], from date: Date, date value: (T) -> Date) -> Int {
        var low = 0, high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if value(sorted[middle]) < date { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private static func entry(for record: FileAuditRecord) -> Entry {
        let tool = record.aiTool
        guard AIBehaviorDigest.event(audit: record) == nil, let threat = record.threat else {
            return Entry(tool: tool, date: record.date, decision: record.decision, event: nil, names: [], explained: nil)
        }
        let kind: AIBehaviorKind
        switch record.kind == "auth" ? record.action ?? "" : record.kind {
        case "exec", "exec-downloaded": kind = .command
        case "unlink": kind = .delete
        case let change where AuditPathRules.modificationKinds.contains(change) || record.operation == "修改后关闭": kind = .modify
        default: kind = .read
        }
        let event = AIBehaviorEvent(id: "unreported:" + record.id.uuidString, date: record.date, tool: tool, kind: kind, subject: record.path,
                                    detail: threat.title, command: record.executable, workingDirectory: record.processMetadata["cwd"] ?? "",
                                    outcome: AIBehaviorDigest.unreportedOutcome, source: .audit)
        return Entry(tool: tool, date: record.date, decision: record.decision, event: event, names: names(of: record), explained: nil)
    }

    /// Last path components a call would mention: the file, where it went, and the program.
    static func names(of record: FileAuditRecord) -> [[UInt8]] {
        [record.path, record.destination ?? "", record.executable].filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: $0).lastPathComponent }.filter { $0.count > 1 }.map(bytes)
    }

    /// Lowercased and in one Unicode form, so that a byte search finds what a text search would.
    private static func bytes(_ text: String) -> [UInt8] { Array(text.lowercased().precomposedStringWithCanonicalMapping.utf8) }

    private static func contains(_ text: [UInt8], _ name: [UInt8]) -> Bool {
        guard !name.isEmpty, name.count <= text.count else { return false }
        return text.withUnsafeBytes { haystack in
            name.withUnsafeBytes { memmem(haystack.baseAddress!, haystack.count, $0.baseAddress!, $0.count) != nil }
        }
    }
}
