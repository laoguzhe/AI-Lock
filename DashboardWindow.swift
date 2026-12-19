import AppKit
import SwiftUI
import UserNotifications
import Carbon.HIToolbox
import ServiceManagement

private func ailockCommandTapCallback(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent, _ refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        DashboardWindow.reEnableCommandEventTap()
        return Unmanaged.passUnretained(event)
    }
    DashboardWindow.receiveCommandEvent(type: type, event: event)
    return Unmanaged.passUnretained(event)
}

final class DashboardWindow: NSWindowController, NSWindowDelegate {
    static var preferredColorScheme: ColorScheme? {
        switch AppSettings.shared.appearance.rawValue {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    static var preferredAppearance: NSAppearance? {
        switch AppSettings.shared.appearance.rawValue {
        case "light": NSAppearance(named: .aqua)
        case "dark": NSAppearance(named: .darkAqua)
        default: nil
        }
    }

    enum Module: String {
        var displayTitle: String { self == .processes ? "AI 进程" : rawValue }
        case menuBarOrganizer = "菜单栏收纳", files = "AI 活动", processes = "进程管理", network = "网络活动", networkDiagnostics = "网络诊断", preferences = "设置", dockLock = "DockLock", search = "快速文件搜索", launcher = "快捷操作"
    }

    static var dockLockEnabled: Bool { lockController?.enabled ?? (UserDefaults.standard.object(forKey: "dockLock.enabled") as? Bool ?? true) }
    static func toggleDockLock() -> Bool { lockController?.toggleEnabled() ?? false }
    static var dockLockTargetSetting: String { lockController?.targetSetting ?? "builtin" }
    static var dockLockScreens: [DockLock.ScreenChoice] { lockController?.screenChoices ?? [] }
    static func setDockLockTarget(_ value: String) { lockController?.setTarget(value) }
    static func clearDisplayPrivacy() { DisplayPrivacyManager.shared.clearAll() }
    static func toggleDisplayPrivacy(_ id: CGDirectDisplayID) { DisplayPrivacyManager.shared.toggle(id) }
    static var coveredDisplays: Set<CGDirectDisplayID> { DisplayPrivacyManager.shared.coveredIDs }
    private static weak var lockController: DockLock?
    private static var moduleWindows: [Module: DashboardWindow] = [:]
    private static var preferencesWindow: PreferencesWindowController?
    private static var functionalFrame: NSRect?
    static var onWillShowFunctionalWindow: (() -> Void)?

    /// Keep controllers alive so switching surfaces preserves each page's state.
    static func hideFunctionalWindows(except target: NSWindow? = nil) {
        for controller in moduleWindows.values {
            if let window = controller.window, window !== target {
                controller.suspendPageSampling()
                window.orderOut(nil)
            }
        }
        if let window = launcherWindow?.window, window !== target { window.orderOut(nil) }
        if let window = preferencesWindow?.window, window !== target {
            window.orderOut(nil)
        }
    }

    private static func presentFunctionalWindow(_ controller: NSWindowController) {
        if controller is DashboardWindow || controller is PreferencesWindowController {
            let visible = moduleWindows.values.compactMap(\.window).first { $0.isVisible && $0 !== controller.window }
                ?? preferencesWindow?.window.flatMap { $0.isVisible && $0 !== controller.window ? $0 : nil }
            if let visible { functionalFrame = visible.frame }
            if let frame = functionalFrame { controller.window?.setFrame(frame, display: true) }
        }
        controller.window?.appearance = preferredAppearance
        onWillShowFunctionalWindow?()
        hideFunctionalWindows(except: controller.window)
        if controller.window?.isMiniaturized == true {
            controller.window?.deminiaturize(nil)
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        if controller is DashboardWindow || controller is PreferencesWindowController {
            functionalFrame = controller.window?.frame
        }
        (controller as? DashboardWindow)?.resumePageSampling()
        NSApp.activate(ignoringOtherApps: true)
    }
    private var moduleRoot: NSView?
    private var moduleHostingViews: [Module: NSHostingView<LumenModuleContent>] = [:]
    /// Edge constraints per cached page; only the visible page's constraints are active.
    private var moduleConstraints: [Module: [NSLayoutConstraint]] = [:]

    init(module: Module? = nil, window suppliedWindow: NSWindow? = nil, registerServices: Bool = true) {
        let size: NSSize = module.map { LumenWindowMetrics.size(for: $0) } ?? NSSize(width: 1120, height: 700)
        let window = suppliedWindow ?? NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L10n.text(module?.displayTitle ?? "AI Lock")
        window.minSize = module.map { LumenWindowMetrics.minimumSize(for: $0) } ?? NSSize(width: 960, height: 620)
        window.backgroundColor = canvas
        window.appearance = Self.preferredAppearance
        super.init(window: window)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshLanguage), name: L10n.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAppearance),
                                              name: .appearanceModeChanged, object: nil)
        window.delegate = self
        self.module = module
        if let module { buildModuleWindow(module) }
        if registerServices { initializeExtraServices() }
    }

    private var networkDiagnosticsModel: NetworkDiagnosticsModel?
    /// 网络诊断的控制台由 SwiftUI 持有模型，这里留存引用以便挂起窗口时取消任务。
    static func registerDiagnosticsModel(_ model: NetworkDiagnosticsModel) {
        for controller in moduleWindows.values where controller.module == .networkDiagnostics {
            controller.networkDiagnosticsModel = model
        }
    }








    private func suspendPageSampling() {
        networkDiagnosticsModel?.cancel()
        fileSearch.cancel()
        // 页面窗口只是隐藏而非销毁，SwiftUI 的 onDisappear 不会触发，
        // 因此显式通知当前页面的模型停止后台采样。
        if let module {
            NotificationCenter.default.post(name: .lumenModuleDidSuspend, object: module.rawValue)
        }
    }
    private func resumePageSampling() {
        guard let module else { return }
        NotificationCenter.default.post(name: .lumenModuleDidResume, object: module.rawValue)
    }

