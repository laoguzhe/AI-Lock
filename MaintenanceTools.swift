import AppKit
import Foundation

struct InstalledApplication: Identifiable {
    let url: URL
    let name: String
    let bundleID: String
    let size: Int64
    var sizeIsCalculated: Bool = true
    var id: String { url.path }
}

enum ExtensionUninstallCategory: String, CaseIterable, Identifiable {
    case installers
    case browserExtensions
    case screenSavers
    case preferencePanes
    case internetPlugins
    case widgets

    var id: String { rawValue }
    var title: String {
        switch self {
        case .installers: "安装文件"
        case .browserExtensions: "网页浏览器扩展"
        case .screenSavers: "屏幕保护程序"
        case .preferencePanes: "设置面板"
        case .internetPlugins: "Internet 插件"
        case .widgets: "小组件"
        }
    }
    var symbol: String {
        switch self {
        case .installers: "shippingbox.fill"
        case .browserExtensions: "puzzlepiece.extension.fill"
        case .screenSavers: "display"
        case .preferencePanes: "gearshape.fill"
        case .internetPlugins: "globe"
        case .widgets: "square.grid.2x2.fill"
        }
    }
}

struct UninstallableExtension: Identifiable {
    let url: URL
    let name: String
    let category: ExtensionUninstallCategory
    let size: Int64
    var id: String { url.standardizedFileURL.path }
}

