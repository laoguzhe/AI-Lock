import AppKit
import SwiftUI

// ============================================================================
//  程序坞锁定 / 菜单栏收纳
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
    @State private var coveredDisplays = DashboardWindow.coveredDisplays
    @State private var accessibilityTrusted = AXIsProcessTrusted()

    var body: some View {
        let _ = localizationState.revision
        ModulePage(
            module: .dockLock,
            subtitle: enabled ? "正在把程序坞锁定到目标显示器。" : "程序坞锁定已关闭。",
            trailing: {
                Button(L10n.text(enabled ? "关闭锁定" : "开启锁定")) {
                    enabled = DashboardWindow.toggleDockLock()
                    screens = DashboardWindow.dockLockScreens
                }
                .lumenButton(enabled ? .secondary : .primary, icon: enabled ? "stop.fill" : "play.fill")
            },
            footer: {
                PageFooter(
                    leading: enabled ? "锁定已开启" : "锁定已关闭",
                    tone: enabled ? .active : .neutral,
                    trailing: [accessibilityTrusted ? "辅助功能已授权" : "需要辅助功能权限",
                               "边缘余量 \(Int(edgeMargin)) pt"]
                )
            },
            content: {
                ModuleForm(maxWidth: 640) {
                    VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
                        if !accessibilityTrusted {
                            NoticeBar(level: .caution,
                                      text: "程序坞锁定需要辅助功能权限。系统设置中授权后需要重新开启锁定。",
                                      symbol: "lock.shield")
                        }

                        LumenPanel("目标显示器", code: "TARGET") {
                            VStack(spacing: 0) {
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

                        LumenPanel("隐私遮罩", code: "DISPLAY PRIVACY") {
                            VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
                                Text(L10n.text("点选显示器预览即可切换黑色遮罩。至少保留一块屏幕可见；遮罩不阻止系统或其他应用读取屏幕内容。"))
                                    .font(Lumen.Typo.caption())
                                    .foregroundStyle(Lumen.Palette.textFaint)
                                    .fixedSize(horizontal: false, vertical: true)

                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: Lumen.Metrics.s2)], spacing: Lumen.Metrics.s2) {
                                    ForEach(screens, id: \.id) { screen in
                                        DisplayPrivacyTile(
                                            screen: screen,
                                            covered: coveredDisplays.contains(screen.id),
                                            onTap: {
                                                DashboardWindow.toggleDisplayPrivacy(screen.id)
                                                coveredDisplays = DashboardWindow.coveredDisplays
                                            }
                                        )
                                    }
                                }

                                if screens.count <= 1 {
                                    NoticeBar(level: .info, text: "连接第二块显示器后，可在另一块屏幕保持工作内容可见。")
                                }

                                HStack {
                                    Button(L10n.text("解除全部遮罩")) {
                                        DashboardWindow.clearDisplayPrivacy()
                                        coveredDisplays = DashboardWindow.coveredDisplays
                                    }
                                    .lumenButton(.secondary, icon: "eye")
                                    .disabled(coveredDisplays.isEmpty)
                                    Spacer()
                                    Text(L10n.format("已遮罩 %{0} / %{1} 块", arguments: [String(coveredDisplays.count), String(screens.count)]))
                                        .font(Lumen.Typo.caption())
                                        .foregroundStyle(Lumen.Palette.textFaint)
                                }
                            }
                        }

                        Button(L10n.text("打开辅助功能设置")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .lumenButton(.secondary, icon: "gearshape")
                    }
                }
            }
        )
        .onAppear {
            accessibilityTrusted = AXIsProcessTrusted()
            screens = DashboardWindow.dockLockScreens
            coveredDisplays = DashboardWindow.coveredDisplays
        }
        .moduleActivity(module: .dockLock,
                        onResume: {
                            accessibilityTrusted = AXIsProcessTrusted()
                            screens = DashboardWindow.dockLockScreens
                            coveredDisplays = DashboardWindow.coveredDisplays
                        },
                        onSuspend: {})
        .onReceive(NotificationCenter.default.publisher(for: .displayPrivacyChanged)) { _ in
            coveredDisplays = DashboardWindow.coveredDisplays
            screens = DashboardWindow.dockLockScreens
        }
    }
}

private struct DisplayPrivacyTile: View {
    let screen: DockLock.ScreenChoice
    let covered: Bool
    let onTap: () -> Void

    private var wallpaper: NSImage? {
        guard let target = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == screen.id
        }), let url = NSWorkspace.shared.desktopImageURL(for: target) else { return nil }
        return NSImage(contentsOf: url)
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    if let wallpaper {
                        Image(nsImage: wallpaper)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Lumen.Palette.sunken
                    }
                    if covered {
                        Color.black
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    VStack {
                        HStack {
                            Text(screen.isBuiltin ? L10n.text("内置屏幕") : L10n.text("外接屏幕"))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.45), in: Capsule())
                            Spacer()
                        }
                        Spacer()
                        HStack {
                            Text(screen.size)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.white)
                            Spacer()
                        }
                    }
                    .padding(7)
                }
                .frame(height: 84)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                HStack(spacing: 5) {
                    StatusDot(tone: covered ? .danger : .active, size: 5)
                    Text(L10n.text(screen.name))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Lumen.Palette.text)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(L10n.text(covered ? "已遮罩" : "可见"))
                        .font(.system(size: 9.5))
                        .foregroundStyle(covered ? Lumen.Palette.dangerInk : Lumen.Palette.textFaint)
                }
            }
            .padding(7)
            .background(Lumen.Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(covered ? Lumen.Palette.danger.opacity(0.35) : Lumen.Palette.hairline, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(L10n.text(covered ? "点击解除显示器遮罩" : "点击测试显示器遮罩"))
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
        ModulePage(
            module: .menuBarOrganizer,
            subtitle: organizer.enabled ? "不常用的菜单栏图标已折叠到箭头左侧。" : "菜单栏收纳已关闭。",
            trailing: {
                Button(L10n.text(organizer.enabled ? "关闭收纳" : "开启收纳")) {
                    organizer.toggleEnabled()
                }
                .lumenButton(organizer.enabled ? .secondary : .primary, icon: organizer.enabled ? "stop.fill" : "play.fill")
            },
            footer: {
                PageFooter(
                    leading: organizer.enabled ? "收纳已开启" : "收纳已关闭",
                    tone: organizer.enabled ? .active : .neutral,
                    trailing: ["展开后 15 秒自动收起"]
                )
            },
            content: {
                ModuleForm(maxWidth: 640) {
                    VStack(alignment: .leading, spacing: Lumen.Metrics.s3) {
                        LumenPanel("收纳行为", code: "ORGANIZER") {
                    VStack(spacing: 0) {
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
        )
    }
}