    func windowDidMove(_ notification: Notification) { rememberFrame() }
    func windowDidResize(_ notification: Notification) { rememberFrame() }
    private func rememberFrame() {
        if let window, window.isVisible { Self.functionalFrame = window.frame }
    }
    func windowWillClose(_ notification: Notification) { rememberFrame(); suspendPageSampling() }
    @objc private func refreshLanguage() {
        guard let window else { return }
        NativeLocalization.refresh(window)
        window.title = L10n.text(module?.displayTitle ?? "AI Lock")
    }

    @objc private func refreshAppearance() {
        window?.appearance = Self.preferredAppearance
        if module == .networkDiagnostics { window?.backgroundColor = DiagnosticConsole.backgroundColor }
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    func windowDidMiniaturize(_ notification: Notification) { suspendPageSampling() }
    func windowDidDeminiaturize(_ notification: Notification) { resumePageSampling() }

    private var module: Module?

    private func buildModuleWindow(_ module: Module) {
        guard let window else { return }
        // 统一由 LumenModuleContent 渲染：左侧导航 + 右侧数据面。
        // 侧栏切换模块时走 open(_:)，保持「一个模块一个窗口、切换时挂起采样」的既有行为。
        let container = NSView(frame: NSRect(origin: .zero, size: window.contentView?.bounds.size ?? window.frame.size))
        container.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = container
        moduleRoot = container
        activeModuleWindow = window
        installModuleContent(module, in: container)
        window.center()
    }

    private func installModuleContent(_ module: Module, in container: NSView) {
        // Pages stay attached and are only hidden or shown. Detaching and re-attaching a hosting view
        // re-renders the whole page from blank on every sidebar click, which reads as the window
        // closing and reopening. Hidden pages are paused through the suspend/resume notifications,
        // and their edge constraints are released so resizing does not lay out pages nobody can see.
        if moduleHostingViews[module] == nil {
            let root = LumenModuleContent(module: module) { [weak self] next in
                guard next != self?.module else { return }
                _ = Self.open(next)
            }
            let hosting = NSHostingView(rootView: root)
            // The shared shell owns window geometry; page ideal sizes must not resize it.
            hosting.sizingOptions = []
            hosting.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(hosting)
            moduleConstraints[module] = [
                hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                hosting.topAnchor.constraint(equalTo: container.topAnchor),
                hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ]
            moduleHostingViews[module] = hosting
        }
        for (key, hosting) in moduleHostingViews where key != module {
            hosting.isHidden = true
            NSLayoutConstraint.deactivate(moduleConstraints[key] ?? [])
        }
        if let hosting = moduleHostingViews[module] {
            hosting.isHidden = false
            NSLayoutConstraint.activate(moduleConstraints[module] ?? [])
        }
    }

    private func switchModule(to next: Module) {
        guard next != module, let window, let moduleRoot else { return }
        suspendPageSampling()
        // Drop focus from the page being hidden so keystrokes don't land in an invisible view.
        window.makeFirstResponder(nil)
        module = next
        window.title = L10n.text(next.displayTitle)
        window.backgroundColor = next == .networkDiagnostics ? DiagnosticConsole.backgroundColor : canvas
        installModuleContent(next, in: moduleRoot)
    }

    static func open(_ module: Module) -> DashboardWindow {
        let controller = moduleWindows.values.first ?? DashboardWindow(module: module)
        if controller.module != module {
            controller.switchModule(to: module)
            moduleWindows = [module: controller]
        } else if moduleWindows[module] == nil {
            moduleWindows[module] = controller
        }
        presentFunctionalWindow(controller)
        return controller
    }

    static func openPreferences(section: String? = nil) {
        if let section { UserDefaults.standard.set(section, forKey: "preferences.selectedSection") }
        let controller = preferencesWindow ?? PreferencesWindowController()
        preferencesWindow = controller
        presentFunctionalWindow(controller)
    }

    static func openCommandPalette() {
        _ = open(.search)
    }

    static func openLauncher() {
        let controller = launcherWindow ?? QuickActionWindowController()
        launcherWindow = controller
        if controller.window?.isVisible == true {
            controller.window?.orderOut(nil)
            return
        }
        controller.prepare()
        presentFunctionalWindow(controller)
        controller.focusSearch()
    }

    static func setDockLockController(_ controller: DockLock) { lockController = controller }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private let fileSearch = QuickSearch.shared
    private weak var activeModuleWindow: NSWindow?
    private static var commandDetector = CommandDoubleTapDetector()
    private static var launcherWindow: QuickActionWindowController?
    private static var commandEventTap: CFMachPort?
    private static var commandEventTapSource: CFRunLoopSource?
    private static var commandLocalMonitor: Any?
    private static var commandRetryTimer: Timer?
    private static let quickActionShortcutEnabledKey = "quickAction.shortcut.customEnabled"
    private static let quickActionShortcutKeyCodeKey = "quickAction.shortcut.keyCode"
    private static let quickActionShortcutModifiersKey = "quickAction.shortcut.modifiers"
    private static let commandInputMonitoringError = "双击 Command 未启用：需要输入监控权限，请在快捷键设置中开启。"

    static var quickActionShortcutTitle: String {
        guard UserDefaults.standard.bool(forKey: quickActionShortcutEnabledKey) else { return "⌘ 两次" }
        let modifiers = UserDefaults.standard.integer(forKey: quickActionShortcutModifiersKey)
        let keyCode = UInt16(clamping: UserDefaults.standard.integer(forKey: quickActionShortcutKeyCodeKey))
        return shortcutModifierTitle(modifiers) + shortcutKeyTitle(keyCode: keyCode, fallback: "?")
    }

    static var hasCustomQuickActionShortcut: Bool {
        UserDefaults.standard.bool(forKey: quickActionShortcutEnabledKey)
    }

    static func saveQuickActionShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        var mask = 0
        if flags.contains(.command) { mask |= 1 }
        if flags.contains(.option) { mask |= 2 }
        if flags.contains(.control) { mask |= 4 }
        if flags.contains(.shift) { mask |= 8 }
        UserDefaults.standard.set(Int(keyCode), forKey: quickActionShortcutKeyCodeKey)
        UserDefaults.standard.set(mask, forKey: quickActionShortcutModifiersKey)
        UserDefaults.standard.set(true, forKey: quickActionShortcutEnabledKey)
        commandDetector.reset()
    }

