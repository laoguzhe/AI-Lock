import AppKit
import Carbon
import Darwin
import OSLog
import Security

// MARK: - 日志

let logURL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/AILock.log")
private let logFmt: DateFormatter = {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
}()

private let appLogger = Logger(subsystem: "com.laogu.ailock", category: "application")
private let logQueue = DispatchQueue(label: "com.laogu.ailock.file-log", qos: .utility)

func log(_ msg: String) {
    appLogger.notice("\(msg, privacy: .public)")
    logQueue.async {
        let line = "[\(logFmt.string(from: Date()))] \(msg)\n"
        let manager = FileManager.default
        if let size = (try? manager.attributesOfItem(atPath: logURL.path)[.size]) as? NSNumber, size.intValue > 1_048_576 {
            let archive = logURL.appendingPathExtension("1")
            try? manager.removeItem(at: archive)
            try? manager.moveItem(at: logURL, to: archive)
        }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
        } else { try? line.write(to: logURL, atomically: true, encoding: .utf8) }
    }
}

/// Resolve application artwork before asking Finder for a generic executable icon.
enum ApplicationArtwork {
    private static let cache = NSCache<NSString, NSImage>()

    static func applicationURL(for path: String) -> URL? {
        guard path.hasPrefix("/") else { return nil }
        var url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        while url.path != "/" {
            if url.pathExtension.lowercased() == "app", FileManager.default.fileExists(atPath: url.path) { return url }
            url.deleteLastPathComponent()
        }
        return nil
    }

    private static func image(at url: URL) -> NSImage {
        let key = url.path as NSString
        if let image = cache.object(forKey: key) { return image }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        cache.setObject(image, forKey: key)
        return image
    }

    static func process(pid: pid_t, path: String) -> NSImage? {
        if let url = applicationURL(for: path) { return image(at: url) }
        if let app = NSRunningApplication(processIdentifier: pid), let icon = app.icon { return icon }
        var ancestor = pid
        var visited = Set<pid_t>()
        for _ in 0..<16 {
            guard ancestor > 1, visited.insert(ancestor).inserted else { break }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(ancestor, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
            ancestor = pid_t(info.pbi_ppid)
            guard ancestor > 1 else { break }
            if let app = NSRunningApplication(processIdentifier: ancestor), let icon = app.icon { return icon }
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if proc_pidpath(ancestor, &buffer, UInt32(buffer.count)) > 0,
               let url = applicationURL(for: String(cString: buffer)) { return image(at: url) }
        }
        return nil
    }

    static func startup(program: String, label: String) -> NSImage? {
        if let url = applicationURL(for: program) { return image(at: url) }
        // Launch labels often append a helper or service suffix to the app bundle ID.
        var identifier = label
        while identifier.contains(".") {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) { return image(at: url) }
            identifier = identifier.split(separator: ".").dropLast().joined(separator: ".")
        }
        return nil
    }
}

enum ApplicationLocations {
    static var searchableRoots: [URL] {
        let manager = FileManager.default
        return unique(manager.urls(for: .applicationDirectory, in: .userDomainMask)
            + manager.urls(for: .applicationDirectory, in: .localDomainMask)
            + manager.urls(for: .applicationDirectory, in: .systemDomainMask))
    }

    private static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }
}

/// 剪贴板历史功能已删除：旧版本留在本机的加密历史与钥匙串密钥已无法查看，启动时清理一次。
enum RetiredClipboardHistory {
    static let cleanedKey = "cleanup.retiredClipboardHistory.v1"
    static let fileNames = ["clipboard.sqlite", "clipboard.sqlite-journal", "clipboard.sqlite-wal", "clipboard.sqlite-shm", "clipboard-history.json"]

    static func cleanUpOnce(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: cleanedKey) else { return }
        DispatchQueue.global(qos: .utility).async {
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AILock", isDirectory: true)
            let filesRemoved = removeFiles(in: directory)
            let keyRemoved = removeKey()
            if filesRemoved && keyRemoved {
                defaults.set(true, forKey: cleanedKey)
                log("已清理旧版剪贴板历史与钥匙串密钥")
            }
        }
    }

    static func removeFiles(in directory: URL) -> Bool {
        var removed = true
        for name in fileNames {
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do { try FileManager.default.removeItem(at: url) } catch {
                log("清理旧版剪贴板历史失败：\(name) \(error.localizedDescription)")
                removed = false
            }
        }
        return removed
    }

    private static func removeKey() -> Bool {
        let status = SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "com.laogu.ailock.clipboard",
                                    kSecAttrAccount as String: "history-key"] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            log("清理旧版剪贴板密钥失败：\(status)")
            return false
        }
        return true
    }
}

enum HotkeyConfiguration {
    static let quickActionID: UInt32 = 10
    static let searchID: UInt32 = 11
    static func numberKeyCode(_ number: Int) -> UInt32? {
        let codes = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                     kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        guard (1...9).contains(number) else { return nil }
        return UInt32(codes[number - 1])
    }
}

enum CommandError: LocalizedError {
    case timedOut, failed(Int32), invalidOutput
    var errorDescription: String? {
        switch self {
        case .timedOut: return "采样命令超时"
        case .failed(let status): return "采样命令退出码：\(status)"
        case .invalidOutput: return "无法解析采样命令输出"
        }
    }
}

/// Synchronous utility for background queues only. stderr cannot fill an unread pipe.
enum CommandRunner {
    private final class Output {
        var data = Data()
    }

    static func run(_ executable: String, arguments: [String], timeout: TimeInterval = 4,
                    allowEmptyExit: Bool = false) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        let output = Output()
        let read = DispatchGroup()
        read.enter()
        DispatchQueue.global(qos: .utility).async {
            output.data = pipe.fileHandleForReading.readDataToEndOfFile()
            read.leave()
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if exited.wait(timeout: .now() + 0.5) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            _ = read.wait(timeout: .now() + 1)
            throw CommandError.timedOut
        }
        guard read.wait(timeout: .now() + 1) == .success else { throw CommandError.timedOut }
        guard process.terminationStatus == 0 || (allowEmptyExit && process.terminationStatus == 1 && output.data.isEmpty) else {
            throw CommandError.failed(process.terminationStatus)
        }
        guard let text = String(data: output.data, encoding: .utf8) else { throw CommandError.invalidOutput }
        return text
    }
}

/// Two short, standalone Command presses; shortcuts and other modifiers cancel the gesture.
struct CommandDoubleTapDetector {
    private let maximumPressDuration: TimeInterval = 0.65
    private let maximumInterTapInterval: TimeInterval = 0.8
    private var pressedAt: TimeInterval?
    private var releasedAt: TimeInterval?
    mutating func reset() { pressedAt = nil; releasedAt = nil }
    mutating func update(commandDown: Bool, otherKey: Bool, timestamp: TimeInterval) -> Bool {
        if otherKey { reset(); return false }
        if commandDown {
            if let press = pressedAt {
                // A missed Command-up event must not leave the detector stuck forever.
                // A later down event after the maximum tap duration starts a fresh gesture.
                guard timestamp - press > maximumPressDuration else { return false }
                pressedAt = timestamp
                releasedAt = nil
                return false
            }
            pressedAt = timestamp
            return false
        }
        guard let press = pressedAt else { return false }
        pressedAt = nil
        guard timestamp - press <= maximumPressDuration else { releasedAt = nil; return false }
        if let release = releasedAt, press - release <= maximumInterTapInterval {
            releasedAt = nil
            return true
        }
        releasedAt = timestamp
        return false
    }
}
