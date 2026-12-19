import Foundation
/// The client reports new events to the app's notification manager, which needs AppKit; this check only needs the seam.
final class NotificationManager {
    static let shared = NotificationManager()
    let auditEnabled = false
    func reportAudit(_ records: [FileAuditRecord]) {}
    func requestAuthorization(completion: @escaping (Int) -> Void) {}
}
struct Fixture: Codable { let events: [FileAuditRecord]; let gaps: [String]; let reviewed: Set<UUID> }
let root = FileManager.default.temporaryDirectory.appendingPathComponent("ailock-audit-test-" + UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }
let url = root.appendingPathComponent("history.json")
func record(_ age: Double) -> FileAuditRecord {
    FileAuditRecord(["eventID": UUID().uuidString, "kind": "open", "path": "/Users/test/.ssh/id_ed25519", "executable": "/Applications/Claude.app/Contents/MacOS/Claude", "receivedAt": Date().addingTimeInterval(-age).timeIntervalSince1970, "pid": 42])!
}
let recent = record(60), old = record(8 * 86400)
try JSONEncoder().encode(Fixture(events: [recent, old], gaps: ["fixture gap"], reviewed: [old.id])).write(to: url)
let client = AuditExtensionClient(historyURL: url)
precondition(client.events.count == 1 && client.events[0].id == recent.id)
precondition(client.reviewed.isEmpty && client.gaps == ["fixture gap"])
client.markReviewed(recent)
func waitFor(_ condition: () -> Bool) {
    // The security timeline batches its writes for 5 s, so the deadline must be longer than that.
    let deadline = Date().addingTimeInterval(10)
    while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    precondition(condition())
}
waitFor { (try? JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url)).reviewed.contains(recent.id)) == true }
let restored = AuditExtensionClient(historyURL: url)
precondition(restored.reviewed.contains(recent.id) && restored.events[0].id == recent.id)
let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber
precondition(permissions.intValue == 0o600)
client.clearHistory()
waitFor { (try? JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url)).events.isEmpty) == true }
precondition(AuditExtensionClient(historyURL: url).events.isEmpty)
try Data("broken".utf8).write(to: url)
precondition(AuditExtensionClient(historyURL: url).historyStatus.contains("加载失败"))
let impossible = root.appendingPathComponent("not-a-directory")
try Data().write(to: impossible)
let failure = AuditExtensionClient(historyURL: impossible.appendingPathComponent("history.json"))
failure.clearHistory()
waitFor { failure.historyStatus.contains("保存失败") }
let suite = "ailock-audit-test-" + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
let policyURL = root.appendingPathComponent("policy-history.json")
let protected = AuditExtensionClient(historyURL: policyURL, defaults: defaults)
precondition(protected.protection == AuditProtectionSettings() && protected.protection.mode == .ask, "New installs ask before protected access")
precondition(protected.protectionStatus == "文件审计未连接；保护未生效")
var settings = protected.protection
settings.mode = .observe; settings.exceptions = ["ssh"]
protected.updateProtection(settings)
precondition(protected.protection.mode == .ask && protected.protectionStatus == "例外程序必须是绝对路径", "Invalid policies must not be saved")
settings.exceptions = ["/usr/bin/ssh"]
protected.updateProtection(settings)
precondition(protected.protectionStatus == "保护策略已保存；开始文件审计后生效")
precondition(AuditExtensionClient(historyURL: policyURL, defaults: defaults).protection.mode == .observe)
print("PASS: retention, review restore, private permissions, clear history, corrupt data, write failure and protection settings")

// Security timeline: merges security records from any session, deduplicates by event ID, persists, trims to 7 days.
let timelineURL = root.appendingPathComponent("security-timeline.json")
let timeline = SecurityTimeline(url: timelineURL)
precondition(timeline.events.isEmpty)
func security(_ kind: String, age: Double, id: UUID = UUID(), detail: String = "sudo guzhe → root") -> FileAuditRecord {
    FileAuditRecord(["eventID": id.uuidString, "kind": kind, "path": "/usr/bin/true", "executable": "/bin/zsh", "receivedAt": Date().addingTimeInterval(-age).timeIntervalSince1970,
                     "pid": 9, "category": "security", "detail": detail])!
}
let shared = UUID()
let login = security("privilege", age: 10, id: shared)
timeline.ingest([login, security("privilege", age: 20, id: shared), security("ssh", age: 8 * 86400),
                 FileAuditRecord(["eventID": UUID().uuidString, "kind": "open", "path": "/tmp/x", "executable": "/bin/cat", "receivedAt": Date().timeIntervalSince1970, "pid": 3])!])
precondition(timeline.events.count == 1 && timeline.events[0].id == shared, "Duplicates, stale events and plain file events are not kept")
precondition(timeline.events[0].isSecurity && timeline.events[0].operation == "提权" && timeline.events[0].detail == "sudo guzhe → root")
waitFor { (try? JSONDecoder().decode([FileAuditRecord].self, from: Data(contentsOf: timelineURL)))?.count == 1 }
let reopened = SecurityTimeline(url: timelineURL)
precondition(reopened.events.first?.id == shared && reopened.events.first?.category == "security")
reopened.ingest([login])
precondition(reopened.events.count == 1, "Reloaded IDs still deduplicate")
timeline.clear()
waitFor { (try? JSONDecoder().decode([FileAuditRecord].self, from: Data(contentsOf: timelineURL)))?.isEmpty == true }
print("PASS: security timeline merge, deduplication, persistence and retention")

// "Always allow" is kept per AI tool and rule, survives a restart and can be withdrawn.
let prompt = AuditPrompt(["kind": "auth-prompt", "promptID": "p1", "respondBy": Date().addingTimeInterval(10).timeIntervalSince1970, "rule": "/Users/test/.ssh",
                          "authEvent": "open", "path": "/Users/test/.ssh/id_rsa", "executable": "/bin/cat", "receivedAt": Date().timeIntervalSince1970, "pid": 7,
                          "attribution": "descendant", "aiRootKey": "1@1", "aiRootExecutable": "/Users/test/.local/share/claude/versions/2.0.1", "lineage": ["2.0.1", "zsh", "cat"]])!
precondition(prompt.application == "Claude Code" && prompt.threat.title == "访问你的 SSH 密钥")
protected.alwaysAllow(prompt)
precondition(protected.alwaysAllowed == [AuditAllowRule(tool: "Claude Code", rule: "/Users/test/.ssh", title: "访问你的 SSH 密钥")])
protected.alwaysAllow(prompt)
precondition(protected.alwaysAllowed.count == 1, "The same rule is stored once")
let restarted = AuditExtensionClient(historyURL: policyURL, defaults: defaults)
precondition(restarted.alwaysAllowed == protected.alwaysAllowed)
restarted.removeAlwaysAllow(restarted.alwaysAllowed[0])
precondition(AuditExtensionClient(historyURL: policyURL, defaults: defaults).alwaysAllowed.isEmpty)
print("PASS: always-allow rules persist per AI tool and rule and can be withdrawn")