    static func resetQuickActionShortcut() {
        UserDefaults.standard.removeObject(forKey: quickActionShortcutEnabledKey)
        UserDefaults.standard.removeObject(forKey: quickActionShortcutKeyCodeKey)
        UserDefaults.standard.removeObject(forKey: quickActionShortcutModifiersKey)
        commandDetector.reset()
    }

    private static func shortcutModifierTitle(_ modifiers: Int) -> String {
        var title = ""
        if modifiers & 4 != 0 { title += "⌃" }
        if modifiers & 2 != 0 { title += "⌥" }
        if modifiers & 8 != 0 { title += "⇧" }
        if modifiers & 1 != 0 { title += "⌘" }
        return title
    }

    private static func shortcutKeyTitle(keyCode: UInt16, fallback: String) -> String {
        switch Int(keyCode) {
        case kVK_Space: return "空格"
        case kVK_Return, kVK_ANSI_KeypadEnter: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_Escape: return "Esc"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        default:
            guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                  let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return fallback }
            let layout = unsafeBitCast(raw, to: CFData.self)
            guard let bytes = CFDataGetBytePtr(layout) else { return fallback }
            var deadKeyState: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 8)
            let status = UCKeyTranslate(UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self),
                UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState, characters.count,
                &length, &characters)
            guard status == noErr, length > 0 else { return fallback }
            return String(utf16CodeUnits: characters, count: length).uppercased()
        }
    }

    private static func eventModifierMask(_ flags: CGEventFlags) -> Int {
        var mask = 0
        if flags.contains(.maskCommand) { mask |= 1 }
        if flags.contains(.maskAlternate) { mask |= 2 }
        if flags.contains(.maskControl) { mask |= 4 }
        if flags.contains(.maskShift) { mask |= 8 }
        return mask
    }

    private static func eventModifierMask(_ flags: NSEvent.ModifierFlags) -> Int {
        let flags = flags.intersection(.deviceIndependentFlagsMask)
        var mask = 0
        if flags.contains(.command) { mask |= 1 }
        if flags.contains(.option) { mask |= 2 }
        if flags.contains(.control) { mask |= 4 }
        if flags.contains(.shift) { mask |= 8 }
        return mask
    }

    private static func matchesQuickActionShortcut(keyCode: Int64, modifiers: Int) -> Bool {
        guard hasCustomQuickActionShortcut else { return false }
        return keyCode == Int64(UserDefaults.standard.integer(forKey: quickActionShortcutKeyCodeKey))
            && modifiers == UserDefaults.standard.integer(forKey: quickActionShortcutModifiersKey)
    }

    private static func triggerCustomQuickActionShortcut() {
        commandDetector.reset()
        openLauncher()
    }

    @discardableResult static func refreshGlobalHotkeys() -> [String] {
        hotkeyRegistrationErrors.removeAll()
        installCommandEventTap()
        hotkeyRegistrationErrors.forEach { log($0) }
        return hotkeyRegistrationErrors
    }

    private func initializeExtraServices() {
        _ = Self.refreshGlobalHotkeys()
    }

    private static var hotkeyRegistrationErrors: [String] = []

    private static func installCommandEventTap() {
        // The event tap sees keys for every other app; the local monitor sees keys only while AI Lock is
        // active. The two are split by activation, so each key press reaches the handlers exactly once.
        if commandLocalMonitor == nil {
            commandLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { event in
                guard NSApp.isActive else { return event }
                let isKeyDown = event.type == .keyDown
                let isCommandKey = event.keyCode == UInt16(kVK_Command) || event.keyCode == UInt16(kVK_RightCommand)
                let otherFlags: NSEvent.ModifierFlags = [.shift, .control, .option]
                handleInputEvent(isKeyDown: isKeyDown,
                                 keyCode: Int64(event.keyCode),
                                 modifiers: eventModifierMask(event.modifierFlags),
                                 isRepeat: event.isARepeat,
                                 isCommandKey: isCommandKey,
                                 commandDown: event.modifierFlags.contains(.command),
                                 otherKey: isKeyDown || !isCommandKey || !event.modifierFlags.intersection(otherFlags).isEmpty,
                                 timestamp: event.timestamp,
                                 detectDoubleTap: false)
                return event
            }
        }
        guard commandEventTap == nil else { return }
        guard CGPreflightListenEventAccess() else {
            requestInputMonitoringOnce()
            if !hotkeyRegistrationErrors.contains(commandInputMonitoringError) {
                hotkeyRegistrationErrors.append(commandInputMonitoringError)
                log(commandInputMonitoringError)
            }
            if commandRetryTimer == nil {
                commandRetryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in installCommandEventTap() }
            }
            return
        }
        let mask = (CGEventMask(1) << CGEventType.flagsChanged.rawValue) | (CGEventMask(1) << CGEventType.keyDown.rawValue)
        commandEventTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
            options: .listenOnly, eventsOfInterest: mask, callback: ailockCommandTapCallback, userInfo: nil)
        guard let commandEventTap else {
            if !hotkeyRegistrationErrors.contains(commandInputMonitoringError) {
                hotkeyRegistrationErrors.append(commandInputMonitoringError)
                log(commandInputMonitoringError)
            }
            if commandRetryTimer == nil {
                commandRetryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in installCommandEventTap() }
            }
            return
        }
        hotkeyRegistrationErrors.removeAll { $0.hasPrefix("双击 Command 未启用") }
        commandRetryTimer?.invalidate()
        commandRetryTimer = nil
        commandDetector.reset()
        commandEventTapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, commandEventTap, 0)
        if let commandEventTapSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), commandEventTapSource, .commonModes)
            CGEvent.tapEnable(tap: commandEventTap, enable: true)
            log("Command 全局监听已启动：输入监控=\(CGPreflightListenEventAccess())，辅助功能=\(AXIsProcessTrusted())")
        }
    }

    fileprivate static func reEnableCommandEventTap() {
        commandDetector.reset()
        if let commandEventTap { CGEvent.tapEnable(tap: commandEventTap, enable: true) }
    }

    /// Set once per launch so the Input Monitoring prompt is not requested again on every retry.
    private static var inputMonitoringRequested = false

    /// Asks macOS for Input Monitoring the first time it is missing. The system shows its prompt only
    /// while the decision is undetermined, so an earlier denial never produces repeated prompts.
    private static func requestInputMonitoringOnce() {
        guard !inputMonitoringRequested else { return }
        inputMonitoringRequested = true
        _ = CGRequestListenEventAccess()
    }

    /// Adds AI Lock to the Input Monitoring list and opens that page of System Settings.
    static func requestInputMonitoringAccess() {
        _ = CGRequestListenEventAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    static var hasInputMonitoringAccess: Bool { CGPreflightListenEventAccess() }

    /// True once the global event tap is running, i.e. shortcuts also work while other apps are active.
    static var globalShortcutsActive: Bool { commandEventTap != nil }

    private static func handleInputEvent(isKeyDown: Bool, keyCode: Int64, modifiers: Int, isRepeat: Bool,
                                         isCommandKey: Bool, commandDown: Bool, otherKey: Bool, timestamp: TimeInterval,
                                         detectDoubleTap: Bool = true) {
        if isKeyDown, keyCode == Int64(kVK_Escape) {
            DisplayPrivacyManager.shared.cancelBlackoutTest()
            return
        }
        if isKeyDown, !isRepeat, matchesQuickActionShortcut(keyCode: keyCode, modifiers: modifiers) {
            triggerCustomQuickActionShortcut()
            return
        }
        guard !hasCustomQuickActionShortcut else {
            commandDetector.reset()
            return
        }
        guard detectDoubleTap else { return }
        if isCommandKey, !isKeyDown, CommandLine.arguments.contains("--diagnose-hotkeys") {
            log("Command 手势：\(commandDown ? "按下" : "松开")，附加修饰键=\(otherKey)，事件时间=\(timestamp)")
        }
        handleCommandDoubleTap(commandDown: commandDown, otherKey: otherKey, timestamp: timestamp)
    }

    static func receiveCommandEvent(type: CGEventType, event: CGEvent) {
        guard type == .flagsChanged || type == .keyDown else { return }
        // Read everything from the event now; the tap's event object is only reliable inside the callback.
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let isKeyDown = type == .keyDown
        let isCommandKey = keyCode == Int64(kVK_Command) || keyCode == Int64(kVK_RightCommand)
        let otherFlags: CGEventFlags = [.maskShift, .maskControl, .maskAlternate]
        let otherKey = isKeyDown || !event.flags.intersection(otherFlags).isEmpty || !isCommandKey
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let modifiers = eventModifierMask(event.flags)
        let commandDown = event.flags.contains(.maskCommand)
        let timestamp = Double(event.timestamp) / 1_000_000_000
        DispatchQueue.main.async {
            if NSApp.isActive {
                // Keep double-tap timing on CGEvent timestamps even after the launcher activates AI Lock.
                guard !hasCustomQuickActionShortcut else {
                    commandDetector.reset()
                    return
                }
                handleCommandDoubleTap(commandDown: commandDown, otherKey: otherKey, timestamp: timestamp)
            } else {
                handleInputEvent(isKeyDown: isKeyDown, keyCode: keyCode, modifiers: modifiers, isRepeat: isRepeat,
                                 isCommandKey: isCommandKey, commandDown: commandDown, otherKey: otherKey, timestamp: timestamp)
            }
        }
    }

    fileprivate static func handleCommandDoubleTap(commandDown: Bool, otherKey: Bool, timestamp: TimeInterval) {
        if commandDetector.update(commandDown: commandDown, otherKey: otherKey, timestamp: timestamp) {
            log("Command 双击已识别，打开快捷操作条")
            openLauncher()
        }
    }

    @objc fileprivate func toggleDisplayPrivacy(_ sender: NSButton) {
        DisplayPrivacyManager.shared.toggle(CGDirectDisplayID(sender.tag))
    }








    @objc private func sendTestNotification(_ sender: Any?) {
        NotificationCenter.default.post(name: .resourceAlertPreview, object: nil)
    }







}

