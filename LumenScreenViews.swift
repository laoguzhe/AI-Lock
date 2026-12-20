import AppKit
import SwiftUI

// ============================================================================
//  快捷工具：程序坞锁定 / 菜单栏收纳（设置页分节内容）
//  Dock 边缘参数、收纳开关的存取方式保持不变。
// ============================================================================

// ============================================================================
// MARK: - 程序坞锁定
// ============================================================================

struct LumenDockLockView: View {
    @ObservedObject private var localizationState = LumenLanguageState.shared
    @State private var enabled = DashboardWindow.dockLockEnabled
    @State private var target = DashboardWindow.dockLockTargetSetting
    @State private var edgeMargin = AppSettings.shared.edgeMargin
    @State private var autoSnap = AppSettings.shared.autoSnap
    @State private var screens: [DockLock.ScreenChoice] = DashboardWindow.dockLockScreens
    @State private var accessibilityTrusted = AXIsProcessTrusted()

    var body: some View {
        let _ = localizationState.revision
        VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
            if !accessibilityTrusted {
                NoticeBar(level: .caution,
                          text: "程序坞锁定需要辅助功能权限。系统设置中授权后需要重新开启锁定。",
                          symbol: "lock.shield")
                Button(L10n.text("打开辅助功能设置")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .lumenButton(.secondary, icon: "gearshape")
            }

            LumenPanel("目标显示器", code: "TARGET") {
                VStack(spacing: 0) {
                    SettingRow("程序坞锁定", detail: enabled ? "正在把程序坞锁定到目标显示器。" : "程序坞锁定已关闭。") {
                        LumenToggle(isOn: Binding(
                            get: { enabled },
                            set: { _ in
                                enabled = DashboardWindow.toggleDockLock()
                                screens = DashboardWindow.dockLockScreens
                            }
                        ))
                    }
                    SettingRow("锁定到", detail: "真实鼠标移动会取消正在进行的回弹") {
                        Picker("", selection: Binding(
                            get: { target },
                            set: { value in
                                target = value
                                DashboardWindow.setDockLockTarget(value)
                            }
                        )) {
                            Text(L10n.text("自动（主屏优先）")).tag("builtin")
                            ForEach(screens, id: \.id) { screen in
                                Text(L10n.text(screen.name)).tag(String(screen.id))
                            }
                        }
                        .labelsHidden()
                        .frame(width: 220)
                    }
                }
            }

            LumenPanel("行为", code: "BEHAVIOR") {
                VStack(spacing: 0) {
                    SettingRow("边缘余量", detail: "指针需要越过的边缘距离，数值越大越不易误触") {
                        HStack(spacing: Lumen.Metrics.s2) {
                            Slider(value: $edgeMargin, in: 1...100) { editing in
                                if !editing { AppSettings.shared.edgeMargin = edgeMargin }
                            }
                            .frame(width: 150)
                            .tint(Lumen.Palette.active)
                            MonoText(text: "\(Int(edgeMargin))", size: 12)
                                .frame(width: 30, alignment: .trailing)
                        }
                    }
                    SettingRow("空闲时拉回程序坞", detail: "空闲后把指针带回目标屏幕") {
                        LumenToggle(isOn: Binding(
                            get: { autoSnap },
                            set: { value in
                                autoSnap = value
                                AppSettings.shared.autoSnap = value
                            }
                        ))
                    }
                }
            }
        }
        .onAppear(perform: refresh)
        // 用户去系统设置授权后切回来，权限提示要跟着消失。
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            screens = DashboardWindow.dockLockScreens
        }
    }

    private func refresh() {
        accessibilityTrusted = AXIsProcessTrusted()
        enabled = DashboardWindow.dockLockEnabled
        screens = DashboardWindow.dockLockScreens
    }
}

// ============================================================================
// MARK: - 菜单栏收纳
// ============================================================================

struct LumenMenuBarOrganizerView: View {
    @ObservedObject private var localizationState = LumenLanguageState.shared
    @ObservedObject private var organizer = MenuBarOrganizer.shared
    @AppStorage(MenuBarOrganizer.autoHideKey) private var autoHide = true

    var body: some View {
        let _ = localizationState.revision
        VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
            LumenPanel("收纳行为", code: "ORGANIZER") {
                VStack(spacing: 0) {
                    SettingRow("菜单栏收纳", detail: organizer.enabled ? "不常用的菜单栏图标已折叠到箭头左侧。" : "菜单栏收纳已关闭。") {
                        LumenToggle(isOn: Binding(
                            get: { organizer.enabled },
                            set: { _ in organizer.toggleEnabled() }
                        ))
                    }
                    SettingRow("展开后自动收起", detail: "定时收起已展开的菜单栏图标") {
                        LumenToggle(isOn: Binding(
                            get: { autoHide },
                            set: { value in
                                autoHide = value
                                NotificationCenter.default.post(name: MenuBarOrganizer.settingsChanged, object: nil)
                            }
                        ))
                    }
                    SettingRow("立即展开并排列", detail: "临时展开全部图标，方便拖动排序") {
                        Button(L10n.text("展开")) { organizer.expandForArrangement() }
                            .lumenButton(.secondary, compact: true)
                            .disabled(!organizer.enabled)
                    }
                }
            }

            if let message = organizer.message {
                NoticeBar(level: .info, text: message)
            }

            NoticeBar(level: .info,
                      text: "收纳通过移动一个不可见的占位项实现。系统更新可能影响图标位置，重新开启收纳即可恢复。")
        }
    }
}
