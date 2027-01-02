import Foundation
import Security

@objc(AILockAuditIPC) protocol AILockAuditIPC {
    func configure(root: String?, reply: @escaping (Bool, String) -> Void)
    /// JSON-encoded AuditProtectionPolicy; mode "off" removes this session's policy.
    func configureProtection(_ policy: Data, reply: @escaping (Bool, String) -> Void)
    func fetch(after cursor: String, reply: @escaping (Data?, String?) -> Void)
    /// Process telemetry without file auditing: keeps the process tree alive (EXEC/FORK/EXIT and system
    /// events only) so `processSnapshot` can describe every process with identity and AI attribution.
    func configureTelemetry(_ enabled: Bool, reply: @escaping (Bool, String) -> Void)
    /// JSON `AuditProcessSnapshot`; requires telemetry or an active audit root on this connection.
    func processSnapshot(reply: @escaping (Data?, String?) -> Void)
    /// JSON `AuditConnectionSnapshot`: every TCP/UDP socket of every process, read as root. Same gate as processSnapshot.
    func connectionSnapshot(reply: @escaping (Data?, String?) -> Void)
    /// Only requested after the signed extension advertises support in its connection snapshot.
    @objc optional func uploadEvidence(_ pid: Int32, start: Int64, before: Double, reply: @escaping (Data?) -> Void)
    /// Answers an "ask" prompt announced by an `auth-prompt` event. `remember` applies the answer to later requests
    /// from the same AI process for the same rule until that process exits or the policy changes.
    func answerPrompt(_ id: String, allow: Bool, remember: Bool, reply: @escaping (Bool, String) -> Void)
}

enum AuditIPCIdentity {
    static let bundleID = "com.laogu.ailock.auditprototype"
    static func team() -> String? {
        var dynamic: SecCode?; var code: SecStaticCode?; var info: CFDictionary?
        guard SecCodeCopySelf([], &dynamic) == errSecSuccess, let dynamic,
              SecCodeCopyStaticCode(dynamic, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.count == 10, team.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789").contains($0) }) else { return nil }
        return team
    }
    static func requirement(bundleID: String, team: String) -> String {
        "identifier \"\(bundleID)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }
}