struct QuickActionShortcutRecorder: NSViewRepresentable {
    let title: String
    let isCapturing: Bool
    let recordingChanged: (Bool) -> Void
    let onCapture: (UInt16, NSEvent.ModifierFlags) -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> QuickActionShortcutCaptureButton {
        let button = QuickActionShortcutCaptureButton(title: title, target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.font = .systemFont(ofSize: 13, weight: .semibold)
        button.contentTintColor = .controlAccentColor
        button.recordingChanged = recordingChanged
        button.onCapture = onCapture
        button.onCancel = onCancel
        return button
    }

    func updateNSView(_ button: QuickActionShortcutCaptureButton, context: Context) {
        button.title = title
        button.isCapturing = isCapturing
        button.recordingChanged = recordingChanged
        button.onCapture = onCapture
        button.onCancel = onCancel
    }
}

final class QuickActionShortcutCaptureButton: NSButton {
    var isCapturing = false
    var recordingChanged: ((Bool) -> Void)?
    var onCapture: ((UInt16, NSEvent.ModifierFlags) -> Void)?
    var onCancel: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        isCapturing = true
        recordingChanged?(true)
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        guard isCapturing else { return super.keyDown(with: event) }
        if event.keyCode == UInt16(kVK_Escape) {
            isCapturing = false
            onCancel?()
            return
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return }
        isCapturing = false
        onCapture?(event.keyCode, modifiers)
    }
}

