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
    }
    func testSettingsMigrationKeepsStableIdentifiers() {
        let suite = "ailock.core-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["文件活动": 3, "应用日志": 8], forKey: "overview.hotkeys")
        defaults.set("⌃ Space", forKey: "search.hotkey")
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.moduleHotkeys, ["files": 3, "logs": 8])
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
        settings.clipboardRetentionDays = 999; XCTAssertEqual(settings.clipboardRetentionDays, 30)
        settings.clipboardExcludedBundleIDs = ["x", "", "x"]; XCTAssertEqual(settings.clipboardExcludedBundleIDs, ["x"])
        defaults.set(99, forKey: "ailock.settings.schemaVersion")
        let future = AppSettings(defaults: defaults)
        future.clipboardRetentionDays = 1
        XCTAssertEqual(future.clipboardRetentionDays, 30)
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

    func testExactHostPolicyRejectsBroadRules() throws {
        XCTAssertEqual(try ExactHostPolicy([" EXAMPLE.COM ", "example.com", "::1"]).hosts, ["::1", "example.com"])
        for value in ["*", "https://example.com", "example.com:443/path", "host name", "", "example.com:443", ":", "a..b", "-bad.com"] {
            XCTAssertThrowsError(try ExactHostPolicy([value]))
        }
        XCTAssertThrowsError(try ExactHostPolicy(Array(repeating: "host", count: 257)))
        XCTAssertEqual(try ExactHostPolicy([]).hosts, [])
        XCTAssertEqual(try ExactHostPolicy(["0:0:0:0:0:0:0:1", "EXAMPLE.COM."]).hosts, ["::1", "example.com"])
    }
    func testFilterSaveReadbackAndRollback() {
        var stored = 1
        var saved: [Int] = []
        let transaction = FilterConfigurationTransaction<Int>(read: { $0(.success(stored)) }, save: { value, done in stored = value; saved.append(value); done(nil) })
        var result: Result<Int, Error>?
        transaction.apply(change: { $0 + 1 }) { result = $0 }
        XCTAssertEqual(try? result?.get(), 2)
        XCTAssertEqual(saved, [2])
    }
    func testFilterReadbackMismatchRestoresOriginal() {
        var stored = 1; var saves = 0
        let transaction = FilterConfigurationTransaction<Int>(read: { $0(.success(stored)) }, save: { value, done in saves += 1; stored = saves == 1 ? 99 : value; done(nil) })
        var message = ""
        transaction.apply(change: { $0 + 1 }) { if case .failure(let error) = $0 { message = error.localizedDescription } }
        XCTAssertEqual(stored, 1); XCTAssertEqual(saves, 2)
        XCTAssertTrue(message.contains("已恢复原配置"))
    }
    func testFilterRollbackFailureIsVisible() {
        var saves = 0; var message = ""; var stored = 1
        let transaction = FilterConfigurationTransaction<Int>(read: { $0(.success(stored)) }, save: { value, done in saves += 1; if saves == 1 { stored = value }; done(ExactHostPolicy.Failure("注入保存失败")) })
        transaction.apply(change: { $0 + 1 }) { if case .failure(let error) = $0 { message = error.localizedDescription } }
        XCTAssertEqual(saves, 2); XCTAssertTrue(message.contains("回滚失败"))
    }
    func testRejectedFilterChangeDoesNotSave() {
        var saves = 0
        let transaction = FilterConfigurationTransaction<Int>(read: { $0(.success(1)) }, save: { _, done in saves += 1; done(nil) })
        transaction.apply(change: { _ in throw ExactHostPolicy.Failure("外部配置") }) { _ in }
        XCTAssertEqual(saves, 0)
    }
    func testFailedInitialFilterReadDoesNotSave() {
        var saves = 0
        let transaction = FilterConfigurationTransaction<Int>(read: { $0(.failure(ExactHostPolicy.Failure("读取失败"))) }, save: { _, done in saves += 1; done(nil) })
        transaction.apply(change: { $0 + 1 }) { _ in }
        XCTAssertEqual(saves, 0)
    }

    func testIndexDoesNotKeepFileReplacedWithExternalSymlink() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("watched")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let file = root.appendingPathComponent("file.txt"), outside = base.appendingPathComponent("outside.txt")
        try Data([1]).write(to: file); try Data([2]).write(to: outside)
        let index = DirectoryIndex(directory: base.appendingPathComponent("index"))
        XCTAssertEqual(index.update(root: root, events: nil, threshold: 0).scannedFiles, 1)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        let result = index.update(root: root, events: [DirectoryActivityEvent(id: 20, date: .now, path: file.path, kind: "修改", needsRescan: false)], threshold: 0)
        XCTAssertNil(result.error); XCTAssertEqual(result.scannedFiles, 0)
        XCTAssertEqual(index.resumeCursor(root: root), 20)
    }

    func testModuleVisibilityOrderAndFontMigration() {
        let suite = "ailock.core-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(1, forKey: "ailock.settings.schemaVersion")
        defaults.set("应用日志,文件活动,应用日志", forKey: "overview.visibleModules")
        defaults.set("文件活动,网络活动", forKey: "overview.moduleOrder")
        defaults.set(13.0, forKey: "overview.fontSize")
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.visibleModuleIDs, ["logs", "files"])
        XCTAssertEqual(settings.orderedModuleIDs, ["files", "network"])
        XCTAssertEqual(settings.fontScale, 1)
        settings.visibleModuleIDs = []
        XCTAssertEqual(AppSettings(defaults: defaults).visibleModuleIDs, [])
        XCTAssertEqual(defaults.string(forKey: "overview.visibleModules.v1"), "__none__")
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
        XCTAssertEqual(settings.mode, .off)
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

    func testRejectedFilterSaveDoesNotRewriteUnchangedOriginal() {
        var saves = 0; var message = ""
        let transaction = FilterConfigurationTransaction<Int>(read: { $0(.success(1)) }, save: { _, done in saves += 1; done(ExactHostPolicy.Failure("拒绝授权")) })
        transaction.apply(change: { $0 + 1 }) { if case .failure(let error) = $0 { message = error.localizedDescription } }
        XCTAssertEqual(saves, 1); XCTAssertTrue(message.contains("原配置未改变"))
    }
    func testRollbackDoesNotOverwriteForeignConfiguration() {
        var stored = 1; var saves = 0; var message = ""
        let transaction = FilterConfigurationTransaction<Int>(read: { $0(.success(stored)) }, save: { _, done in stored = 99; saves += 1; done(nil) }, canRestore: { $0 != 99 })
        transaction.apply(change: { $0 + 1 }) { if case .failure(let error) = $0 { message = error.localizedDescription } }
        XCTAssertEqual(saves, 1); XCTAssertEqual(stored, 99); XCTAssertTrue(message.contains("其他来源改变"))
    }
}
