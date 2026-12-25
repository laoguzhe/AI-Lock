import XCTest
@testable import AILockCore

final class CoreTests: XCTestCase {
    func testAuditIdentitySurvivesHistoryRoundtripAndReplay() throws {
        let id = UUID()
        let payload: [String: Any] = ["eventID": id.uuidString, "kind": "rename", "path": "/tmp/file", "destinationPath": "/Users/test/.ssh/key", "executable": "/Applications/Claude.app/Contents/MacOS/helper", "pid": 123, "receivedAt": Date().timeIntervalSince1970, "signingID": "com.anthropic.claude"]
        let record = try XCTUnwrap(FileAuditRecord(payload))
        let restored = try JSONDecoder().decode(FileAuditRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(restored.id, id)
        XCTAssertEqual(FileAuditRecord(payload)?.id, id)
        XCTAssertEqual(restored.application, "Claude")
        XCTAssertTrue(restored.isAI)
        XCTAssertEqual(restored.sensitiveReason, "密钥目录")
        XCTAssertEqual(restored.processMetadata["signingID"], "com.anthropic.claude")
    }
    func testAuditExplainsEvidenceWithoutClaimingReadOrUpload() throws {
        let payload: [String: Any] = ["kind": "open", "path": "/tmp/ordinary", "executable": "/usr/bin/python3", "pid": 321, "receivedAt": 100.0, "parentPID": 123]
        let record = try XCTUnwrap(FileAuditRecord(payload))
        XCTAssertFalse(record.isAI, "A parent PID alone must not imply AI ownership")
        XCTAssertNil(record.sensitiveReason)
        XCTAssertTrue(record.explanation.contains("不能证明上传"))
        XCTAssertNil(FileAuditRecord(["kind": "open", "path": "/tmp/file"]))
    }

    func testSensitivePathsAndFalsePositiveBoundaries() {
        for path in ["/Users/test/.git-credentials", "/Users/test/.config/gcloud/application_default_credentials.json",
                     "/Users/test/.kube/config", "/Users/test/.docker/config.json",
                     "/Users/test/Library/Application Support/Google/Chrome/Default/Network/Cookies-wal",
                     "/Users/test/Library/Application Support/Firefox/Profiles/test/logins.json",
                     "/Users/test/Library/Safari/History.db"] {
            XCTAssertNotNil(AuditPathRules.sensitiveReason(path: path), path)
        }
        for path in ["/tmp/Cookies", "/tmp/.ssh-backup/readme", "/tmp/.config/gcloudish/config", "/tmp/environment.txt"] {
            XCTAssertNil(AuditPathRules.sensitiveReason(path: path), path)
        }
        XCTAssertNotNil(AuditPathRules.sensitiveReason(path: "/tmp/ordinary", destination: "/Users/test/.ssh/new-key"))
        XCTAssertNotNil(AuditPathRules.sensitiveReason(path: "/tmp/.env.production"))
        for path in ["/Users/test/Library/Caches/com.exafunction.windsurf.ShipIt/update.x/Devin.app/Contents/Resources/app/extensions/html-language-features/server/.npmrc",
                     "/Applications/Example.app/Contents/Resources/cacert.pem"] {
            XCTAssertNil(AuditPathRules.sensitiveReason(path: path), "Files shipped inside an app are not the user's credentials: \(path)")
        }
        XCTAssertNotNil(AuditPathRules.sensitiveReason(path: "/Applications/Example.app/Contents/Resources/key", destination: "/Users/test/.ssh/id_ed25519"),
                        "Copying into the user's key folder still counts")
    }
    func testSettingsMigrationKeepsStableIdentifiers() {
        let suite = "ailock.core-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["文件活动": 3, "网络活动": 8], forKey: "overview.hotkeys")
        defaults.set("⌃ Space", forKey: "search.hotkey")
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.moduleHotkeys, ["files": 3, "network": 8])
        XCTAssertEqual(settings.searchHotkey, .controlSpace)
        settings.moduleHotkeys = ["network": 4]
        XCTAssertEqual(AppSettings(defaults: defaults).moduleHotkeys, ["network": 4])
        XCTAssertEqual(defaults.dictionary(forKey: "overview.hotkeys") as? [String: Int], ["网络活动": 4])
    }
    func testSettingsValidationAndFutureSchema() {
        let suite = "ailock.core-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        var invalid = AlertThresholds(); invalid.cpu = .nan
        XCTAssertFalse(settings.saveAlerts(invalid))
        XCTAssertEqual(settings.alerts, AlertThresholds())
        settings.edgeMargin = 999; XCTAssertEqual(settings.edgeMargin, 6)
        defaults.set(99, forKey: "ailock.settings.schemaVersion")
        let future = AppSettings(defaults: defaults)
        future.edgeMargin = 12
        XCTAssertEqual(future.edgeMargin, 6)
        XCTAssertEqual(defaults.integer(forKey: "ailock.settings.schemaVersion"), 99)
    }
    func testSequenceTypesAndWrap() {
        let tracker = AuditSequenceTracker()
        XCTAssertEqual(tracker.observe(type: 1, sequence: 5), 0)
        XCTAssertEqual(tracker.observe(type: 2, sequence: 50), 0)
        XCTAssertEqual(tracker.observe(type: 1, sequence: 8), 2)
        XCTAssertEqual(tracker.observe(type: 1, sequence: 0), 0)
    }
    func testIndexTransactionAndReplayIdentity() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let watched = root.appendingPathComponent("watched")
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = watched.appendingPathComponent("test.txt")
        try Data("test".utf8).write(to: file)
        let index = DirectoryIndex(directory: root.appendingPathComponent("index"))
        let initial = index.update(root: watched, events: nil, threshold: 0)
        XCTAssertNil(initial.error); XCTAssertEqual(initial.scannedFiles, 1)
        let event = DirectoryActivityEvent(id: 10, date: .now, path: file.path, kind: "修改", needsRescan: false)
        XCTAssertNil(index.update(root: watched, events: [event]).error)
        XCTAssertEqual(index.resumeCursor(root: watched), 10)
        let cancelled = ScanCancellation(); cancelled.cancel()
        XCTAssertTrue(index.update(root: watched, events: nil, cancellation: cancelled).cancelled)
        XCTAssertEqual(index.resumeCursor(root: watched), 10)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(index.update(root: watched, events: [event], threshold: 0).scannedFiles, 0)
    }


    func testModuleOrderAndFontMigration() {
        let suite = "ailock.core-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(1, forKey: "ailock.settings.schemaVersion")
        defaults.set("文件活动,网络活动,文件活动", forKey: "overview.moduleOrder")
        defaults.set(13.0, forKey: "overview.fontSize")
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.orderedModuleIDs, ["files", "network"])
        XCTAssertEqual(settings.fontScale, 1)
        XCTAssertEqual(defaults.integer(forKey: "ailock.settings.schemaVersion"), 2)
    }

    func testAuditDeliveryWindowBoundsAndLoss() throws {
        let buffer = AuditEventBuffer(capacity: 3)
        for index in 1...5 { buffer.append(["kind": "open", "path": String(index)]) }
        let first = try JSONSerialization.jsonObject(with: buffer.snapshot(after: 0, limit: 2)) as! [String: Any]
        XCTAssertEqual(first["deliveryGap"] as? String, "2")
        XCTAssertEqual(first["cursor"] as? String, "4")
        XCTAssertEqual((first["events"] as? [[String: Any]])?.count, 2)
        let second = try JSONSerialization.jsonObject(with: buffer.snapshot(after: 4, extra: ["filtered": "7", "cursor": "spoofed"])) as! [String: Any]
        XCTAssertEqual(second["deliveryGap"] as? String, "0")
        XCTAssertEqual(second["cursor"] as? String, "5", "Extra fields must not override delivery fields")
        XCTAssertEqual(second["filtered"] as? String, "7")
        buffer.clear()
        let reset = try JSONSerialization.jsonObject(with: buffer.snapshot(after: 5)) as! [String: Any]
        XCTAssertEqual(reset["reset"] as? Bool, true)
        XCTAssertEqual(reset["cursor"] as? String, "0")
    }

    private func facts(_ pid: Int32, _ version: UInt32, _ executable: String, parent: AuditProcessKey? = nil, responsible: AuditProcessKey? = nil,
                       signingID: String = "", start: Int64 = 5_000_000, script: String? = nil) -> AuditProcessFacts {
        AuditProcessFacts(key: AuditProcessKey(pid: pid, version: version), parent: parent, responsible: responsible,
                          executable: executable, signingID: signingID, start: start, script: script)
    }

    func testProcessTreeAttributesForkExecChainToAIRoot() {
        let tree = AuditProcessTree()
        tree.reset(baseline: [], startedAt: 1_000_000)
        let claude = facts(100, 1, "/Users/u/.local/bin/claude", start: 2_000_000)
        XCTAssertEqual(tree.resolve(claude).kind, "self")
        // fork keeps the image; exec swaps it under a new pidversion.
        tree.fork(parent: claude, child: facts(200, 1, "/Users/u/.local/bin/claude", parent: claude.key, start: 3_000_000))
        tree.exec(from: facts(200, 1, "/Users/u/.local/bin/claude", parent: claude.key, start: 3_000_000),
                  to: facts(200, 2, "/bin/zsh", parent: claude.key, start: 3_000_000))
        let shell = facts(200, 2, "/bin/zsh", parent: claude.key, start: 3_000_000)
        tree.fork(parent: shell, child: facts(300, 1, "/bin/zsh", parent: shell.key, start: 4_000_000))
        tree.exec(from: facts(300, 1, "/bin/zsh", parent: shell.key, start: 4_000_000), to: facts(300, 2, "/bin/cat", parent: shell.key, start: 4_000_000))
        let cat = tree.resolve(facts(300, 2, "/bin/cat", parent: shell.key, start: 4_000_000))
        XCTAssertEqual(cat.kind, "descendant")
        XCTAssertEqual(cat.root?.id, "100@2000000")
        XCTAssertEqual(cat.lineage, ["claude", "zsh", "cat"])
        XCTAssertNil(tree.resolve(facts(400, 1, "/bin/cat", start: 4_500_000)).root, "Unrelated processes stay unattributed")
        XCTAssertEqual(Set(tree.attributedProcesses().map(\.pid)), [100, 200, 300])
        tree.exit(facts(300, 2, "/bin/cat", start: 4_000_000))
        XCTAssertEqual(Set(tree.attributedProcesses().map(\.pid)), [100, 200])
    }

    func testProcessTreeHelpersShareRootAndResponsibleAttribution() {
        let tree = AuditProcessTree()
        tree.reset(baseline: [], startedAt: 1_000_000)
        let app = facts(10, 1, "/Applications/Claude.app/Contents/MacOS/Claude", start: 2_000_000)
        _ = tree.resolve(app)
        let helper = tree.resolve(facts(11, 1, "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper",
                                        parent: app.key, start: 2_100_000))
        XCTAssertEqual(helper.kind, "self")
        XCTAssertEqual(helper.root?.id, "10@2000000", "Helpers must share the app's root so file and network events correlate")
        let service = tree.resolve(facts(50, 1, "/System/Library/Frameworks/Some.framework/XPCServices/svc", parent: AuditProcessKey(pid: 1, version: 1),
                                         responsible: app.key, start: 2_200_000))
        XCTAssertEqual(service.kind, "responsible")
        XCTAssertEqual(service.root?.id, "10@2000000")
        let node = tree.resolve(facts(60, 1, "/opt/homebrew/bin/node", start: 2_300_000, script: "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"))
        XCTAssertEqual(node.root?.evidence, "script")
        XCTAssertNil(tree.resolve(facts(61, 1, "/opt/homebrew/bin/node", start: 2_300_000, script: "/tmp/server.js")).root)
    }

    func testProcessTreeBaselineUsesStartTimeNotBarePID() {
        let tree = AuditProcessTree()
        tree.reset(baseline: [
            AuditBaselineProcess(pid: 70, ppid: 1, executable: "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT", script: nil, start: 100),
            AuditBaselineProcess(pid: 71, ppid: 70, executable: "/bin/zsh", script: nil, start: 200),
            AuditBaselineProcess(pid: 72, ppid: 1, executable: "/usr/bin/vim", script: nil, start: 300)
        ], startedAt: 1_000)
        XCTAssertEqual(Set(tree.attributedProcesses().map(\.pid)), [70, 71])
        let shell = tree.resolve(facts(71, 9, "/bin/zsh", start: 200))
        XCTAssertEqual(shell.kind, "baseline")
        XCTAssertEqual(shell.root?.id, "70@100")
        XCTAssertNil(tree.resolve(facts(71, 10, "/bin/zsh", start: 5_000)).root, "A reused PID with another start time must not inherit")
        XCTAssertEqual(AuditProcessTree.capped((1...12).map(String.init)), ["1", "…", "7", "8", "9", "10", "11", "12"])
    }

    func testProtectionPolicyDecisionsAndValidation() throws {
        var settings = AuditProtectionSettings()
        XCTAssertEqual(settings.mode, .ask, "New installs ask before protected access")
        settings.mode = .enforce
        let policy = try settings.policy(home: "/Users/test").validated()
        XCTAssertTrue(policy.protects("/Users/test/.ssh/id_ed25519"))
        XCTAssertFalse(policy.protects("/Users/test/.sshx/key"), "Prefix rules respect directory boundaries")
        XCTAssertTrue(policy.protects("/System/Volumes/Data/Users/test/.ssh/id_rsa"), "Firmlinked Data-volume paths are the same file")
        XCTAssertTrue(policy.protects("/Users/test/.netrc"))
        XCTAssertFalse(policy.protects("/Users/test/.npmrc"), "Package tokens are not protected by default")
        XCTAssertEqual(policy.decision(paths: ["/Users/test/.ssh/id_rsa"], executable: "/bin/cat", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(paths: ["/tmp/copy", "/Users/test/.aws/credentials"], executable: "/bin/cp", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(paths: ["/Users/test/.ssh/id_rsa"], executable: "/usr/bin/ssh", attributedToAI: true), .allow)
        XCTAssertEqual(policy.decision(paths: ["/Users/test/.ssh/id_rsa"], executable: "/bin/cat", attributedToAI: false), .allow)
        XCTAssertEqual(policy.decision(paths: ["/Users/test/project/.env"], executable: "/bin/cat", attributedToAI: true), .allow)
        var observe = policy; observe.mode = .observe
        XCTAssertEqual(observe.decision(paths: ["/Users/test/.ssh/id_rsa"], executable: "/bin/cat", attributedToAI: true), .observe)
        let decoded = try JSONDecoder().decode(AuditProtectionPolicy.self, from: JSONEncoder().encode(policy))
        XCTAssertEqual(decoded, policy)
        for broken in [AuditProtectionPolicy(mode: .enforce, directories: ["/Users"], files: [], exceptions: []),
                       AuditProtectionPolicy(mode: .enforce, directories: ["/Users/test/../x"], files: [], exceptions: []),
                       AuditProtectionPolicy(mode: .enforce, directories: [], files: ["relative/.netrc"], exceptions: []),
                       AuditProtectionPolicy(mode: .enforce, directories: [], files: [], exceptions: []),
                       AuditProtectionPolicy(mode: .observe, directories: ["/Users/test/.ssh"], files: [], exceptions: ["ssh"])] {
            XCTAssertThrowsError(try broken.validated(), "\(broken)")
        }
        XCTAssertNoThrow(try AuditProtectionPolicy(mode: .off, directories: [], files: [], exceptions: []).validated())
    }

    func testProtectionCoversRenamingAndCloningProtectedFolders() throws {
        var settings = AuditProtectionSettings()
        settings.mode = .enforce
        let policy = try settings.policy(home: "/Users/test").validated()
        XCTAssertEqual(policy.decision(.files(["/Users/test/.ssh", "/Users/test/.ssh-old"]), executable: "/bin/mv", attributedToAI: true), .deny, "Renaming the folder itself")
        XCTAssertEqual(policy.decision(.files(["/tmp/planted", "/Users/test/.ssh"]), executable: "/bin/mv", attributedToAI: true), .deny, "Renaming another folder onto it")
        XCTAssertEqual(policy.decision(.files(["/Users/test/.config", "/tmp/config"]), executable: "/bin/cp", attributedToAI: true), .deny, "Cloning a folder above ~/.config/gcloud")
        XCTAssertEqual(policy.decision(.files(["/System/Volumes/Data/Users/test", "/tmp/home"]), executable: "/bin/cp", attributedToAI: true), .deny, "Cloning the home folder")
        XCTAssertEqual(policy.decision(.files(["/Users/test/Library/LaunchAgents", "/tmp/agents"]), executable: "/bin/mv", attributedToAI: true), .deny, "Write-only folders too")
        XCTAssertEqual(policy.decision(.files(["/Users/test/.zsh_history.new", "/Users/test/.zsh_history"]), executable: "/bin/zsh", attributedToAI: true), .allow, "Files saved beside protected folders")
        XCTAssertEqual(policy.decision(.files(["/Users/test/.configs", "/tmp/x"]), executable: "/bin/mv", attributedToAI: true), .allow, "Folder boundaries")
        XCTAssertEqual(policy.decision(.read(["/Users/test/.config"]), executable: "/bin/ls", attributedToAI: true), .allow, "Listing a folder above is not reading inside")
        XCTAssertEqual(policy.rule(for: .files(["/Users/test/.config", "/tmp/x"])), "/Users/test/.config/gcloud", "One answer per protected location")
        XCTAssertEqual(policy.rule(for: .files(["/Users/test/.aws", "/tmp/x"])), "/Users/test/.aws")
        XCTAssertTrue(policy.protectedFolders.contains("/Users/test/.ssh"))
        XCTAssertTrue(policy.protectedFolders.contains("/Library/LaunchDaemons"))
        for ancestor in ["/Users/test", "/Users", "/Users/test/.config", "/Users/test/Library", "/Library"] {
            XCTAssertTrue(policy.protectedAncestors.contains(ancestor), ancestor)
        }
        XCTAssertFalse(policy.protectedAncestors.contains("/"))
        XCTAssertFalse(policy.protectedAncestors.contains("/Users/test/.ssh"), "Protected folders are listed once, with their own events")
        XCTAssertEqual(policy.protectedAncestors.count, Set(policy.protectedAncestors).count)
        settings.categories.append(.selfProtection)
        let guarded = try settings.policy(home: "/Users/test", appBundle: "/Applications/AILock.app").validated()
        XCTAssertEqual(guarded.decision(.files(["/Applications/AILock.app", "/tmp/AILock.app"]), executable: "/bin/mv", attributedToAI: true), .deny, "Moving the app bundle away")
        XCTAssertEqual(guarded.decision(.files(["/Applications/Safari.app", "/tmp/Safari.app"]), executable: "/bin/mv", attributedToAI: true), .allow)
    }

    func testOwnerRulesGiveSSHItsOwnKeysOnly() throws {
        var settings = AuditProtectionSettings()
        XCTAssertEqual(settings.exceptions, [], "ssh is no longer excepted from every rule")
        settings.mode = .enforce
        settings.categories.append(.containers)
        let policy = try settings.policy(home: "/Users/test").validated()
        let ssh = AuditOwnerRule.ssh
        XCTAssertEqual(policy.decision(.read(["/Users/test/.ssh/id_rsa"]), executable: ssh, attributedToAI: true), .allow)
        XCTAssertEqual(policy.decision(.files(["/Users/test/.ssh/known_hosts"]), executable: ssh, attributedToAI: true), .allow)
        XCTAssertEqual(policy.decision(.files(["/Users/test/.ssh/id_ed25519"]), executable: "/usr/bin/ssh-keygen", attributedToAI: true), .allow)
        XCTAssertEqual(policy.decision(.read(["/Users/test/.aws/credentials"]), executable: ssh, attributedToAI: true), .deny, "ssh -F ~/.aws/credentials would print it")
        XCTAssertEqual(policy.decision(.read(["/Users/test/.docker/config.json"]), executable: ssh, attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.files(["/Users/test/.ssh/id_rsa", "/Users/test/.aws/stolen"]), executable: ssh, attributedToAI: true), .deny, "Every rule a request touches must be owned")
        XCTAssertEqual(policy.decision(.read(["/Users/test/.ssh/id_rsa"]), executable: ssh, ownerRights: false, attributedToAI: true), .deny, "Not a platform binary, or started with -F")
        XCTAssertEqual(policy.decision(.read(["/Users/test/.ssh/id_rsa"]), executable: "/opt/homebrew/bin/ssh", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.read(["/Users/test/.ssh/id_rsa"]), executable: "/usr/bin/scp", attributedToAI: true), .deny, "scp runs ssh, which is checked on its own")
        XCTAssertEqual(policy.decision(.socket("/private/var/run/com.apple.launchd.abc/Listeners"), executable: ssh, attributedToAI: true), .allow, "git push signs in through the agent")
        XCTAssertEqual(policy.decision(.socket("/Users/test/.1password/agent.sock"), executable: ssh, attributedToAI: true), .allow)
        XCTAssertEqual(policy.decision(.socket("/Users/test/.ssh/agent.sock"), executable: ssh, attributedToAI: true), .allow)
        XCTAssertEqual(policy.decision(.socket("/Users/test/.ssh/agent.sock"), executable: "/usr/bin/ssh-add", attributedToAI: true), .deny, "Owning the files is not owning the agent")
        XCTAssertEqual(policy.decision(.socket("/private/var/run/com.apple.launchd.abc/Listeners"), executable: "/usr/bin/ssh-keygen", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.socket("/private/var/run/com.apple.launchd.abc/Listeners"), executable: ssh, ownerRights: false, attributedToAI: true), .deny)
        var withoutKeys = settings; withoutKeys.categories.removeAll { $0 == .ssh }
        XCTAssertEqual(try withoutKeys.policy(home: "/Users/test").validated().decision(.socket("/private/tmp/com.apple.launchd.x/Listeners"), executable: ssh, attributedToAI: true), .allow,
                       "The agent rule keeps its owner when ~/.ssh is not protected")
        XCTAssertEqual(try JSONDecoder().decode(AuditProtectionPolicy.self, from: JSONEncoder().encode(policy)), policy)
        XCTAssertThrowsError(try AuditProtectionPolicy(mode: .enforce, directories: ["/Users/test/.ssh"], files: [], exceptions: [],
                                                       owners: [AuditOwnerRule(rule: "/Users/test/.ssh", executables: ["ssh"])]).validated())
        // Settings saved before owner rules drop the blanket ssh exception and keep the user's own.
        let older = try JSONDecoder().decode(AuditProtectionSettings.self, from: Data(#"{"mode":"ask","categories":["ssh"],"exceptions":["/usr/bin/ssh","/opt/tool"],"revision":2}"#.utf8))
        XCTAssertEqual(older.exceptions, ["/opt/tool"])
        let current = try JSONDecoder().decode(AuditProtectionSettings.self, from: Data(#"{"mode":"ask","categories":["ssh"],"exceptions":["/usr/bin/ssh"],"revision":3}"#.utf8))
        XCTAssertEqual(current.exceptions, ["/usr/bin/ssh"], "An exception the user adds back stays")
    }

    func testStartupScriptsAndAgentConfigurationAreWriteProtected() throws {
        var settings = AuditProtectionSettings()
        XCTAssertTrue(settings.categories.contains(.shellStartup) && settings.categories.contains(.agentConfiguration))
        settings.mode = .enforce
        let policy = try settings.policy(home: "/Users/test").validated()
        let zshrc = "/Users/test/.zshrc", codex = "/Users/test/.codex/config.toml"
        XCTAssertEqual(policy.decision(.read([zshrc]), executable: "/bin/zsh", attributedToAI: true), .allow, "Every shell reads it")
        XCTAssertEqual(policy.decision(.files([zshrc]), executable: "/bin/bash", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.files(["/Users/test/.zshrc.tmp", zshrc]), executable: "/usr/bin/sed", attributedToAI: true), .deny, "sed -i renames a temporary file onto it")
        XCTAssertEqual(policy.decision(.files([zshrc]), executable: "/usr/local/bin/node", aiToolItself: true, attributedToAI: true), .deny, "No AI tool keeps its settings there")
        XCTAssertEqual(policy.decision(.files(["/Users/test/.gitconfig"]), executable: "/usr/bin/git", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.files([zshrc]), executable: "/bin/bash", attributedToAI: false), .allow)
        XCTAssertEqual(policy.decision(.read([codex]), executable: "/bin/cat", attributedToAI: true), .allow)
        XCTAssertEqual(policy.decision(.files([codex]), executable: "/usr/bin/sed", attributedToAI: true), .deny, "A command rewriting the configuration")
        XCTAssertEqual(policy.decision(.files([codex]), executable: "/Users/test/.local/bin/codex", aiToolItself: true, attributedToAI: true), .allow, "The tool saving its own settings")
        XCTAssertEqual(policy.decision(.files(["/Users/test/.claude.json"]), executable: "/usr/bin/python3", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.files(["/Users/test/Library/Application Support/Claude/claude_desktop_config.json"]), executable: "/usr/local/bin/node", attributedToAI: true), .deny,
                       "An MCP server editing the desktop app's server list")
        XCTAssertEqual(policy.decision(.files(["/Users/test/.codex", "/tmp/codex"]), executable: "/bin/mv", aiToolItself: true, attributedToAI: true), .deny, "Moving the folder away")
        XCTAssertEqual(policy.decision(.files(["/Users/test/.codex/history.jsonl"]), executable: "/usr/bin/sed", attributedToAI: true), .allow)
        XCTAssertTrue(policy.protectedAncestors.contains("/Users/test/.codex"))
        let older = try JSONDecoder().decode(AuditProtectionSettings.self, from: Data(#"{"mode":"ask","categories":["ssh"],"exceptions":[],"revision":2}"#.utf8))
        XCTAssertEqual(older.categories, [.ssh, .shellStartup, .agentConfiguration], "Settings saved before gain the new default categories")
        var off = settings; off.categories.removeAll { $0 == .agentConfiguration }
        XCTAssertEqual(try JSONDecoder().decode(AuditProtectionSettings.self, from: JSONEncoder().encode(off)).categories, off.categories, "A category the user turned off stays off")
        // Records: the tool saving ~/.claude.json on every session is not a finding; a command rewriting it is.
        XCTAssertEqual(AuditPathRules.persistenceReason(path: "/Users/test/.claude/settings.json"), "AI 工具配置（钩子、插件与审批）")
        XCTAssertEqual(AuditPathRules.persistenceReason(path: "/Users/test/project/.mcp.json"), "AI 工具配置（钩子、插件与审批）")
        XCTAssertEqual(AuditPathRules.persistenceReason(path: "/Users/test/project/.claude/settings.json"), "AI 工具配置（钩子、插件与审批）")
        XCTAssertNil(AuditPathRules.persistenceReason(path: "/Users/test/project/.claude/settings.local.json"), "Claude Code writes it when you approve a command")
        XCTAssertNil(AuditPathRules.persistenceReason(path: "/Users/test/.claude.json"))
        XCTAssertNil(AuditPathRules.persistenceReason(path: "/Users/test/.mcp.json.bak"))
        let base: [String: Any] = ["eventID": UUID().uuidString, "executable": "/usr/bin/python3", "receivedAt": Date().timeIntervalSince1970, "pid": 7,
                                   "attribution": "descendant", "aiRootKey": "1@2", "aiRootPID": 1, "aiRootExecutable": "/Users/u/.local/bin/claude", "lineage": ["claude", "python3"]]
        let denied = try XCTUnwrap(FileAuditRecord(base.merging(["kind": "auth", "authEvent": "open", "decision": "denied", "path": "/Users/u/.claude.json"]) { $1 }))
        XCTAssertEqual(denied.threat?.title, "修改 AI 工具的配置")
        XCTAssertEqual(denied.threat?.level, .high)
        let saved = try XCTUnwrap(FileAuditRecord(base.merging(["kind": "write", "path": "/Users/u/.claude/settings.json"]) { $1 }))
        XCTAssertEqual(saved.threat?.level, .suspicious, "Recorded, not alarmed: the tool may be saving a setting you changed")
        let moved = try XCTUnwrap(FileAuditRecord(base.merging(["kind": "auth", "authEvent": "rename", "decision": "denied", "path": "/Users/u/.config", "destinationPath": "/tmp/c"]) { $1 }))
        XCTAssertEqual(moved.threat?.title, "挪走或复制受保护的文件夹")
    }

    func testUnansweredPromptsFollowTheTimeoutSetting() throws {
        var settings = AuditProtectionSettings()
        XCTAssertFalse(settings.timeoutBlocks, "Unanswered prompts are allowed unless the user chooses otherwise")
        settings.timeoutBlocks = true
        XCTAssertTrue(settings.policy(home: "/Users/test").timeoutBlocks)
        XCTAssertEqual(try JSONDecoder().decode(AuditProtectionSettings.self, from: JSONEncoder().encode(settings)), settings)
        XCTAssertFalse(try JSONDecoder().decode(AuditProtectionPolicy.self, from: Data(#"{"mode":"ask","directories":["/Users/test/.ssh"],"files":[],"exceptions":[]}"#.utf8)).timeoutBlocks)
        let base: [String: Any] = ["eventID": UUID().uuidString, "executable": "/bin/cat", "receivedAt": Date().timeIntervalSince1970, "pid": 7, "kind": "auth", "authEvent": "open",
                                   "path": "/Users/u/.ssh/id_rsa", "attribution": "descendant", "aiRootKey": "1@2", "aiRootPID": 1, "aiRootExecutable": "/Users/u/.local/bin/claude"]
        let blocked = try XCTUnwrap(FileAuditRecord(base.merging(["decision": "timeout-denied"]) { $1 }))
        XCTAssertEqual(blocked.threatOutcome, .blocked)
        XCTAssertEqual(blocked.outcomeTitle, "超时拦截")
        XCTAssertEqual(blocked.operation, "询问超时：已拦截")
        XCTAssertTrue(FileAuditRecord.promptDecisions.contains("timeout-denied"))
        XCTAssertEqual(try XCTUnwrap(FileAuditRecord(base.merging(["decision": "timeout-allowed"]) { $1 })).threatOutcome, .allowed)
    }

    func testSSHLosesOwnerRightWithAnotherConfigFile() {
        let ssh = AuditOwnerRule.ssh
        for revoking in [["ssh", "-F", "/Users/test/.ssh/id_rsa", "host"], ["ssh", "-F/tmp/x", "host"], ["ssh", "-vF", "/tmp/x", "host"],
                         ["ssh", "host", "-F", "/tmp/x"], ["ssh", "-p", "22", "-F", "id_rsa", "host"],
                         ["ssh", "-F", "/Users/test/.ssh/../.ssh/id_rsa/../.ssh/config", "host"]] {
            XCTAssertTrue(AuditOwnerRule.revokes(executable: ssh, arguments: revoking), "\(revoking)")
        }
        for keeping in [["ssh", "git@github.com", "git-receive-pack 'x.git'"], ["ssh", "-F", "/Users/test/.ssh/config", "host"],
                        ["ssh", "-i", "/Users/test/.ssh/id_rsa", "host"], ["ssh", "-o", "ProxyCommand=ssh -F /tmp/x jump", "host"],
                        ["ssh", "host", "grep", "-F", "pattern", "log"], ["ssh", "--", "-F", "x"], ["ssh"]] {
            XCTAssertFalse(AuditOwnerRule.revokes(executable: ssh, arguments: keeping), "\(keeping)")
        }
        XCTAssertFalse(AuditOwnerRule.revokes(executable: "/usr/bin/scp", arguments: ["scp", "-F", "/tmp/x", "a", "b"]), "scp hands -F to ssh, which is checked itself")
        let revocations = AuditOwnerRevocations(capacity: 2)
        revocations.revoke(pid: 10, start: 100)
        XCTAssertTrue(revocations.isRevoked(pid: 10, start: 100))
        XCTAssertFalse(revocations.isRevoked(pid: 10, start: 200), "A reused PID is another process")
    }

    func testProtectionPolicyCoversAgentSocketsAndRestrictedCommands() throws {
        var settings = AuditProtectionSettings()
        settings.mode = .enforce
        let policy = try settings.policy(home: "/Users/test").validated()
        // Default categories: ssh-agent and privilege commands on; docker, keychain, launchctl and osascript off.
        XCTAssertEqual(policy.decision(.socket("/private/var/run/com.apple.launchd.dEIUEUn9dz/Listeners"), executable: "/usr/bin/ssh-add", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.socket("/private/tmp/com.apple.launchd.abc123/Listeners"), executable: "/usr/bin/ssh-add", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.socket("/System/Volumes/Data/Users/test/.gnupg/S.gpg-agent.ssh"), executable: "/usr/bin/gpg", attributedToAI: true), .deny, "Firmlinked path and gpg-agent name prefix")
        XCTAssertEqual(policy.decision(.socket("/private/var/run/com.apple.launchd.dEIUEUn9dz/Listeners"), executable: "/usr/bin/ssh", attributedToAI: true), .allow, "ssh stays excepted so git push keeps working")
        XCTAssertEqual(policy.decision(.socket("/private/var/run/com.apple.launchd.dEIUEUn9dz/Render"), executable: "/usr/bin/ssh-add", attributedToAI: true), .allow, "Other launchd sockets in the same directory are not agents")
        XCTAssertEqual(policy.decision(.socket("/private/var/run/docker.sock"), executable: "/usr/local/bin/docker", attributedToAI: true), .allow, "Docker socket is opt-in")
        XCTAssertEqual(policy.decision(.socket("/private/var/run/mDNSResponder"), executable: "/usr/bin/curl", attributedToAI: true), .allow)
        XCTAssertEqual(policy.decision(.socket("/Users/test/.ssh/agent.sock"), executable: "/usr/bin/ssh-add", attributedToAI: true), .deny, "A socket inside a protected folder is covered by the folder rule")
        XCTAssertEqual(policy.decision(.exec("/usr/bin/sudo"), executable: "/bin/zsh", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.exec("/usr/bin/sudo"), executable: "/bin/zsh", attributedToAI: false), .allow)
        XCTAssertEqual(policy.decision(.exec("/usr/bin/security"), executable: "/bin/zsh", attributedToAI: true), .allow, "Keychain commands are opt-in because Claude Code uses security itself")
        XCTAssertEqual(policy.decision(.exec("/bin/launchctl"), executable: "/bin/zsh", attributedToAI: true), .allow)
        settings.categories += [.dockerSocket, .credentialCommands, .systemConfigurationCommands, .automationCommands]
        let full = try settings.policy(home: "/Users/test").validated()
        XCTAssertEqual(full.decision(.socket("/Users/test/.colima/default/docker.sock"), executable: "/usr/local/bin/docker", attributedToAI: true), .deny)
        XCTAssertEqual(full.decision(.exec("/usr/bin/osascript"), executable: "/bin/zsh", attributedToAI: true), .deny)
        XCTAssertEqual(full.decision(.exec("/bin/launchctl"), executable: "/bin/zsh", attributedToAI: true), .deny)
        XCTAssertEqual(full.decision(.exec("/bin/ls"), executable: "/bin/zsh", attributedToAI: true), .allow)
        XCTAssertTrue(AuditNotableCommands.all.isSuperset(of: full.executables))
        // Startup item folders: reading is allowed, every modifying access is denied; the system folders are two levels deep.
        XCTAssertEqual(policy.decision(.read(["/Users/test/Library/LaunchAgents/com.example.plist"]), executable: "/bin/cat", attributedToAI: true), .allow)
        XCTAssertEqual(policy.decision(.files(["/Users/test/Library/LaunchAgents/com.example.plist"]), executable: "/usr/bin/tee", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.files(["/tmp/com.example.plist", "/Library/LaunchDaemons/com.example.plist"]), executable: "/bin/cp", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.files(["/Users/test/Library/LaunchAgents/com.example.plist", "/tmp/gone"]), executable: "/bin/mv", attributedToAI: true), .deny)
        XCTAssertEqual(policy.decision(.read(["/Users/test/.ssh/id_rsa"]), executable: "/bin/cat", attributedToAI: true), .deny, "Credential folders deny reads too")
        XCTAssertEqual(policy.decision(.files(["/Users/test/Library/Preferences/x.plist"]), executable: "/usr/bin/tee", attributedToAI: true), .allow)
        XCTAssertEqual(try JSONDecoder().decode(AuditProtectionPolicy.self, from: Data(#"{"mode":"enforce","directories":["/Users/test/.ssh"],"files":[],"exceptions":[]}"#.utf8)).writeDirectories, [])
        XCTAssertNoThrow(try AuditProtectionPolicy(mode: .enforce, directories: [], files: [], exceptions: [], writeDirectories: ["/Library/LaunchAgents"]).validated())
        XCTAssertThrowsError(try AuditProtectionPolicy(mode: .enforce, directories: [], files: [], exceptions: [], writeDirectories: ["/Library"]).validated())
        // Round trip, and a policy from an older host without socket/command keys still decodes.
        XCTAssertEqual(try JSONDecoder().decode(AuditProtectionPolicy.self, from: JSONEncoder().encode(full)), full)
        let legacy = try JSONDecoder().decode(AuditProtectionPolicy.self, from: Data(#"{"mode":"enforce","directories":["/Users/test/.ssh"],"files":[],"exceptions":[]}"#.utf8))
        XCTAssertEqual(legacy.sockets, [])
        XCTAssertEqual(legacy.executables, [])
        XCTAssertEqual(try legacy.validated().decision(.exec("/usr/bin/sudo"), executable: "/bin/zsh", attributedToAI: true), .allow)
        // Commands or sockets alone are a valid policy; relative command paths are not.
        XCTAssertNoThrow(try AuditProtectionPolicy(mode: .enforce, directories: [], files: [], exceptions: [], executables: ["/usr/bin/sudo"]).validated())
        XCTAssertThrowsError(try AuditProtectionPolicy(mode: .enforce, directories: [], files: [], exceptions: [], executables: ["sudo"]).validated())
        XCTAssertThrowsError(try AuditProtectionPolicy(mode: .enforce, directories: [], files: [], exceptions: [], sockets: [AuditSocketRule(prefix: "relative", name: "")]).validated())
        XCTAssertThrowsError(try AuditProtectionPolicy(mode: .enforce, directories: [], files: [], exceptions: [], sockets: [AuditSocketRule(prefix: "/private/var/run/x", name: "a/b")]).validated())
    }

    func testAskModeRulesAndSelfProtection() throws {
        var settings = AuditProtectionSettings()
        XCTAssertFalse(settings.categories.contains(.selfProtection), "Self-protection is opt-in: deploying AI Lock from an AI tool is what it refuses")
        settings.mode = .ask
        let policy = try settings.policy(home: "/Users/test").validated()
        XCTAssertEqual(policy.decision(.read(["/Users/test/.ssh/id_rsa"]), executable: "/bin/cat", attributedToAI: true), .ask)
        XCTAssertEqual(policy.decision(.read(["/Users/test/.ssh/id_rsa"]), executable: "/bin/cat", attributedToAI: false), .allow)
        XCTAssertEqual(policy.decision(.read(["/Users/test/.ssh/id_rsa"]), executable: "/usr/bin/ssh", attributedToAI: true), .allow, "Owner rules apply in ask mode too")
        XCTAssertEqual(policy.rule(for: .read(["/Users/test/.ssh/id_rsa"])), "/Users/test/.ssh", "Every file in a folder shares its rule, so one answer covers a recursive copy")
        XCTAssertEqual(policy.rule(for: .files(["/tmp/x", "/System/Volumes/Data/Users/test/.netrc"])), "/Users/test/.netrc")
        XCTAssertEqual(policy.rule(for: .socket("/private/var/run/com.apple.launchd.abc/Listeners")), "/private/var/run/com.apple.launchd.*/Listeners")
        XCTAssertEqual(policy.rule(for: .socket("/Users/test/.gnupg/S.gpg-agent.ssh")), "/Users/test/.gnupg/S.gpg-agent*")
        XCTAssertNil(policy.rule(for: .read(["/Users/test/notes.txt"])))
        XCTAssertNil(policy.rule(for: .process("/Applications/AILock.app/Contents/MacOS/AILock")))
        settings.categories.append(.selfProtection)
        let guarded = try settings.policy(home: "/Users/test", appBundle: "/Applications/AILock.app").validated()
        let host = "/Applications/AILock.app/Contents/MacOS/AILock"
        XCTAssertEqual(guarded.decision(.process(host), executable: "/usr/bin/pkill", attributedToAI: true), .ask)
        XCTAssertEqual(guarded.decision(.process("/System/Volumes/Data" + host), executable: "/bin/kill", attributedToAI: true), .ask)
        XCTAssertEqual(guarded.decision(.process(host), executable: "/usr/bin/pkill", attributedToAI: false), .allow, "The user can still quit AI Lock")
        XCTAssertEqual(guarded.decision(.process("/Applications/Safari.app/Contents/MacOS/Safari"), executable: "/usr/bin/pkill", attributedToAI: true), .allow)
        XCTAssertEqual(guarded.decision(.read(["/Applications/AILock.app/Contents/Info.plist"]), executable: "/bin/cat", attributedToAI: true), .allow, "The bundle stays readable")
        XCTAssertEqual(guarded.decision(.files([host]), executable: "/usr/bin/ditto", attributedToAI: true), .ask)
        XCTAssertEqual(guarded.decision(.files(["/Users/test/Library/Application Support/AILock/file-audit-history.json"]), executable: "/bin/rm", attributedToAI: true), .ask)
        let hookDatabase = "/Users/test/Library/Application Support/AILock/agent-hook-history.sqlite3"
        XCTAssertEqual(guarded.decision(.files([hookDatabase]), executable: host, attributedToAI: true), .allow, "The agent-hook helper writes its database from inside the AI tree")
        XCTAssertEqual(guarded.decision(.files([hookDatabase + "-wal"]), executable: host, attributedToAI: true), .allow)
        XCTAssertEqual(guarded.decision(.files(["/Users/test/Library/Application Support/AILock/security-timeline.json", hookDatabase]), executable: "/bin/mv", attributedToAI: true), .ask,
                       "Renaming a protected file onto the exempt name is still a write to the protected file")
        XCTAssertEqual(guarded.decision(.read(["/Users/test/Library/Preferences/com.laogu.ailock.plist"]), executable: "/usr/bin/plutil", attributedToAI: true), .ask)
        XCTAssertEqual(guarded.decision(.preferences("com.laogu.ailock"), executable: "/usr/bin/defaults", attributedToAI: true), .ask)
        XCTAssertEqual(guarded.decision(.preferences("ailock"), executable: "/usr/bin/defaults", attributedToAI: true), .ask, "-app names match case-insensitively")
        XCTAssertEqual(guarded.decision(.preferences("com.apple.dock"), executable: "/usr/bin/defaults", attributedToAI: true), .allow)
        var enforce = guarded; enforce.mode = .enforce
        XCTAssertEqual(enforce.decision(.process(host), executable: "/usr/bin/pkill", attributedToAI: true), .deny)
        XCTAssertEqual(try JSONDecoder().decode(AuditProtectionPolicy.self, from: JSONEncoder().encode(guarded)), guarded)
        XCTAssertEqual(try JSONDecoder().decode(AuditProtectionMode.self, from: Data(#""ask""#.utf8)), .ask)
        XCTAssertNoThrow(try AuditProtectionPolicy(mode: .ask, directories: [], files: [], exceptions: [], processes: [host]).validated(), "Self-protection alone is a valid policy")
        XCTAssertThrowsError(try AuditProtectionPolicy(mode: .enforce, directories: [], files: [], exceptions: [], processes: ["AILock"]).validated())
        XCTAssertThrowsError(try AuditProtectionPolicy(mode: .enforce, directories: [], files: [], exceptions: [], preferenceDomains: ["com.x/../y"]).validated())
    }

    func testPreferenceCommandParsing() {
        XCTAssertEqual(AuditPreferenceCommand.mutatedDomain(["defaults", "write", "com.laogu.ailock", "audit.protection.v1", "-data", "00"]), "com.laogu.ailock")
        XCTAssertEqual(AuditPreferenceCommand.mutatedDomain(["defaults", "-currentHost", "delete", "com.laogu.ailock"]), "com.laogu.ailock")
        XCTAssertEqual(AuditPreferenceCommand.mutatedDomain(["defaults", "-host", "mac", "write", "com.laogu.ailock", "k", "v"]), "com.laogu.ailock")
        XCTAssertEqual(AuditPreferenceCommand.mutatedDomain(["defaults", "write", "-app", "/Applications/AILock.app", "k", "v"]), "AILock")
        XCTAssertEqual(AuditPreferenceCommand.mutatedDomain(["defaults", "import", "/Users/test/Library/Preferences/com.laogu.ailock.plist", "/tmp/x.plist"]), "com.laogu.ailock")
        XCTAssertEqual(AuditPreferenceCommand.mutatedDomain(["defaults", "write", "-g", "AppleLanguages", "x"]), "NSGlobalDomain")
        XCTAssertNil(AuditPreferenceCommand.mutatedDomain(["defaults", "read", "com.laogu.ailock"]), "Reads are not changes")
        XCTAssertNil(AuditPreferenceCommand.mutatedDomain(["defaults", "write"]))
    }

    func testDownloadChainAndPersistenceReasons() {
        let tracker = AuditDownloadTracker(window: 600)
        XCTAssertTrue(AuditDownloadTracker.isTool("/usr/bin/curl"))
        XCTAssertFalse(AuditDownloadTracker.isTool("/usr/bin/swiftc"), "Building and running one's own code is not a download")
        tracker.recordWrite(path: "/private/tmp/x.sh", root: "1@1", tool: "/usr/bin/curl", now: 100)
        XCTAssertNil(tracker.match(paths: ["/private/tmp/x.sh"], root: "2@2", now: 110), "Another AI tree's download is not this chain")
        XCTAssertEqual(tracker.recordModeChange(path: "/private/tmp/x.sh", root: "1@1", executable: true, now: 120)?.tool, "curl")
        tracker.recordMove(from: "/private/tmp/x.sh", to: "/Users/test/bin/x", root: "1@1", now: 130)
        let hit = tracker.match(paths: ["/bin/sh", "/Users/test/bin/x"], root: "1@1", now: 140)
        XCTAssertEqual(hit?.path, "/Users/test/bin/x")
        XCTAssertEqual(hit?.entry.madeExecutable, true)
        XCTAssertNil(tracker.match(paths: ["/private/tmp/x.sh"], root: "1@1", now: 800), "Old downloads expire")
        XCTAssertEqual(AuditPathRules.persistenceReason(path: "/Users/test/.zshrc"), "Shell 启动脚本")
        XCTAssertEqual(AuditPathRules.persistenceReason(path: "/System/Volumes/Data/Users/test/.gitconfig"), "Git 全局配置")
        XCTAssertNotNil(AuditPathRules.persistenceReason(path: "/Users/test/project/.git/hooks/pre-commit"))
        XCTAssertNil(AuditPathRules.persistenceReason(path: "/Users/test/project/.git/hooks/pre-commit.sample"), "git init writes sample hooks that never run")
        XCTAssertNil(AuditPathRules.persistenceReason(path: "/Users/test/project/.zshrc"), "Only the home folder's startup files run")
        func record(_ kind: String, _ path: String, ai: Bool) -> FileAuditRecord {
            var payload: [String: Any] = ["kind": kind, "path": path, "executable": "/bin/zsh", "receivedAt": 1.0, "pid": 5, "attribution": ai ? "descendant" : "none"]
            if ai { payload["aiRootKey"] = "1@1" }
            return FileAuditRecord(payload)!
        }
        XCTAssertEqual(record("write", "/Users/test/.zshrc", ai: true).sensitiveReason, "Shell 启动脚本")
        XCTAssertNil(record("open", "/Users/test/.zshrc", ai: true).sensitiveReason, "Every shell reads .zshrc; only changes count")
        XCTAssertNil(record("write", "/Users/test/.zshrc", ai: false).sensitiveReason)
        XCTAssertEqual(record("copyfile", "/Volumes/USB/notes.txt", ai: true).sensitiveReason, "写入外部卷 / 网络共享")
        XCTAssertEqual(record("exec-downloaded", "/tmp/x", ai: true).sensitiveReason, "执行刚下载的文件")
        XCTAssertTrue(record("listing", "/Users/test/.ssh", ai: true).isBehavior)
        XCTAssertTrue(record("authorization", "system.privilege.admin", ai: false).isSecurity)
    }

    func testAskPromptAndOutcomeRecords() {
        let payload: [String: Any] = ["kind": "auth-prompt", "promptID": "p1", "respondBy": 1_000.0, "rule": "/Users/test/.ssh", "authEvent": "open",
                                      "path": "/Users/test/.ssh/id_rsa", "executable": "/bin/cat", "receivedAt": 900.0, "pid": 7, "attribution": "descendant",
                                      "aiRootKey": "1@1", "aiRootExecutable": "/Applications/Claude.app/Contents/MacOS/Claude", "lineage": ["Claude", "zsh", "cat"]]
        let prompt = AuditPrompt(payload)
        XCTAssertEqual(prompt?.application, "Claude")
        XCTAssertEqual(prompt?.action, "打开")
        XCTAssertEqual(prompt?.rule, "/Users/test/.ssh")
        XCTAssertEqual(prompt?.lineage, ["Claude", "zsh", "cat"])
        XCTAssertNil(AuditPrompt(payload.merging(["kind": "auth"]) { $1 }), "Only announcements are prompts")
        for (decision, operation) in [("user-allowed", "询问：已允许"), ("user-denied", "询问：已拒绝"), ("timeout-allowed", "询问超时：已放行"), ("denied", "已拦截访问"), ("would-deny", "演练：本应拦截")] {
            XCTAssertEqual(FileAuditRecord(payload.merging(["kind": "auth", "decision": decision]) { $1 })?.operation, operation)
        }
        let tamper = FileAuditRecord(payload.merging(["kind": "auth", "decision": "denied", "authEvent": "signal", "path": "/Applications/AILock.app/Contents/MacOS/AILock"]) { $1 })!
        XCTAssertTrue(tamper.isBehavior)
        XCTAssertEqual(tamper.sensitiveReason, "试图关闭或篡改 AI Lock")
        XCTAssertEqual(tamper.actionTitle, "向 AI Lock 发送信号")
    }

    func testCredentialSocketHeuristicAndBaselineSigningID() {
        XCTAssertTrue(AuditSocketRule.isCredentialSocket("/private/var/run/com.apple.launchd.dEIUEUn9dz/Listeners"))
        XCTAssertTrue(AuditSocketRule.isCredentialSocket("/Users/u/.gnupg/S.gpg-agent.ssh"))
        XCTAssertTrue(AuditSocketRule.isCredentialSocket("/Users/u/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"))
        XCTAssertTrue(AuditSocketRule.isCredentialSocket("/private/var/run/docker.sock"))
        XCTAssertTrue(AuditSocketRule.isCredentialSocket("/Users/u/.colima/default/docker.sock"))
        XCTAssertTrue(AuditSocketRule.isCredentialSocket("/Users/u/.ssh/agent.sock"), "Anything inside a sensitive folder counts")
        XCTAssertFalse(AuditSocketRule.isCredentialSocket("/Users/u/.codex/ipc/ipc.sock"), "IDE IPC sockets are routine")
        XCTAssertFalse(AuditSocketRule.isCredentialSocket("/private/var/run/mDNSResponder"))
        XCTAssertFalse(AuditSocketRule.isCredentialSocket("/private/var/run/com.apple.launchd.dEIUEUn9dz/Render"))
        // A pre-existing IDE helper known only by signing ID becomes a baseline root; its earlier shell inherits it.
        let tree = AuditProcessTree()
        tree.reset(baseline: [AuditBaselineProcess(pid: 40, ppid: 1, executable: "/Applications/Devin.app/Contents/Frameworks/Devin Helper (Plugin).app/Contents/MacOS/Devin Helper (Plugin)", script: nil, start: 100, signingID: "ai.claude-code.helper"),
                              AuditBaselineProcess(pid: 41, ppid: 40, executable: "/bin/bash", script: nil, start: 200),
                              AuditBaselineProcess(pid: 42, ppid: 1, executable: "/bin/bash", script: nil, start: 300)], startedAt: 1_000)
        XCTAssertEqual(tree.resolve(facts(41, 3, "/bin/bash", start: 200)).kind, "baseline")
        XCTAssertEqual(tree.resolve(facts(41, 3, "/bin/bash", start: 200)).root?.evidence, "signingID")
        XCTAssertNil(tree.resolve(facts(42, 3, "/bin/bash", start: 300)).root)
        // A new process whose responsible process is a baseline AI root is attributed through it.
        let service = tree.resolve(facts(90, 1, "/usr/libexec/svc", parent: AuditProcessKey(pid: 1, version: 1), responsible: AuditProcessKey(pid: 40, version: 1), start: 5_000_000))
        XCTAssertEqual(service.kind, "responsible")
        XCTAssertEqual(service.root?.id, "40@100")
    }

    func testBehaviorRecordsCarryTheirOwnReason() throws {
        let base: [String: Any] = ["eventID": UUID().uuidString, "executable": "/bin/zsh", "receivedAt": Date().timeIntervalSince1970, "pid": 7,
                                   "attribution": "descendant", "aiRootKey": "1@2", "aiRootPID": 1, "aiRootExecutable": "/Users/u/.local/bin/claude", "lineage": ["claude", "zsh"]]
        let exec = try XCTUnwrap(FileAuditRecord(base.merging(["kind": "exec", "path": "/usr/bin/sudo", "detail": "launchctl", "cwd": "/Users/u/project", "tty": "/dev/ttys003"]) { $1 }))
        XCTAssertTrue(exec.isBehavior)
        XCTAssertEqual(exec.operation, "执行命令")
        XCTAssertEqual(exec.sensitiveReason, "提权 / 账户命令")
        XCTAssertEqual(exec.detail, "launchctl")
        XCTAssertEqual(exec.processMetadata["cwd"], "/Users/u/project")
        XCTAssertEqual(exec.processMetadata["tty"], "/dev/ttys003")
        XCTAssertTrue(exec.isAI)
        let socket = try XCTUnwrap(FileAuditRecord(base.merging(["kind": "socket", "path": "/private/var/run/com.apple.launchd.x/Listeners"]) { $1 }))
        XCTAssertEqual(socket.sensitiveReason, "凭据代理 / 容器 socket")
        let deniedExec = try XCTUnwrap(FileAuditRecord(base.merging(["kind": "auth", "authEvent": "exec", "decision": "denied", "path": "/usr/bin/sudo"]) { $1 }))
        XCTAssertTrue(deniedExec.isBehavior)
        XCTAssertEqual(deniedExec.actionTitle, "执行命令")
        XCTAssertEqual(deniedExec.sensitiveReason, "提权 / 账户命令")
        XCTAssertTrue(deniedExec.explanation.contains("受限命令"))
        let clone = try XCTUnwrap(FileAuditRecord(base.merging(["kind": "clone", "path": "/Users/u/.ssh/id_ed25519", "destinationPath": "/tmp/k"]) { $1 }))
        XCTAssertFalse(clone.isBehavior)
        XCTAssertEqual(clone.operation, "克隆")
        XCTAssertEqual(clone.sensitiveReason, "密钥目录")
        // Behaviour events survive retention trimming like other sensitive records, and round-trip the detail field.
        let kept = AuditRetention.trim([exec, clone], limit: 1)
        XCTAssertEqual(kept.count, 1)
        let decoded = try JSONDecoder().decode([FileAuditRecord].self, from: JSONEncoder().encode([exec]))
        XCTAssertEqual(decoded.first?.detail, "launchctl")
        XCTAssertEqual(decoded.first?.sensitiveReason, "提权 / 账户命令")
    }

    func testProcessSnapshotDescriptorsAndNodeLookup() throws {
        // A minimal row from an older extension decodes; derived flags read the optional fields safely.
        let minimal = try JSONDecoder().decode(AuditProcessDescriptor.self, from: Data(#"{"pid":7,"parentPID":1,"uid":501,"start":9,"executable":"/bin/zsh"}"#.utf8))
        XCTAssertEqual(minimal.id, "7@9")
        XCTAssertFalse(minimal.isUnsigned, "Unknown identity is not reported as unsigned")
        XCTAssertFalse(minimal.isAdHoc)
        XCTAssertFalse(minimal.isAttributedToAI)
        var described = minimal
        described.identitySource = "security"; described.signingID = ""; described.teamID = ""; described.codeSigningFlags = 0x2
        XCTAssertTrue(described.isUnsigned)
        XCTAssertTrue(described.isAdHoc)
        described.aiRootPID = 3
        XCTAssertTrue(described.isAttributedToAI)
        let snapshot = AuditProcessSnapshot(generatedAt: 1, portsScannedAt: nil, processes: [described])
        XCTAssertEqual(try JSONDecoder().decode(AuditProcessSnapshot.self, from: JSONEncoder().encode(snapshot)), snapshot)
        // nodesByPID prefers the tracked instance over the baseline entry and the newest pidversion.
        let tree = AuditProcessTree()
        tree.reset(baseline: [AuditBaselineProcess(pid: 70, ppid: 1, executable: "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT", script: nil, start: 100),
                              AuditBaselineProcess(pid: 80, ppid: 1, executable: "/usr/bin/vim", script: nil, start: 300)], startedAt: 1_000)
        _ = tree.resolve(facts(70, 2, "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT", start: 100))
        tree.exec(from: facts(90, 1, "/bin/zsh", start: 2_000), to: facts(90, 2, "/usr/bin/sudo", start: 2_000))
        let nodes = tree.nodesByPID()
        XCTAssertEqual(nodes[70]?.root?.id, "70@100")
        XCTAssertEqual(nodes[80]?.executable, "/usr/bin/vim")
        XCTAssertEqual(nodes[90]?.executable, "/usr/bin/sudo")
        XCTAssertNil(nodes[91])
    }

    func testProcessTreeUsesEnvironmentMarkerAndInheritsWorkingDirectory() {
        let tree = AuditProcessTree()
        tree.reset(baseline: [], startedAt: 1_000_000)
        XCTAssertTrue(AuditAIRules.environmentMarker(name: "CLAUDECODE"))
        XCTAssertFalse(AuditAIRules.environmentMarker(name: "CLAUDE_CONFIG_DIR"), "User-exported configuration variables must not mark processes")
        XCTAssertEqual(AuditAIRules.evidence(executable: "/opt/homebrew/bin/node", signingID: "", script: "/tmp/app.js", environment: "CLAUDECODE"), "environment")
        XCTAssertEqual(AuditAIRules.evidence(executable: "/Users/u/.local/bin/claude", signingID: "", script: nil, environment: "CLAUDECODE"), "executable", "Name rules win over the environment")
        var agent = facts(500, 1, "/opt/homebrew/bin/node", start: 2_000_000)
        agent.environment = "CLAUDECODE"; agent.cwd = "/Users/u/project"
        let root = tree.resolve(agent)
        XCTAssertEqual(root.kind, "self")
        XCTAssertEqual(root.root?.evidence, "environment")
        XCTAssertEqual(root.cwd, "/Users/u/project")
        // fork inherits cwd; exec without a cwd keeps it; exec with a cwd replaces it.
        tree.fork(parent: agent, child: facts(501, 1, "/opt/homebrew/bin/node", parent: agent.key, start: 3_000_000))
        tree.exec(from: facts(501, 1, "/opt/homebrew/bin/node", parent: agent.key, start: 3_000_000), to: facts(501, 2, "/bin/zsh", parent: agent.key, start: 3_000_000))
        let shell = tree.resolve(facts(501, 2, "/bin/zsh", parent: agent.key, start: 3_000_000))
        XCTAssertEqual(shell.kind, "descendant")
        XCTAssertEqual(shell.cwd, "/Users/u/project")
        // Children inherit the marker variables; inside the tree they stay descendants rather than becoming roots.
        var catFacts = facts(501, 9, "/bin/cat", parent: agent.key, start: 3_000_000)
        catFacts.environment = "CLAUDECODE"
        tree.exec(from: facts(501, 2, "/bin/zsh", parent: agent.key, start: 3_000_000), to: catFacts)
        XCTAssertEqual(tree.resolve(catFacts).kind, "descendant")
        XCTAssertEqual(tree.resolve(catFacts).root?.id, "500@2000000")
        tree.exec(from: catFacts, to: facts(501, 2, "/bin/zsh", parent: agent.key, start: 3_000_000))
        var moved = facts(501, 3, "/usr/bin/sudo", parent: agent.key, start: 3_000_000)
        moved.cwd = "/Users/u/other"
        tree.exec(from: facts(501, 2, "/bin/zsh", parent: agent.key, start: 3_000_000), to: moved)
        XCTAssertEqual(tree.resolve(moved).cwd, "/Users/u/other")
        XCTAssertNil(tree.resolve(facts(600, 1, "/opt/homebrew/bin/node", start: 2_500_000)).root, "Without a marker a plain node process stays unattributed")
    }

    func testWholeMachineFocusAndRepeatFilter() {
        XCTAssertTrue(AuditFocus.keeps(kind: "open", path: "/Users/u/.ssh/id_rsa", modified: nil, sensitive: true, attributed: false))
        XCTAssertFalse(AuditFocus.keeps(kind: "open", path: "/Users/u/notes.txt", modified: nil, sensitive: false, attributed: false))
        XCTAssertTrue(AuditFocus.keeps(kind: "write", path: "/Users/u/project/main.swift", modified: nil, sensitive: false, attributed: true))
        XCTAssertFalse(AuditFocus.keeps(kind: "close", path: "/Users/u/project/main.swift", modified: false, sensitive: false, attributed: true))
        XCTAssertTrue(AuditFocus.keeps(kind: "close", path: "/Users/u/project/main.swift", modified: true, sensitive: false, attributed: true))
        XCTAssertFalse(AuditFocus.keeps(kind: "open", path: "/usr/lib/libSystem.B.dylib", modified: nil, sensitive: false, attributed: true))
        XCTAssertFalse(AuditFocus.keeps(kind: "open", path: "/Users/u/project/main.swift", modified: nil, sensitive: false, attributed: true), "Ordinary reads by AI trees are not recorded")
        XCTAssertTrue(AuditFocus.keeps(kind: "open", path: "/Users/u/.ssh/id_rsa", modified: nil, sensitive: true, attributed: true), "Sensitive reads by AI trees are")
        XCTAssertTrue(AuditFocus.keeps(kind: "unlink", path: "/Users/u/project/main.swift", modified: nil, sensitive: false, attributed: true))
        // Apple daemons maintaining their own stores (secd writing keychain-2.db) are routine; tools run by a shell are not services.
        XCTAssertFalse(AuditFocus.keeps(kind: "write", path: "/Users/u/Library/Keychains/X/keychain-2.db", modified: nil, sensitive: true, attributed: false, systemService: true))
        XCTAssertTrue(AuditFocus.keeps(kind: "open", path: "/Users/u/.ssh/id_rsa", modified: nil, sensitive: true, attributed: false, systemService: false))
        XCTAssertTrue(AuditFocus.keeps(kind: "open", path: "/Users/u/.ssh/id_rsa", modified: nil, sensitive: true, attributed: true, systemService: true), "An AI tree is never routine")
        let repeats = AuditRepeatFilter(window: 10, capacity: 2)
        XCTAssertFalse(repeats.isRepeat("a", now: 0))
        XCTAssertTrue(repeats.isRepeat("a", now: 5))
        XCTAssertFalse(repeats.isRepeat("a", now: 11))
        XCTAssertFalse(repeats.isRepeat("b", now: 11))
        XCTAssertFalse(repeats.isRepeat("c", now: 11), "A full table resets instead of growing")
    }

    func testAttributedRecordsCorrelateWithLaterNetworkOnly() throws {
        let base: [String: Any] = ["kind": "open", "path": "/Users/u/.ssh/id_rsa", "executable": "/bin/cat", "pid": 300, "receivedAt": 1_000.0,
                                   "attribution": "descendant", "aiRootPID": 100, "aiRootKey": "100@2000000",
                                   "aiRootExecutable": "/Applications/Claude.app/Contents/MacOS/Claude", "lineage": ["Claude", "zsh", "cat"]]
        let record = try XCTUnwrap(FileAuditRecord(base))
        XCTAssertTrue(record.isAI, "Process-tree attribution marks /bin/cat as AI activity")
        XCTAssertEqual(record.aiLabel, "AI 子进程")
        XCTAssertTrue(record.aiEvidence.contains("Claude → zsh → cat"))
        XCTAssertEqual(try JSONDecoder().decode(FileAuditRecord.self, from: JSONEncoder().encode(record)).attribution, record.attribution)
        var unattributed = base; unattributed["attribution"] = "none"; unattributed["aiRootKey"] = nil
        XCTAssertFalse(try XCTUnwrap(FileAuditRecord(unattributed)).isAI)
        func connection(_ time: Double, root: String = "100@2000000", preexisting: Bool = false) -> NetworkAuditRecord {
            NetworkAuditRecord(["kind": "network", "remote": "1.2.3.4:443", "executable": "/x", "pid": 1, "receivedAt": time,
                                "aiRootKey": root, "preexisting": preexisting])!
        }
        let network = [connection(990), connection(1_010), connection(1_050, root: "9@9"), connection(1_060, preexisting: true), connection(1_200)]
        XCTAssertEqual(AuditCorrelation.networkAfter(record, in: network).map(\.date.timeIntervalSince1970), [1_010])
        XCTAssertEqual(AuditCorrelation.correlatedIDs(files: [record], network: network), [record.id])
        XCTAssertTrue(AuditCorrelation.correlatedIDs(files: [record], network: [connection(990), connection(1_200)]).isEmpty)
        var auth = base; auth["kind"] = "auth"; auth["decision"] = "denied"; auth["authEvent"] = "open"
        let blocked = try XCTUnwrap(FileAuditRecord(auth))
        XCTAssertEqual(blocked.operation, "已拦截访问")
        XCTAssertEqual(blocked.actionTitle, "打开")
        XCTAssertTrue(blocked.explanation.contains("拒绝不代表此前没有读取"))
    }

    func testRetentionKeepsSensitiveAndBlockedEventsFirst() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func record(_ path: String, kind: String = "open", age: Double) -> FileAuditRecord {
            FileAuditRecord(["kind": kind, "path": path, "executable": "/bin/cat", "pid": 1, "receivedAt": now.timeIntervalSince1970 - age])!
        }
        let events = [record("/tmp/new", age: 1), record("/Users/u/.ssh/key", age: 2), record("/tmp/mid", age: 3),
                      record("/tmp/blocked", kind: "auth", age: 4), record("/tmp/old", age: 5), record("/tmp/expired", age: 8 * 86400)]
        XCTAssertEqual(AuditRetention.trim(events, limit: 3, now: now).map(\.path), ["/tmp/new", "/Users/u/.ssh/key", "/tmp/blocked"])
        XCTAssertEqual(AuditRetention.trim(events, limit: 10, now: now).count, 5)
    }

    func testSystemProbeSeesCurrentProcess() throws {
        let pid = getpid()
        let info = try XCTUnwrap(AuditSystemProbe.bsdInfo(pid: pid))
        XCTAssertEqual(info.ppid, getppid())
        XCTAssertNotNil(AuditSystemProbe.sockets(pid: pid, start: info.start))
        XCTAssertNil(AuditSystemProbe.sockets(pid: pid, start: info.start + 1), "A different start time means another process instance")
        XCTAssertTrue(AuditSystemProbe.baseline().contains { $0.pid == pid && $0.start == info.start })
        XCTAssertNotNil(AuditSystemProbe.selfAuditToken())
        XCTAssertEqual(AuditSystemProbe.firstOperand(["node", "--inspect", "/x/cli.js", "run"]), "/x/cli.js")
    }

    func testPlainLanguageThreatsIncidentsAndStats() {
        let now = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        func event(_ kind: String, path: String, age: Double, pid: Int = 7, decision: String? = nil, authEvent: String? = nil,
                   executable: String = "/bin/cat", extra: [String: Any] = [:]) -> FileAuditRecord {
            var payload: [String: Any] = ["eventID": UUID().uuidString, "kind": kind, "path": path, "executable": executable,
                                          "receivedAt": now.addingTimeInterval(-age).timeIntervalSince1970, "pid": pid, "attribution": "descendant",
                                          "aiRootKey": "1@1", "aiRootExecutable": "/Users/test/.local/share/claude/versions/2.0.1", "lineage": ["2.0.1", "zsh", "cat"]]
            if let decision { payload["decision"] = decision }
            if let authEvent { payload["authEvent"] = authEvent }
            payload.merge(extra) { $1 }
            return FileAuditRecord(payload)!
        }
        XCTAssertEqual(AuditAIRules.displayName(executable: "/Users/test/.local/share/claude/versions/2.0.1"), "Claude Code")
        XCTAssertEqual(AuditAIRules.displayName(executable: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Plugin).app/Contents/MacOS/Cursor Helper (Plugin)"), "Cursor")
        XCTAssertEqual(AuditAIRules.displayName(executable: "/opt/homebrew/bin/node", lineage: ["node"]), "node", "Unknown tools keep their program name")

        let ssh = event("open", path: "/Users/test/.ssh/id_rsa", age: 10)
        XCTAssertEqual(ssh.threat?.title, "访问你的 SSH 密钥")
        XCTAssertEqual(ssh.threat?.level, .high)
        XCTAssertEqual(ssh.aiTool, "Claude Code")
        XCTAssertEqual(ssh.threatOutcome, .recorded)
        XCTAssertEqual(event("open", path: "/Users/test/project/.env", age: 10).threat?.level, .suspicious)
        XCTAssertEqual(event("open", path: "/Users/test/Library/Keychains/login.keychain-db", age: 10).threat?.level, .suspicious,
                       "Every keychain API user opens the file; it must not raise a notification")
        XCTAssertEqual(event("clone", path: "/Users/test/Library/Keychains/login.keychain-db", age: 10).threat?.level, .high, "Copying the file out is the offline attack")
        let node = "/opt/homebrew/Cellar/node/25.8.1_1/bin/node"
        XCTAssertEqual(event("open", path: "/Users/test/.npmrc", age: 10, executable: node, extra: ["openFlags": 16777217]).threat?.title, "读取 npm 配置文件",
                       "npm reads its own config on every run; it must not raise a notification")
        XCTAssertEqual(event("open", path: "/Users/test/.npmrc", age: 10, executable: node, extra: ["openFlags": 16777217]).threat?.level, .suspicious)
        XCTAssertEqual(event("close", path: "/Users/test/.npmrc", age: 10, executable: node).threat?.level, .suspicious)
        XCTAssertEqual(event("open", path: "/Users/test/.npmrc", age: 10, executable: node, extra: ["openFlags": 16777218]).threat?.level, .high, "Opening for writing is not a config read")
        XCTAssertEqual(event("close", path: "/Users/test/.npmrc", age: 10, executable: node, extra: ["modified": true]).threat?.level, .high)
        XCTAssertEqual(event("copyfile", path: "/Users/test/.npmrc", age: 10, executable: node).threat?.level, .high, "A copy is what leaks the token")
        XCTAssertEqual(event("open", path: "/Users/test/.npmrc", age: 10).threat?.level, .high, "Other programs reading it stay high")
        XCTAssertNil(event("open", path: "/Users/test/Library/Caches/ShipIt/update.x/Devin.app/Contents/Resources/server/.npmrc", age: 10).threat,
                     "An updater unpacking an app is not touching the user's credentials")
        XCTAssertEqual(event("listing", path: "/Users/test/.ssh", age: 10).threat?.title, "查看密钥文件夹里有什么", "The behaviour wins over the folder it touched")
        XCTAssertEqual(event("auth", path: "/Users/test/.gnupg/S.gpg-agent", age: 10, decision: "denied", authEvent: "uipc_connect").threat?.title, "借用你的密钥代理")
        XCTAssertNil(event("open", path: "/Users/test/project/main.swift", age: 10).threat, "Ordinary files are not threats")
        XCTAssertEqual(event("auth", path: "/Users/test/Library/LaunchAgents/x.plist", age: 10, decision: "denied", authEvent: "create").threat?.title, "改动开机自启动项",
                       "Write-only folders carry no path reason of their own")
        XCTAssertEqual(event("auth", path: "/Applications/AILock.app/Contents/MacOS/AILock", age: 10, decision: "denied", authEvent: "signal").threat?.category, .tampering)
        XCTAssertEqual(event("auth", path: "/Users/test/.ssh/id_rsa", age: 10, decision: "user-denied", authEvent: "open").threatOutcome, .blocked)
        XCTAssertEqual(event("auth", path: "/Users/test/.ssh/id_rsa", age: 10, decision: "timeout-allowed", authEvent: "open").threatOutcome, .allowed)
        let human = FileAuditRecord(["eventID": UUID().uuidString, "kind": "open", "path": "/Users/test/.ssh/id_rsa", "executable": "/bin/cat",
                                     "receivedAt": now.timeIntervalSince1970, "pid": 3, "attribution": "none", "lineage": ["cat"]])!
        XCTAssertNil(human.threat, "Only AI process trees are counted")

        // A burst merges into one incident; the open that follows an answered request is the same access, not a second one.
        let allowed = event("auth", path: "/Users/test/.ssh/id_rsa", age: 30, pid: 9, decision: "user-allowed", authEvent: "open")
        let followingOpen = event("open", path: "/Users/test/.ssh/id_rsa", age: 29, pid: 9)
        let burst = (0..<5).map { event("open", path: "/Users/test/.ssh/key\($0)", age: Double(100 + $0)) }
        let older = event("open", path: "/Users/test/.ssh/id_rsa", age: 3 * 86400)
        let incidents = AuditThreatDigest.incidents(([followingOpen, allowed] + burst + [older]).sorted { $0.date > $1.date })
        XCTAssertEqual(incidents.map(\.count), [1, 5, 1])
        XCTAssertEqual(incidents.map(\.outcome), [.allowed, .recorded, .recorded])

        let stats = AuditThreatStats(incidents, now: now)
        XCTAssertEqual(stats.today, AuditThreatStats.Counts(blocked: 0, allowed: 1, recorded: 1))
        XCTAssertEqual(stats.week.total, 3)
        XCTAssertEqual(stats.days.count, 7)
        XCTAssertEqual(stats.days.last?.counts.total, 2)
        XCTAssertEqual(stats.tools, [AuditThreatStats.Tool(name: "Claude Code", count: 3, high: 3)])
        XCTAssertEqual(stats.categories.map(\.category), [.credentials])
        XCTAssertEqual(stats.unblockedHighToday, 2)
    }
}