private final class PreferencesWindowController: NSWindowController {
    init() {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: LumenWindowMetrics.size(for: .preferences)),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L10n.text("设置")
        window.minSize = LumenWindowMetrics.minimumSize(for: .preferences)
        window.backgroundColor = canvas
        window.appearance = DashboardWindow.preferredAppearance
        window.contentViewController = NSHostingController(rootView: LumenPreferencesView())
        super.init(window: window)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshLanguage), name: L10n.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAppearance),
                                              name: .appearanceModeChanged, object: nil)
        window.center()
    }

    @objc private func refreshLanguage() {
        if let window { NativeLocalization.refresh(window); window.title = L10n.text("设置") }
    }

    @objc private func refreshAppearance() {
        window?.appearance = DashboardWindow.preferredAppearance
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

extension Notification.Name {
    static let appearanceModeChanged = Notification.Name("appearanceModeChanged")
}

struct ScreenTopologyView: View {
    @AppStorage("overview.language") private var localizationEnglish = false
    @AppStorage("overview.followSystemLanguage") private var localizationFollowsSystem = true
    let screens: [DockLock.ScreenChoice]
    @State private var covered: Set<CGDirectDisplayID>
    private let toggle: (CGDirectDisplayID) -> Void
    init(screens: [DockLock.ScreenChoice], covered: Set<CGDirectDisplayID>? = nil, toggle: @escaping (CGDirectDisplayID) -> Void = DashboardWindow.toggleDisplayPrivacy) {
        self.screens = screens; self.toggle = toggle
        _covered = State(initialValue: covered ?? DashboardWindow.coveredDisplays)
    }
    var body: some View {
        let _ = localizationEnglish
        let _ = localizationFollowsSystem
        GeometryReader { proxy in
            let availableWidth = max(proxy.size.width - 32, 1)
            let availableHeight = max(proxy.size.height - 32, 1)
            let minX = screens.map(\.bounds.minX).min() ?? 0
            let minY = screens.map(\.bounds.minY).min() ?? 0
            let maxX = screens.map(\.bounds.maxX).max() ?? 1
            let maxY = screens.map(\.bounds.maxY).max() ?? 1
            let scale = min(availableWidth / max(maxX - minX, 1), availableHeight / max(maxY - minY, 1), 140 / max(screens.map(\.bounds.width).max() ?? 1, 1), 90 / max(screens.map(\.bounds.height).max() ?? 1, 1))
            let diagramWidth = (maxX - minX) * scale
            let diagramHeight = (maxY - minY) * scale
            let originX = (proxy.size.width - diagramWidth) / 2
            let originY = (proxy.size.height - diagramHeight) / 2
            ZStack {
                ForEach(screens, id: \.id) { screen in
                    Button {
                        toggle(screen.id)
                    } label: {
                        ZStack {
                            Image(nsImage: wallpaper(for: screen.id) ?? NSImage(systemSymbolName: "display", accessibilityDescription: nil)!)
                                .resizable().scaledToFit()
                            if covered.contains(screen.id) { Color.black.opacity(0.85) }
                        }
                        .frame(width: max(1, screen.bounds.width * scale - 4), height: max(1, screen.bounds.height * scale - 4))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .delayedHelp(L10n.text(L10n.isEnglish
                        ? "Click to test a display blackout; click the black screen to restore it. Press Esc to cancel the test, or ⌘⌃⇧Esc to clear all covers."
                        : "点击测试显示器黑屏；黑屏后点击该屏幕恢复。按 Esc 取消测试，或按 ⌘⌃⇧Esc 解除全部遮罩。"))
                    .accessibilityLabel(L10n.text(screen.name + L10n.text("，点击切换黑屏")))
                    .position(x: originX + (screen.bounds.midX - minX) * scale,
                              y: originY + (screen.bounds.midY - minY) * scale)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }.frame(height: 150)
        .onReceive(NotificationCenter.default.publisher(for: .displayPrivacyChanged)) { _ in covered = DashboardWindow.coveredDisplays }
        Text(L10n.text(L10n.isEnglish
            ? "Click a display image to test a blackout; click the black screen to restore it. Press Esc to cancel the test."
            : "点击屏幕图片测试黑屏；黑屏后点击屏幕即可恢复。按 Esc 取消测试。"))
            .font(.caption).foregroundStyle(.secondary)
    }

    private func wallpaper(for id: CGDirectDisplayID) -> NSImage? {
        guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }),
              let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        return NSImage(contentsOf: url)
    }

}

extension Notification.Name {
    static let displayPrivacyChanged = Notification.Name("displayPrivacyChanged")
}

final class DisplayPrivacyCoverView: NSView {
    var restore: (() -> Void)?
    private let hintLabel = NSTextField(labelWithString: L10n.text("按 ESC取消黑屏测试"))
    private var hintTimer: Timer?
    private var remainingHintToggles = 4

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hintLabel.font = .systemFont(ofSize: 12)
        hintLabel.textColor = .systemOrange
        hintLabel.isBezeled = false
        hintLabel.drawsBackground = false
        hintLabel.isEditable = false
        hintLabel.isSelectable = false
        hintLabel.frame = NSRect(x: 16, y: 10, width: 180, height: 18)
        addSubview(hintLabel)

        hintTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.hintLabel.isHidden.toggle()
            self.remainingHintToggles -= 1
            if self.remainingHintToggles == 0 {
                self.hintLabel.isHidden = true
                timer.invalidate()
                self.hintTimer = nil
            }
        }
    }

    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { restore?() }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { hintTimer?.invalidate() }
}

private final class DisplayPrivacyCard: NSView {
    init(display: DockLock.ScreenChoice) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let preview = DelayedHelpButton(title: L10n.text(""), target: nil, action: nil)
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.isBordered = false
        preview.imagePosition = .imageOnly
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.target = self
        preview.action = #selector(togglePrivacy(_:))
        preview.tag = Int(display.id)
        preview.helpDescription = L10n.text("点击切换此显示器的隐私黑屏；点击黑屏恢复，⌘⌃⇧Esc 解除全部遮罩")
        preview.image = Self.previewImage(for: display.id)

