import AppKit
import SwiftUI

// ============================================================================
//  模块宿主
//  把 Lumen 界面接进现有窗口体系：保留「每个模块一个窗口、切换时挂起采样」
//  的既有生命周期，只替换窗口内部的内容层。
// ============================================================================

/// 采样挂起/恢复广播。
/// 页面窗口只是被 orderOut 隐藏而不是销毁，SwiftUI 的 onDisappear 不会触发，
/// 因此需要显式通知各页面模型停止后台采样。
extension Notification.Name {
    static let lumenModuleDidSuspend = Notification.Name("lumen.module.suspend")
    static let lumenModuleDidResume = Notification.Name("lumen.module.resume")
}

/// 页面模型订阅采样开关的工具。
struct ModuleActivityObserver: ViewModifier {
    let module: DashboardWindow.Module
    let onResume: () -> Void
    let onSuspend: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .lumenModuleDidSuspend)) { note in
                guard (note.object as? String) == module.rawValue else { return }
                onSuspend()
            }
            .onReceive(NotificationCenter.default.publisher(for: .lumenModuleDidResume)) { note in
                guard (note.object as? String) == module.rawValue else { return }
                onResume()
            }
    }
}

extension View {
    func moduleActivity(module: DashboardWindow.Module,
                        onResume: @escaping () -> Void,
                        onSuspend: @escaping () -> Void) -> some View {
        modifier(ModuleActivityObserver(module: module, onResume: onResume, onSuspend: onSuspend))
    }
}

// ============================================================================
// MARK: - 模块内容路由
// ============================================================================

/// 按模块返回对应的 Lumen 页面。
struct LumenModuleContent: View {
    @ObservedObject private var language = LumenLanguageState.shared
    let module: DashboardWindow.Module
    let clipboardHistory: ClipboardHistory
    /// 侧栏切换时回调，由 DashboardWindow 决定开窗还是复用。
    let onSelect: (DashboardWindow.Module) -> Void

    init(module: DashboardWindow.Module,
         clipboardHistory: ClipboardHistory = .shared,
         onSelect: @escaping (DashboardWindow.Module) -> Void) {
        self.module = module
        self.clipboardHistory = clipboardHistory
        self.onSelect = onSelect
    }

    var body: some View {
        let _ = language.revision
        LumenShell(selection: Binding(get: { module }, set: { onSelect($0) })) { current in
            page(for: current)
        }
    }

    @ViewBuilder
    private func page(for module: DashboardWindow.Module) -> some View {
        switch module {
        case .processes:
            LumenProcessesView()
        case .network:
            LumenNetworkView()
        case .files:
            LumenFileActivityView()
        case .clipboard:
            LumenClipboardView(history: clipboardHistory)
        case .cacheCleaner:
            LegacyMacHealthPage()
        case .uninstaller:
            LumenUninstallerView()
        case .logs:
            LumenLogsView()
        case .screenRecorder:
            LumenScreenRecorderView()
        case .displayBrightness:
            LumenDisplayBrightnessView()
        case .dockLock:
            LumenDockLockView()
        case .menuBarOrganizer:
            LumenMenuBarOrganizerView()
        case .preferences:
            LumenPreferencesView()
        case .settings:
            // 「监控预警」模块：独立的阈值与提醒页。
            ModulePage(module: .settings,
                       subtitle: "调整资源预警阈值与提醒行为。",
                       content: { LumenAlertsThresholdsView() })
        case .search, .launcher:
            LumenLauncherPage()
        case .networkDiagnostics:
            // 网络诊断保留自有控制台界面（诊断仪表与区域延迟地图），
            // 由 NetworkDiagnosticsHost 构建并向外层回报采样模型。
            NetworkDiagnosticsHost()
        }
    }
}

/// 承载网络诊断控制台，并把模型交回给 DashboardWindow 管理采样生命周期。
struct NetworkDiagnosticsHost: View {
    @StateObject private var model = NetworkDiagnosticsModel()