enum ExtensionUninstaller {
    private static let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)

    static func scan() -> [UninstallableExtension] {
        ExtensionUninstallCategory.allCases.flatMap(scan(category:))
    }

    static func scan(category: ExtensionUninstallCategory) -> [UninstallableExtension] {
        switch category {
        case .installers:
            let roots = ["Downloads", "Desktop"].map { home.appendingPathComponent($0, isDirectory: true) }
            return directChildren(in: roots, category: category) {
                ["pkg", "mpkg", "dmg", "xip"].contains($0.pathExtension.lowercased())
            }
        case .browserExtensions:
            return scanBrowserExtensions()
        case .screenSavers:
            return directChildren(in: [home.appendingPathComponent("Library/Screen Savers", isDirectory: true)], category: category)
        case .preferencePanes:
            return directChildren(in: [home.appendingPathComponent("Library/PreferencePanes", isDirectory: true)], category: category)
        case .internetPlugins:
            return directChildren(in: [home.appendingPathComponent("Library/Internet Plug-Ins", isDirectory: true)], category: category)
        case .widgets:
            return directChildren(in: [home.appendingPathComponent("Library/Widgets", isDirectory: true)], category: category)
        }
    }

    static func prepareUninstall(_ items: [UninstallableExtension]) -> FileOperationPlan {
        let groups = Dictionary(grouping: items, by: \.category)
        var plans: [FileOperationPlan] = []
        for (category, group) in groups {
            plans.append(FileOperationPlan.prepare(urls: group.map(\.url), roots: roots(for: category)))
        }
        return FileOperationPlan(items: plans.flatMap(\.items), rejected: plans.flatMap(\.rejected))
    }

    private static func roots(for category: ExtensionUninstallCategory) -> [URL] {
        switch category {
        case .installers:
            return ["Downloads", "Desktop"].map { home.appendingPathComponent($0, isDirectory: true) }
        case .browserExtensions:
            return browserExtensionRoots()
        case .screenSavers:
            return [home.appendingPathComponent("Library/Screen Savers", isDirectory: true)]
        case .preferencePanes:
            return [home.appendingPathComponent("Library/PreferencePanes", isDirectory: true)]
        case .internetPlugins:
            return [home.appendingPathComponent("Library/Internet Plug-Ins", isDirectory: true)]
        case .widgets:
            return [home.appendingPathComponent("Library/Widgets", isDirectory: true)]
        }
    }

    private static func directChildren(in roots: [URL], category: ExtensionUninstallCategory,
                                       matching: (URL) -> Bool = { _ in true }) -> [UninstallableExtension] {
        let manager = FileManager.default
        return roots.flatMap { root -> [UninstallableExtension] in
            guard let urls = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
            return urls.filter(matching).compactMap { url in
                guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink != true else { return nil }
                let name = url.deletingPathExtension().lastPathComponent
                return UninstallableExtension(url: url, name: name, category: category,
                                              size: ApplicationUninstaller.diskSize(url))
            }
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func browserExtensionRoots() -> [URL] {
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let browserNames = [
            "Google/Chrome", "BraveSoftware/Brave-Browser", "Microsoft Edge",
            "Chromium", "Vivaldi", "com.operasoftware.Opera", "Arc/User Data"
        ]
        let manager = FileManager.default
        var roots: [URL] = []
        for browserName in browserNames {
            let browserRoot = support.appendingPathComponent(browserName, isDirectory: true)
            guard let profiles = try? manager.contentsOfDirectory(at: browserRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            roots += profiles.map { $0.appendingPathComponent("Extensions", isDirectory: true) }
        }
        roots.append(home.appendingPathComponent("Library/Safari/Extensions", isDirectory: true))
        roots.append(home.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Safari/Extensions", isDirectory: true))
        roots.append(home.appendingPathComponent("Library/Containers/com.apple.Safari/Data/Library/Safari/AppExtensions", isDirectory: true))
        let firefoxProfiles = home.appendingPathComponent("Library/Application Support/Firefox/Profiles", isDirectory: true)
        if let profiles = try? manager.contentsOfDirectory(at: firefoxProfiles, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            roots += profiles.map { $0.appendingPathComponent("extensions", isDirectory: true) }
        }
        return roots.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func scanBrowserExtensions() -> [UninstallableExtension] {
        let manager = FileManager.default
        var result = directChildren(in: browserExtensionRoots(), category: .browserExtensions) {
            ["safariextz", "appex", "xpi"].contains($0.pathExtension.lowercased())
        }
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let chromiumRoots = [
            "Google/Chrome", "BraveSoftware/Brave-Browser", "Microsoft Edge",
            "Chromium", "Vivaldi", "com.operasoftware.Opera", "Arc/User Data"
        ].map { support.appendingPathComponent($0, isDirectory: true) }
        for browserRoot in chromiumRoots where manager.fileExists(atPath: browserRoot.path) {
            guard let profiles = try? manager.contentsOfDirectory(at: browserRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for profile in profiles {
                let extensionRoot = profile.appendingPathComponent("Extensions", isDirectory: true)
                guard let extensionIDs = try? manager.contentsOfDirectory(at: extensionRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
                for extensionID in extensionIDs {
                    guard let versions = try? manager.contentsOfDirectory(at: extensionID, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
                          let version = versions.first(where: { manager.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }) else { continue }
                    let name = manifestName(at: version.appendingPathComponent("manifest.json")) ?? extensionID.lastPathComponent
                    result.append(UninstallableExtension(url: extensionID, name: name, category: .browserExtensions,
                                                         size: ApplicationUninstaller.diskSize(extensionID)))
                }
            }
        }
        let firefoxProfiles = home.appendingPathComponent("Library/Application Support/Firefox/Profiles", isDirectory: true)
        if let profiles = try? manager.contentsOfDirectory(at: firefoxProfiles, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for profile in profiles {
                result += directChildren(in: [profile.appendingPathComponent("extensions", isDirectory: true)], category: .browserExtensions) {
                    var isDirectory = ObjCBool(false)
                    return ["xpi"].contains($0.pathExtension.lowercased())
                        || (manager.fileExists(atPath: $0.path, isDirectory: &isDirectory) && isDirectory.boolValue)
                }
            }
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func manifestName(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = manifest["name"] as? String,
              !name.hasPrefix("__MSG_"), !name.isEmpty else { return nil }
        return name
    }
}

struct UninstallItem: Identifiable {
    let url: URL
    let size: Int64
    var id: String { url.path }
}

enum ApplicationUninstaller {
    static func scan() -> [InstalledApplication] {
        ApplicationCatalog.scan(roots: ApplicationLocations.removableRoots).map {
            InstalledApplication(url: $0.url, name: $0.title, bundleID: $0.bundleID, size: diskSize($0.url))
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Publish names/icons first; expensive bundle size traversal follows separately.
    static func scanIncrementally(onBatch: ([InstalledApplication]) -> Void) {
        var apps: [InstalledApplication] = []
        var batch: [InstalledApplication] = []
        var lastDelivery = Date.distantPast
        func flush() {
            guard !batch.isEmpty else { return }
            onBatch(batch)
            batch.removeAll(keepingCapacity: true)
            lastDelivery = Date()
        }
        ApplicationCatalog.enumerateApplications(roots: ApplicationLocations.removableRoots) { url, name, bundleID in
            let app = InstalledApplication(url: url, name: name, bundleID: bundleID, size: 0, sizeIsCalculated: false)
            apps.append(app); batch.append(app)
            if batch.count >= 12 || Date().timeIntervalSince(lastDelivery) >= 0.1 { flush() }
        }
        flush()
        for app in apps {
            batch.append(InstalledApplication(url: app.url, name: app.name, bundleID: app.bundleID, size: diskSize(app.url)))
            if batch.count >= 12 || Date().timeIntervalSince(lastDelivery) >= 0.1 { flush() }
        }
        flush()
    }

    static func relatedItems(for app: InstalledApplication) -> [UninstallItem] {
        guard app.bundleID.range(of: #"^[A-Za-z0-9][A-Za-z0-9.-]*$"#, options: .regularExpression) != nil, app.bundleID.contains(".") else { return [] }
        let manager = FileManager.default
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let containers = home.appendingPathComponent("Library/Containers", isDirectory: true)
        let groupContainers = home.appendingPathComponent("Library/Group Containers", isDirectory: true)
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true).appendingPathComponent(app.bundleID, isDirectory: true)
        let caches = home.appendingPathComponent("Library/Caches", isDirectory: true).appendingPathComponent(app.bundleID, isDirectory: true)
        let preferences = home.appendingPathComponent("Library/Preferences", isDirectory: true).appendingPathComponent("\(app.bundleID).plist")
        var candidates: [URL] = [support, caches, preferences]
        for root in [containers, groupContainers] {
            if let urls = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                candidates += urls.filter { $0.lastPathComponent == app.bundleID }
            }
        }
        return candidates.compactMap { url in
            guard ApplicationLocations.canonicalURL(url).path.hasPrefix(ApplicationLocations.canonicalURL(home).path + "/Library/"), isInside(url, root: home), manager.fileExists(atPath: url.path), let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink != true else { return nil }
            return UninstallItem(url: url, size: diskSize(url))
        }
    }

    struct UninstallPlan {
        let app: InstalledApplication
        let application: FileOperationPlan
        let related: FileOperationPlan
        func execute() -> [FileActionResult] {
            guard Bundle(url: app.url)?.bundleIdentifier == app.bundleID,
                  !NSWorkspace.shared.runningApplications.contains(where: { $0.bundleURL?.standardizedFileURL == app.url.standardizedFileURL }) else {
                return [FileActionResult(url: app.url, destination: nil, error: "应用身份已改变或应用仍在运行，请退出后重试")]
            }
            let result = application.execute()
            guard result.count == 1, result[0].succeeded else { return result }
            return result + related.execute()
        }
    }

    static func prepareUninstall(_ app: InstalledApplication, relatedItems: [UninstallItem]) -> UninstallPlan {
        let roots = ApplicationLocations.removableRoots
        var application = FileOperationPlan.prepare(urls: [app.url], roots: roots)
        if app.url.pathExtension != "app" || app.url.resolvingSymlinksInPath() == Bundle.main.bundleURL.resolvingSymlinksInPath()
            || Bundle(url: app.url)?.bundleIdentifier != app.bundleID {
            application = FileOperationPlan(items: [], rejected: [FileActionResult(url: app.url, destination: nil, error: "拒绝卸载系统、自身或身份不匹配的应用")])
        }
        let allowed = Set(Self.relatedItems(for: app).map { $0.url.standardizedFileURL.path })
        let library = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library", isDirectory: true)
        let accepted = relatedItems.filter { allowed.contains($0.url.standardizedFileURL.path) }
        let plan = FileOperationPlan.prepare(urls: accepted.map(\.url), roots: [library])
        let rejected = relatedItems.filter { !allowed.contains($0.url.standardizedFileURL.path) }
            .map { FileActionResult(url: $0.url, destination: nil, error: "未验证该资源属于此应用") }
        return UninstallPlan(app: app, application: application, related: FileOperationPlan(items: plan.items, rejected: plan.rejected + rejected))
    }

    static func uninstall(_ app: InstalledApplication, relatedItems: [UninstallItem]) -> Bool {
        prepareUninstall(app, relatedItems: relatedItems).execute().allSatisfy(\.succeeded)
    }

    private static func isInside(_ url: URL, root: URL) -> Bool {
        ApplicationLocations.contains(url, in: root)
    }

    static func diskSize(_ url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileAllocatedSizeKey, .totalFileAllocatedSizeKey]
        if let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true {
            return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: []) else { return 0 }
        var total: Int64 = 0
        for case let item as URL in enumerator {
            guard let values = try? item.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true else { continue }
            if values.isRegularFile == true { total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0) }
        }
        return total
    }

    static func formattedSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