        let caption = NSTextField(labelWithString: L10n.text("\(display.name) · \(display.size)"))
        caption.translatesAutoresizingMaskIntoConstraints = false
        caption.alignment = .center
        caption.font = .systemFont(ofSize: 11)

        addSubview(preview)
        addSubview(caption)
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: topAnchor), preview.leadingAnchor.constraint(equalTo: leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: trailingAnchor), preview.heightAnchor.constraint(equalToConstant: 112),
            caption.topAnchor.constraint(equalTo: preview.bottomAnchor, constant: 5), caption.leadingAnchor.constraint(equalTo: leadingAnchor),
            caption.trailingAnchor.constraint(equalTo: trailingAnchor), caption.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func togglePrivacy(_ sender: NSButton) {
        DisplayPrivacyManager.shared.toggle(CGDirectDisplayID(sender.tag))
    }

    private static func previewImage(for displayID: CGDirectDisplayID) -> NSImage? {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
        guard let screen, let wallpaper = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        return NSImage(contentsOf: wallpaper)
    }
}

private final class DisplayPrivacyManager {
    static let shared = DisplayPrivacyManager()
    private var overlays: [CGDirectDisplayID: NSWindow] = [:]
    private var blackoutTestIDs: Set<CGDirectDisplayID> = []
    var coveredIDs: Set<CGDirectDisplayID> { Set(overlays.keys) }
    private let defaultsKey = "privacyBlackoutDisplays"
    private var screenObserver: NSObjectProtocol?

    private init() {
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                               object: nil, queue: .main) { [weak self] _ in self?.reconcileScreens() }
        let saved = Set(UserDefaults.standard.array(forKey: defaultsKey) as? [UInt32] ?? [])
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  saved.contains(number.uint32Value), overlays.count < NSScreen.screens.count - 1 else { continue }
            show(number.uint32Value, on: screen)
        }
    }

    func toggle(_ displayID: CGDirectDisplayID) {
        if let window = overlays.removeValue(forKey: displayID) {
            blackoutTestIDs.remove(displayID)
            window.close()
        } else if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }) {
            show(displayID, on: screen)
        }
        UserDefaults.standard.set(Array(overlays.keys), forKey: defaultsKey)
        NotificationCenter.default.post(name: .displayPrivacyChanged, object: nil)
    }

    func cancelBlackoutTest() {
        guard !blackoutTestIDs.isEmpty else { return }
        for displayID in blackoutTestIDs {
            overlays.removeValue(forKey: displayID)?.close()
        }
        blackoutTestIDs.removeAll()
        UserDefaults.standard.set(Array(overlays.keys), forKey: defaultsKey)
        NotificationCenter.default.post(name: .displayPrivacyChanged, object: nil)
    }

    func clearAll() {
        overlays.values.forEach { $0.close() }
        overlays.removeAll()
        blackoutTestIDs.removeAll()
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        NotificationCenter.default.post(name: .displayPrivacyChanged, object: nil)
    }

    private func reconcileScreens() {
        let screens = NSScreen.screens
        let active = Set(screens.compactMap { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value })
        for id in Array(overlays.keys) where !active.contains(id) { overlays.removeValue(forKey: id)?.close() }
        // Hot unplug must not leave the only remaining display covered.
        if !active.isEmpty, active.isSubset(of: Set(overlays.keys)), let id = active.first {
            overlays.removeValue(forKey: id)?.close()
        }
        for screen in screens {
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { continue }
            overlays[id]?.setFrame(screen.frame, display: true)
        }
        UserDefaults.standard.set(Array(overlays.keys), forKey: defaultsKey)
        NotificationCenter.default.post(name: .displayPrivacyChanged, object: nil)
    }

    deinit { if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) } }

    private func show(_ displayID: CGDirectDisplayID, on screen: NSScreen) {
        // 用非激活 NSPanel：.regular 激活策略下，普通 NSWindow 无法在原点左侧/上方的
        // 屏幕（x/y 为负）上上屏，改用 nonactivatingPanel 可正常覆盖所有屏幕。
        let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        let cover = DisplayPrivacyCoverView(frame: NSRect(origin: .zero, size: screen.frame.size))
        cover.restore = { [weak self] in self?.toggle(displayID) }
        panel.contentView = cover
        panel.contentView?.wantsLayer = true
        panel.contentView?.layer?.backgroundColor = NSColor.black.cgColor
        panel.backgroundColor = .black
        panel.isOpaque = true
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isReleasedWhenClosed = false
        panel.setFrame(screen.frame, display: true)
        overlays[displayID] = panel
        blackoutTestIDs.insert(displayID)
        panel.orderFrontRegardless()
    }
}

private final class SearchTableDataSource: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var results: [SearchResult]
    init(results: [SearchResult]) { self.results = results }
    func numberOfRows(in tableView: NSTableView) -> Int { results.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard results.indices.contains(row), let column = tableColumn?.identifier.rawValue else { return nil }
        let result = results[row]
        let cell = NSTextField(wrappingLabelWithString: L10n.text(""))
        cell.font = .systemFont(ofSize: 12); cell.textColor = ink
        cell.lineBreakMode = column == "path" ? .byTruncatingMiddle : .byTruncatingTail
        switch column {
        case "kind": cell.stringValue = L10n.text(result.typeLabel)
        case "title":
            let container = NSView()
            let image = result.makeIconView(size: 20)
            cell.stringValue = result.title
            [image, cell].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; container.addSubview($0) }
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 20), image.heightAnchor.constraint(equalToConstant: 20),
                cell.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
                cell.trailingAnchor.constraint(equalTo: container.trailingAnchor), cell.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            ])
            return container
        case "path": cell.stringValue = result.path
        default: return nil
        }
        return cell
    }
}