    var body: some View {
        NetworkDiagnosticsView(model: model)
            .onAppear { DashboardWindow.registerDiagnosticsModel(model) }
            .onDisappear { model.cancel() }
            .moduleActivity(module: .networkDiagnostics,
                            onResume: { /* diagnostic runs are user-triggered */ },
                            onSuspend: { model.cancel() })
    }
}

// ============================================================================
// MARK: - 窗口尺寸
// ============================================================================

enum LumenWindowMetrics {
    static func size(for module: DashboardWindow.Module) -> NSSize {
        NSSize(width: 1120, height: 740)
    }

    static func minimumSize(for module: DashboardWindow.Module) -> NSSize {
        NSSize(width: 960, height: 620)
    }
}

// ============================================================================
// MARK: - 快捷搜索页（窗口形态）
// ============================================================================

@MainActor
final class LauncherPageModel: ObservableObject {
    @Published var query = ""
    @Published var results: [SearchResult] = []
    @Published var needsDiskAccess = false

    private let engine = QuickSearch.shared

    func update(_ value: String) {
        query = value
        engine.search(value) { [weak self] results in
            self?.results = results
            self?.needsDiskAccess = QuickSearch.shared.requiresFullDiskAccess
        }
    }

    func open(_ result: SearchResult) {
        engine.open(result)
    }

    func openDiskAccessSettings() {
        SearchDiskAccess.openSettings()
    }
}

struct LumenLauncherPage: View {
    @ObservedObject private var localizationState = LumenLanguageState.shared
    @StateObject private var model = LauncherPageModel()

    var body: some View {
        let _ = localizationState.revision
        ModulePage(
            module: .search,
            subtitle: "搜索本机应用、文件与文件夹。输入路径可直接定位。",
            trailing: {
                Button(L10n.text("磁盘访问设置")) { model.openDiskAccessSettings() }
                    .lumenButton(.secondary, icon: "externaldrive")
            },
            content: {
                VStack(alignment: .leading, spacing: 0) {
                    ModuleToolbar {
                        SearchBox(placeholder: "搜索应用、文件或文件夹", text: Binding(
                            get: { model.query },
                            set: { model.update($0) }
                        ), width: 420)
                        Spacer(minLength: 0)
                    }

                    if model.needsDiskAccess {
                        NoticeBar(level: .caution,
                                  text: "文件访问被系统拦截，搜索范围受限。授权完全磁盘访问后可以搜索更多位置。")
                            .padding(.horizontal, Lumen.Metrics.pageInset)
                            .padding(.bottom, Lumen.Metrics.s3)
                    }

                    if model.results.isEmpty {
                        EmptyState(symbol: model.query.isEmpty ? "magnifyingglass" : "questionmark.folder",
                                   title: model.query.isEmpty ? "输入关键词开始搜索" : "没有匹配结果",
                                   detail: model.query.isEmpty
                                       ? "支持应用名称、文件名，以及以 / 或 ~ 开头的完整路径。"
                                       : "换个关键词，或尝试输入完整路径。")
                            .frame(maxHeight: .infinity)
                    } else {
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVStack(spacing: 0) {
                                ForEach(model.results) { result in
                                    ResultRow(result: result) { model.open(result) }
                                }
                            }
                        }
                        .scrollContentBackground(.hidden)
                    }
                }
            }
        )
    }
}

private struct ResultRow: View {
    let result: SearchResult
    let onOpen: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: Lumen.Metrics.s3) {
            Image(nsImage: result.icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.text(result.title))
                    .font(Lumen.Typo.dense())
                    .foregroundStyle(Lumen.Palette.text)
                    .lineLimit(1)
                MonoText(text: result.path, size: 9.5, color: Lumen.Palette.textGhost)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: Lumen.Metrics.s2)
            Pill(result.typeLabel, tone: .neutral)
        }
        .padding(.horizontal, Lumen.Metrics.pageInset)
        .frame(height: 42)
        .background(hovering ? Lumen.Palette.rowHover : .clear)
        .hairlineBottom()
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { onOpen() }
        .contextMenu {
            Button(L10n.text("打开")) { onOpen() }
            Button(L10n.text("在 Finder 中显示")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: result.path)])
            }
        }
    }
}
