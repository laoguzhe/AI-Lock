import Foundation
import SystemExtensions
import Security
import NetworkExtension
import Combine

final class SystemExtensionController: NSObject, ObservableObject, OSSystemExtensionRequestDelegate {
    static let shared = SystemExtensionController()
    @Published private(set) var status = "尚未查询系统扩展"
    @Published private(set) var busy = false
    private var request: OSSystemExtensionRequest?
    /// Launch-time flow: a properties answer decides whether the embedded audit extension must be activated.
    private var autoAuditCheck = false
    private var autoActivation = false
    static func preflight(bundleID: String) -> String? {
        let audit = bundleID == AuditIPCIdentity.bundleID
        guard Bundle.main.bundleURL.deletingLastPathComponent().path == "/Applications" else {
            return "请先将 AI Lock 移到「应用程序」文件夹，系统只允许从那里安装扩展"
        }
        let directory = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions", isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil),
              let url = urls.first(where: { $0.pathExtension == "systemextension" && Bundle(url: $0)?.bundleIdentifier == bundleID }) else {
            return "此构建未嵌入匹配的系统扩展，请使用已授权的扩展构建"
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess else { return "扩展签名验证失败" }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any], values[kSecCodeInfoTeamIdentifier as String] as? String != nil else { return "扩展需要有效 Team ID 签名和能力授权，不能使用临时签名" }
        guard let extensionTeam = values[kSecCodeInfoTeamIdentifier as String] as? String,
              let extensionEntitlements = values[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              (audit ? extensionEntitlements["com.apple.developer.endpoint-security.client"] as? Bool == true : (extensionEntitlements["com.apple.developer.networking.networkextension"] as? [String])?.contains("content-filter-provider-systemextension") == true) else { return "扩展签名缺少所需能力" }
        var host: SecCode?
        var hostInfo: CFDictionary?
        var hostStatic: SecStaticCode?
        guard SecCodeCopySelf([], &host) == errSecSuccess, let host,
              SecCodeCopyStaticCode(host, [], &hostStatic) == errSecSuccess, let hostStatic,
              SecCodeCopySigningInformation(hostStatic, SecCSFlags(rawValue: kSecCSSigningInformation), &hostInfo) == errSecSuccess,
              let hostValues = hostInfo as? [String: Any],
              hostValues[kSecCodeInfoTeamIdentifier as String] as? String == extensionTeam,
              let hostEntitlements = hostValues[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              hostEntitlements["com.apple.developer.system-extension.install"] as? Bool == true,
              (audit || (hostEntitlements["com.apple.developer.networking.networkextension"] as? [String])?.contains("content-filter-provider-systemextension") == true) else { return "主应用签名与扩展不匹配，或缺少安装 / 网络能力" }
        if !audit {
            let group = extensionTeam + ".com.laogu.ailock.filterprototype"
            guard (extensionEntitlements["com.apple.security.application-groups"] as? [String])?.contains(group) == true,
                  (hostEntitlements["com.apple.security.application-groups"] as? [String])?.contains(group) == true,
                  (Bundle(url: url)?.object(forInfoDictionaryKey: "NetworkExtension") as? [String: Any])?["NEMachServiceName"] as? String == group else {
                return "过滤健康服务缺少匹配的应用组或服务名，请重新配置并签名"
            }
        }
        return nil
    }
    func queryAudit() { submit(OSSystemExtensionRequest.propertiesRequest(forExtensionWithIdentifier: AuditIPCIdentity.bundleID, queue: .main)) }
    /// Version of the extension embedded in this app bundle, e.g. ("1.14", "21").
    static func embeddedVersion(bundleID: String) -> (short: String, build: String)? {
        let directory = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions", isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil),
              let bundle = urls.lazy.compactMap(Bundle.init(url:)).first(where: { $0.bundleIdentifier == bundleID }),
              let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return nil }
        return (short, build)
    }
    /// Called at launch: installs the embedded audit extension when it is missing and replaces an older one, so the user
    /// never has to press "install / update". Nothing is submitted when the active extension already matches. A first
    /// install still needs approval in System Settings and Full Disk Access; macOS does not let an app automate either.
    func ensureAuditCurrent() {
        guard !busy, Self.preflight(bundleID: AuditIPCIdentity.bundleID) == nil else { return }
        autoAuditCheck = true
        submit(OSSystemExtensionRequest.propertiesRequest(forExtensionWithIdentifier: AuditIPCIdentity.bundleID, queue: .main), status: nil)
    }
    func activateAudit() {
        if let failure = Self.preflight(bundleID: AuditIPCIdentity.bundleID) { status = failure; return }
        submit(OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: AuditIPCIdentity.bundleID, queue: .main))
    }
    func deactivateAudit() {
        AuditExtensionClient.shared.stop()
        submit(OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: AuditIPCIdentity.bundleID, queue: .main))
    }
    func queryFilter() { submit(OSSystemExtensionRequest.propertiesRequest(forExtensionWithIdentifier: ContentFilterConfiguration.bundleID, queue: .main)) }
    func activateFilter() {
        if let failure = Self.preflight(bundleID: ContentFilterConfiguration.bundleID) { status = failure; return }
        submit(OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: ContentFilterConfiguration.bundleID, queue: .main))
    }
    func deactivateFilter() {
        guard !busy, !ContentFilterConfiguration.shared.busy else { status = "请等待过滤配置操作完成"; return }
        busy = true; status = "正在确认过滤配置已停用…"
        let manager = NEFilterManager.shared()
        manager.loadFromPreferences { [self] error in
            DispatchQueue.main.async {
                self.busy = false
                if let error { self.status = "无法确认过滤器已停用：\(error.localizedDescription)"; return }
                if manager.isEnabled && manager.providerConfiguration?.filterDataProviderBundleIdentifier == ContentFilterConfiguration.bundleID {
                    self.status = "请先停用过滤配置，再移除扩展"; return
                }
                self.submit(OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: ContentFilterConfiguration.bundleID, queue: .main))
            }
        }
    }
    /// `status` nil keeps the current text: the launch-time check must not flash a notice when nothing changes.
    private func submit(_ newRequest: OSSystemExtensionRequest, status newStatus: String? = "等待系统处理…") {
        guard !busy else { return }; busy = true; request = newRequest
        if let newStatus { status = newStatus }
        newRequest.delegate = self; OSSystemExtensionManager.shared.submitRequest(newRequest)
    }
    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        guard self.request === request else { return }
        status = autoActivation ? "审计扩展等待在系统设置中批准" : "等待用户在系统设置批准扩展"
    }
    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        guard existing.bundleIdentifier == ext.bundleIdentifier else { return .cancel }; return .replace
    }
    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard self.request === request else { return }
        busy = false; self.request = nil
        if autoActivation {
            autoActivation = false
            // The audit client reconnects to the replaced extension on its own.
            let version = Self.embeddedVersion(bundleID: AuditIPCIdentity.bundleID).map { "\($0.short) (\($0.build))" } ?? ""
            status = result == .willCompleteAfterReboot ? "审计扩展将在重启后完成更新" : L10n.format("审计扩展已自动更新到 %{0}", arguments: [version])
            return
        }
        status = result == .willCompleteAfterReboot ? "系统将在重启后完成请求" : "系统请求已完成；请查询状态确认扩展是否启用"
    }
    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        guard self.request === request else { return }
        busy = false; self.request = nil
        if autoAuditCheck { autoAuditCheck = false; return }
        if autoActivation {
            autoActivation = false
            status = L10n.format("审计扩展自动安装 / 更新失败：%{0}", arguments: [error.localizedDescription]); return
        }
        status = "系统扩展请求失败：\(error.localizedDescription)"
    }
    func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        guard self.request === request else { return }
        busy = false; self.request = nil
        if autoAuditCheck {
            autoAuditCheck = false
            decideAutoActivation(properties)
            return
        }
        status = properties.isEmpty ? "系统未找到此扩展" : properties.map { "\($0.bundleIdentifier)：" + ($0.isUninstalling ? "正在卸载" : $0.isAwaitingUserApproval ? "等待批准" : $0.isEnabled ? "已启用" : "未启用") }.joined(separator: "\n")
    }
    /// Older versions waiting to uninstall on reboot are listed too; only live entries describe the current state.
    private func decideAutoActivation(_ properties: [OSSystemExtensionProperties]) {
        guard let embedded = Self.embeddedVersion(bundleID: AuditIPCIdentity.bundleID) else { return }
        let live = properties.filter { !$0.isUninstalling }
        let matches: (OSSystemExtensionProperties) -> Bool = { $0.bundleVersion == embedded.build && $0.bundleShortVersion == embedded.short }
        if live.contains(where: { $0.isEnabled && matches($0) }) { return }
        // Re-submitting would only raise another system notice; the earlier request is still pending approval.
        if live.contains(where: { $0.isAwaitingUserApproval && matches($0) }) { status = "审计扩展等待在系统设置中批准"; return }
        autoActivation = true
        submit(OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: AuditIPCIdentity.bundleID, queue: .main),
               status: "正在自动安装 / 更新审计扩展…")
    }
}