extension Notification.Name {
    static let processSelectionChanged = Notification.Name("AILockProcessSelectionChanged")
    static let statusMetricsChanged = Notification.Name("AILockStatusMetricsChanged")
}

/// Draw the rounded surface itself so the compositor cannot leave a rectangular material edge.
private final class QuickActionSurface: NSView {
    var focused = false { didSet { needsDisplay = true } }
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rect = bounds.insetBy(dx: 16, dy: 16)
        let path = NSBezierPath(roundedRect: rect, xRadius: 38, yRadius: 38)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(focused ? 0.30 : 0.12)
        shadow.shadowBlurRadius = focused ? 14 : 6
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.set()
        NSColor.windowBackgroundColor.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        if focused {
            NSColor.controlAccentColor.withAlphaComponent(0.65).setStroke()
            let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 37, yRadius: 37)
            outline.lineWidth = 1.5
            outline.stroke()
        }
    }
}

private final class QuickActionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class QuickActionTableView: NSTableView {
    override func rowView(atRow row: Int, makeIfNecessary: Bool) -> NSTableRowView? {
        if let existing = super.rowView(atRow: row, makeIfNecessary: false) { return existing }
        guard makeIfNecessary else { return nil }
        return QuickActionRowView()
    }
}

private final class QuickActionRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        let selection = bounds.insetBy(dx: 2, dy: 2)
        let highlight = NSBezierPath(roundedRect: selection, xRadius: 14, yRadius: 14)
        NSColor.controlAccentColor.withAlphaComponent(0.13).setFill()
        highlight.fill()
    }
}

final class QuickActionWindowController: NSWindowController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    private let surface = QuickActionSurface()
    private let search = NSTextField()
    private let searchIcon = NSImageView()
    private let table = QuickActionTableView()
    private let scroll = NSScrollView()
    private let separator = NSBox()
    private let actions: [(String, String, DashboardWindow.Module)] = [
        ("搜索应用与文件", "search apps files", .search),
        ("AI 活动", "AI security files audit", .files), ("AI 进程", "AI process 进程管理", .processes),
        ("网络活动", "network", .network), ("网络诊断", "speed dns ping route 网络测速", .networkDiagnostics),
        ("设置", "settings preferences", .preferences)
    ]
    private enum Target { case item(SearchResult), operation(DashboardWindow.Module), website(URL), command(String), diskAccess, status }
    private struct Entry { let id: String; let title: String; let detail: String; let symbol: String; var image: NSImage? = nil; let target: Target }
    private var filtered: [Entry] = []
    private var localItems: [SearchResult] = []
    private let engine: QuickSearch
    private var activeQuery = ""

    init(engine: QuickSearch = .shared) {
        self.engine = engine
        let panel = QuickActionPanel(contentRect: NSRect(x: 0, y: 0, width: 652, height: 108),
            styleMask: [.borderless], backing: .buffered, defer: false)
        panel.title = L10n.text("快捷操作")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.alphaValue = 0.95
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshLanguage), name: L10n.changed, object: nil)
        panel.delegate = self
        let root = surface
        panel.contentView = root
        search.placeholderString = L10n.text("搜应用/文件 · >命令在终端运行 · 网址在浏览器打开")
        search.font = .systemFont(ofSize: 16, weight: .regular)
        search.isBordered = false
        search.isBezeled = false
        search.drawsBackground = false
        search.focusRingType = .none
        search.delegate = self
        let icon = searchIcon
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: L10n.text("搜索"))
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 24, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(icon)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("action"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 54
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(executeSelection)
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.selectionHighlightStyle = .none
        scroll.contentView.drawsBackground = false
        scroll.isHidden = true
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.isHidden = true
        root.addSubview(separator)
        for view in [search, scroll] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 40),
            icon.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 28),
            icon.heightAnchor.constraint(equalToConstant: 28),
            search.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 82),
            search.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -36),
            // NSTextField aligns its text near the top of an oversized frame.
            // Use its natural text height and center that frame with the icon.
            search.centerYAnchor.constraint(equalTo: root.topAnchor, constant: 54),
            search.heightAnchor.constraint(equalToConstant: search.intrinsicContentSize.height),
            separator.topAnchor.constraint(equalTo: root.topAnchor, constant: 83),
            separator.heightAnchor.constraint(equalToConstant: 1),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 40),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -36),
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 86),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 40),
            scroll.trailingAnchor.constraint(equalTo: search.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -22)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { NotificationCenter.default.removeObserver(self) }
    @objc private func refreshLanguage() { window?.title = L10n.text("快捷操作"); search.placeholderString = L10n.text("搜应用/文件 · >命令在终端运行 · 网址在浏览器打开"); searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: L10n.text("搜索")); reload() }
    func prepare() { search.stringValue = ""; engine.warmUp(); reload(); window?.center() }
    func windowDidBecomeKey(_ notification: Notification) { surface.focused = true }
    func windowDidResignKey(_ notification: Notification) { surface.focused = false; engine.cancel(); window?.orderOut(nil) }
    func focusSearch() {
        if window?.makeFirstResponder(search) == true { surface.focused = true }
    }
    private func reload() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        activeQuery = query
        engine.cancel()
        localItems = []
        switch LauncherInput.parse(query) {
        case .empty: updateRows([])
        case .website(let url):
            updateRows([Entry(id: url.absoluteString, title: "打开网页", detail: url.absoluteString, symbol: "globe", target: .website(url))])
        case .command(let command):
            updateRows([Entry(id: "terminal", title: "在终端执行", detail: command, symbol: "terminal", target: .command(command))])
        case .search(let term):
            engine.search(term) { [weak self] results in
                guard let self, self.activeQuery == term else { return }
                self.localItems = results
                self.rebuildSearchRows(term)
            }
            rebuildSearchRows(term)
        }
    }
    private func rebuildSearchRows(_ term: String) {
        var items = localItems
        if !engine.requiresFullDiskAccess, term.hasPrefix("/") || term.hasPrefix("~/") {
            let path = (term as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: path), !items.contains(where: { $0.path == path }) {
                items.append(SearchResult.item(at: URL(fileURLWithPath: path)))
            }
        }
        let recent = UserDefaults.standard.stringArray(forKey: "launcher.recentItems") ?? []
        items = SearchResult.ordered(items, matching: term, recentPaths: recent)
        var rows = items.map { item in
            Entry(id: item.path, title: item.title, detail: item.typeLabel + " · " + item.path,
                  symbol: "", image: item.icon, target: .item(item))
        }
        let normalized = SearchFields.normalize(term)
        let matchingActions = actions.filter { (L10n.text($0.0) + " " + $0.0 + " " + $0.1).localizedCaseInsensitiveContains(term) }.sorted {
            let left = SearchFields($0.0).score(normalized) ?? Int.max
            let right = SearchFields($1.0).score(normalized) ?? Int.max
            if left != right { return left < right }
            return $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending
        }
        rows += matchingActions.map {
            Entry(id: "operation:" + $0.2.rawValue, title: $0.0, detail: "快捷操作", symbol: "bolt", target: .operation($0.2))
        }
        rows = Array(rows.prefix(30))
        if rows.isEmpty, !engine.isSearching, let command = LauncherInput.inferredCommand(term) {
            rows.append(Entry(id: "terminal:" + command, title: L10n.format("在终端执行 %{0}", arguments: [command]), detail: L10n.format("按回车运行；带参数时可输入 > %{0} 参数", arguments: [command]), symbol: "terminal", target: .command(command)))
        }
        if engine.requiresFullDiskAccess {
            rows.append(Entry(id: "permission", title: "当前程序的文件访问被系统拦截", detail: SearchDiskAccess.permissionDetail, symbol: "lock", target: .diskAccess))
        } else if rows.isEmpty {
            rows.append(Entry(id: "status", title: engine.isSearching ? "正在搜索文件、文件夹与应用…" : "没有找到匹配结果", detail: "未找到时可输入完整路径；网址直接打开，> 命令在终端执行", symbol: "magnifyingglass", target: .status))
        }
        updateRows(rows)
    }
    private func updateRows(_ entries: [Entry]) {
        let selectedID = filtered.indices.contains(table.selectedRow) ? filtered[table.selectedRow].id : nil
        filtered = entries
        scroll.isHidden = filtered.isEmpty
        separator.isHidden = filtered.isEmpty
        if let window {
            let height: CGFloat = filtered.isEmpty ? 108 : 118 + CGFloat(min(filtered.count, 6)) * table.rowHeight
            var frame = window.frame
            frame.origin.y += frame.height - height
            frame.size.height = height
            window.setFrame(frame, display: true)
        }
        table.reloadData()
        if !filtered.isEmpty {
            let row = selectedID.flatMap { id in filtered.firstIndex(where: { $0.id == id }) } ?? 0
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }
    func controlTextDidChange(_ obj: Notification) { reload() }
    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = filtered[row]
        let cell = NSTableCellView()
        let icon = NSImageView()
        icon.image = entry.image ?? NSImage(systemSymbolName: entry.symbol, accessibilityDescription: L10n.text(entry.title))
        icon.imageScaling = .scaleProportionallyDown
        if entry.image == nil { icon.contentTintColor = .secondaryLabelColor }
        let title = NSTextField(labelWithString: { if case .item = entry.target { return entry.title }; return L10n.text(entry.title) }())
        title.alignment = .left
        title.font = .systemFont(ofSize: 15, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        let detail = NSTextField(labelWithString: { if case .item(let item) = entry.target { return L10n.text(item.typeLabel) + " · " + item.path }; if case .command = entry.target { return entry.detail }; return L10n.text(entry.detail) }())
        detail.alignment = .left
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingMiddle
        for view in [icon, title, detail] { view.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(view) }
        cell.textField = title
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 24), icon.heightAnchor.constraint(equalToConstant: 24),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            title.topAnchor.constraint(equalTo: cell.topAnchor, constant: 7),
            title.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 3),
            detail.trailingAnchor.constraint(equalTo: title.trailingAnchor)
        ])
        return cell
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): executeSelection(); return true
        case #selector(NSResponder.cancelOperation(_:)): close(); return true
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard !filtered.isEmpty else { return true }
            let delta = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let row = max(0, min(filtered.count - 1, table.selectedRow + delta))
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
            return true
        default: return false
        }
    }
    @objc private func executeSelection() {
        guard filtered.indices.contains(table.selectedRow) else { return }
        let entry = filtered[table.selectedRow]
        if case .status = entry.target { return }
        if case .command = entry.target {} else {
            var recent = UserDefaults.standard.stringArray(forKey: "launcher.recentItems") ?? []
            recent.removeAll { $0 == entry.id }; recent.insert(entry.id, at: 0)
            UserDefaults.standard.set(Array(recent.prefix(50)), forKey: "launcher.recentItems")
        }
        engine.cancel()
        switch entry.target {
        case .item(let item):
            if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                close()
            } else if NSWorkspace.shared.open(URL(fileURLWithPath: item.path)) { close() }
            else { showError("无法打开", detail: item.path) }
        case .website(let url):
            if NSWorkspace.shared.open(url) { close() }
            else { showError("无法打开网页", detail: url.absoluteString) }
        case .command(let command):
            LauncherTerminal.open(command) { [weak self] error in
                if let error { self?.showError("终端启动失败", detail: error.localizedDescription) }
                else { self?.close() }
            }
        case .operation(let module):
            close()
            if module == .preferences { DashboardWindow.openPreferences() }
            else if module == .search { DashboardWindow.openCommandPalette() }
            else { _ = DashboardWindow.open(module) }
        case .diskAccess: close(); SearchDiskAccess.openSettings()
        case .status: break
        }
    }
    private func showError(_ title: String, detail: String) {
        updateRows([Entry(id: "error", title: title, detail: detail, symbol: "exclamationmark.triangle", target: .status)])
    }
}
