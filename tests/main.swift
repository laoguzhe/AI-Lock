import AppKit
import Carbon
import CoreServices
import UserNotifications

var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
    guard condition() else { fputs("FAIL: \(name)\n", stderr); exit(1) }
    checks += 1
    print("PASS: \(name)")
}
let root = FileManager.default.temporaryDirectory.appendingPathComponent("ailock-regression-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }
let suite = "com.laogu.ailock.tests.\(UUID().uuidString)"
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }

// Multiple descriptors, IPv6, process boundaries, and connection state changes.
let sockets = "p123\ncDemo\nf10\nn127.0.0.1:1000->1.1.1.1:443\nTST=ESTABLISHED\nf11\nn[::1]:1001->[::2]:443\nTST=CLOSE_WAIT\np456\ncOther\nf2\nn*:8080\nTST=LISTEN\n"
let connections = NetworkInspector.parse(sockets)
expect(connections.count == 3, "same PID retains multiple TCP sockets")
expect(Set(connections.map(\.id)).count == 3, "socket identity is unique")
expect(connections[1].remote == "[::2]:443" && connections[2].state == "LISTEN", "IPv6 and per-socket state")
let changed = NetworkInspector.parse(sockets.replacingOccurrences(of: "CLOSE_WAIT", with: "ESTABLISHED"))
expect(connections.map(\.id) == changed.map(\.id), "state change does not invent a new connection")
expect(NetworkInspector.parse("").isEmpty, "empty socket result")
let converted = NetworkConnection.from(AuditConnectionSnapshot(generatedAt: 1, connections: [
    AuditConnectionDescriptor(pid: 7, start: 5_000_000, executable: "/Applications/Cursor.app/Contents/MacOS/Cursor", protocolName: "TCP", local: "192.168.1.2:50000", remote: "1.1.1.1:443", state: "ESTABLISHED", descriptor: 12, aiRootExecutable: "/Applications/Cursor.app/Contents/MacOS/Cursor", attribution: "self"),
    AuditConnectionDescriptor(pid: 8, start: 6_000_000, executable: "", protocolName: "UDP", local: "*:5353", remote: "*", state: "UNCONNECTED", descriptor: 3)]))
expect(converted.count == 2 && converted[0].process == "Cursor" && converted[0].aiRootExecutable != nil && converted[0].id == "7|12|192.168.1.2:50000|1.1.1.1:443|TCP", "extension rows convert with app names and stable socket identity")
expect(converted[0].processStartTime == Date(timeIntervalSince1970: 5) && converted[1].process == "未归属" && converted[1].executable == nil, "start time and missing executables survive conversion")
// The observation service prefers an alternate (extension) source and reports provenance; nil falls back to the command backend.
var fetchCalls = 0
var clockValue: TimeInterval = 100
let alternateRows = [NetworkConnection(id: "1|5|*:8080|*|TCP", pid: 1, process: "svc", protocolName: "TCP", local: "*:8080", remote: "*", state: "LISTEN", executable: "/usr/local/bin/svc", aiRootExecutable: "/Users/u/.local/bin/claude")]
let observationService = NetworkObservationService(fetch: { fetchCalls += 1; return connections }, clock: { clockValue })
var alternate: [NetworkConnection]? = alternateRows
observationService.alternateSource = { alternate }
let viaExtension = try observationService.observation(maxAge: 0)
expect(viaExtension.fromExtension && viaExtension.connections.first?.aiRootExecutable != nil && fetchCalls == 0, "extension rows replace the command backend")
expect(viaExtension.coverage.contains("审计扩展"), "coverage text names the extension source")
clockValue = 101
let cachedObservation = try observationService.observation(maxAge: 3)
expect(cachedObservation.fromExtension, "cached observation keeps its provenance")
alternate = nil; clockValue = 110
let viaCommand = try observationService.observation(maxAge: 0)
expect(!viaCommand.fromExtension && fetchCalls == 1 && viaCommand.connections.count == 3, "nil alternate source falls back to lsof")

var commandGesture = CommandDoubleTapDetector()
expect(!commandGesture.update(commandDown: true, otherKey: false, timestamp: 1), "first Command down waits")
expect(!commandGesture.update(commandDown: false, otherKey: false, timestamp: 1.1), "first Command release waits")
expect(!commandGesture.update(commandDown: true, otherKey: false, timestamp: 1.2), "second Command down waits for release")
expect(commandGesture.update(commandDown: false, otherKey: false, timestamp: 1.3), "two short Command taps open launcher")
_ = commandGesture.update(commandDown: true, otherKey: false, timestamp: 2)
_ = commandGesture.update(commandDown: true, otherKey: true, timestamp: 2.05)
_ = commandGesture.update(commandDown: false, otherKey: false, timestamp: 2.1)
_ = commandGesture.update(commandDown: true, otherKey: false, timestamp: 2.2)
expect(!commandGesture.update(commandDown: false, otherKey: false, timestamp: 2.3), "Command shortcut cancels double tap")
commandGesture.reset()
// v1.11 relaxed the tap limit to 0.65 s; a 0.8 s hold must still not count.
_ = commandGesture.update(commandDown: true, otherKey: false, timestamp: 3)
_ = commandGesture.update(commandDown: false, otherKey: false, timestamp: 3.8)
_ = commandGesture.update(commandDown: true, otherKey: false, timestamp: 3.9)
expect(!commandGesture.update(commandDown: false, otherKey: false, timestamp: 4.0), "held Command is not a tap")

let expectedCodes = [kVK_ANSI_1,kVK_ANSI_2,kVK_ANSI_3,kVK_ANSI_4,kVK_ANSI_5,kVK_ANSI_6,kVK_ANSI_7,kVK_ANSI_8,kVK_ANSI_9].map(UInt32.init)
expect((1...9).compactMap(HotkeyConfiguration.numberKeyCode) == expectedCodes, "all nine numeric hotkeys")
expect(HotkeyConfiguration.numberKeyCode(0) == nil && HotkeyConfiguration.numberKeyCode(10) == nil, "invalid hotkey assignment")
expect(HotkeyConfiguration.quickActionID != HotkeyConfiguration.searchID, "Space actions have distinct identifiers")
expect(ApplicationLocations.searchableRoots.contains { $0.path == "/Applications" }, "search includes third-party applications")
let file = root.appendingPathComponent("prefs.plist")
try Data(repeating: 65, count: 8192).write(to: file)
let outside = root.appendingPathComponent("outside")
try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

let retiredClipboardRoot = root.appendingPathComponent("retired-clipboard")
try FileManager.default.createDirectory(at: retiredClipboardRoot, withIntermediateDirectories: true)
for name in ["clipboard.sqlite", "clipboard.sqlite-journal", "clipboard-history.json", "agent-hook-history.sqlite3"] {
    try Data("fixture".utf8).write(to: retiredClipboardRoot.appendingPathComponent(name))
}
expect(RetiredClipboardHistory.removeFiles(in: retiredClipboardRoot), "retired clipboard history files are removed")
expect((try? FileManager.default.contentsOfDirectory(atPath: retiredClipboardRoot.path)) == ["agent-hook-history.sqlite3"], "retired clipboard cleanup leaves other application data in place")
expect(RetiredClipboardHistory.removeFiles(in: retiredClipboardRoot), "retired clipboard cleanup succeeds when nothing is left")

expect(SettingValue.saveThresholds([("alert.cpu", 75), ("alert.memory", 85), ("alert.diskGB", 0.5), ("alert.networkMB", 0.5)], defaults: defaults), "valid thresholds save as one update")
expect(!SettingValue.saveThresholds([("alert.cpu", 60), ("alert.memory", 101)], defaults: defaults) && defaults.double(forKey: "alert.cpu") == 75, "invalid threshold leaves all settings unchanged")
expect(SettingValue.validated(.infinity, key: "alert.diskGB") == nil && SettingValue.validated(.nan, key: "alert.networkMB") == nil, "non-finite thresholds rejected")
defaults.set(Double.greatestFiniteMagnitude, forKey: "alert.diskGB")
expect(SettingValue.read("alert.diskGB", fallback: 10, defaults: defaults) == 10, "corrupt persisted threshold falls back safely")
expect(SettingValue.validated(6.5, key: "edgeMargin") == 6.5 && SettingValue.validated(-1, key: "edgeMargin") == nil, "fractional Dock margin preserved and invalid margin rejected")

defaults.set(6.5, forKey: "edgeMargin")
expect(Config.load(defaults: defaults).edgeMargin == 6.5, "Dock configuration reads fractional margins from the shared key")

let nettopHeader = "time,,interface,state,bytes_in,bytes_out,\n"
var parser = NetTopParser()
parser.ingest(nettopHeader + "01:00:00.0,Helper Name.123,,,100,200,\n", timestamp: 10)
parser.ingest(nettopHeader + "01:00:01.0,Helper Na", timestamp: 11)
parser.ingest("me.123,,,200,400,\n", timestamp: 11)
parser.ingest(nettopHeader, timestamp: 12)
expect(parser.rates[123]?.down == 100 && parser.rates[123]?.up == 200, "nettop chunking and names containing spaces")
var buffered = NetTopParser()
buffered.ingest(nettopHeader + "01:00:00.0,Name.321,,,100,100,\n" + nettopHeader + "01:00:01.0,Name.321,,,200,300,\n" + nettopHeader + "01:00:02.0,Name.321,,,300,500,\n", timestamp: 500)
expect(buffered.rates[321]?.down == 100 && buffered.rates[321]?.up == 200, "multiple frames in one pipe read use the sample timestamps")
parser = NetTopParser()
expect(parser.rates.isEmpty, "nettop reset discards old rates and baseline")
parser.ingest(nettopHeader + "01:00:01.0,Name.123,,,bad,200,\n" + nettopHeader, timestamp: 15)
expect(parser.rates.isEmpty, "malformed nettop numbers do not shift columns")

let alerts = ResourceAlerts(defaults: defaults)
var value = SystemSnapshot.empty
value.cpuUsage = 0.95
expect(alerts.evaluate(value) == [.cpu], "CPU alert is active without an invalid disk alert")
expect(alerts.evaluate(value) == [.cpu], "ongoing alert remains active without cooldown")
value.memoryTotal = 100
value.memoryUsed = 85
value.memoryPressure = "严重"
value.diskTotal = 100_000_000_000
value.diskUsed = 95_000_000_000
value.networkDownload = 60_000_000
expect(alerts.evaluate(value) == Set([.cpu, .memory, .disk, .network]), "all resource alerts are represented and memory is deduplicated")
value = .empty
expect(alerts.evaluate(value).isEmpty, "recovered alerts clear immediately")
value.memoryPressure = "偏高"
expect(alerts.evaluate(value).isEmpty, "macOS memory pressure alone does not trigger the memory alert")
value.memoryTotal = 100
value.memoryUsed = 84
defaults.set(95, forKey: "alert.memory")
expect(!alerts.evaluate(value).contains(.memory), "memory alert follows the configured threshold even when macOS reports elevated pressure")
value.memoryUsed = 95
expect(alerts.evaluate(value).contains(.memory), "memory alert triggers once usage reaches the configured threshold")
defaults.removeObject(forKey: "alert.memory")
value = .empty
value = .empty
value.swapUsed = 4_000_000_000
value.batteryPercent = 20
value.isOnBattery = true
value.thermalLevel = 2
expect(alerts.evaluate(value) == [.battery, .thermal], "low battery and thermal alerts trigger; swap usage alone is not memory pressure")
value.isOnBattery = false
expect(!alerts.evaluate(value).contains(.battery), "low battery alert clears when external power is connected")
value.batteryPercent = nil
value.isOnBattery = true
expect(!alerts.evaluate(value).contains(.battery), "unavailable battery data never triggers")
defaults.set(3, forKey: "alert.thermalLevel")
expect(!alerts.evaluate(value).contains(.thermal), "critical-only setting ignores serious thermal pressure")
value.thermalLevel = 3
expect(alerts.evaluate(value).contains(.thermal), "critical thermal pressure triggers critical-only setting")
expect(SettingValue.validated(2.5, key: "alert.thermalLevel") == nil, "thermal level rejects fractional values")
value = .empty
var samples = 0
let service = MonitoringService(sample: { samples += 1; return value }, alerts: alerts, recordHistory: { _ in })
service.start(interval: 0.02); service.start(interval: 0.02)
RunLoop.main.run(until: Date().addingTimeInterval(0.08))
expect(samples >= 3, "background monitoring ticks without any dashboard view")
service.stop()
let stopped = samples
RunLoop.main.run(until: Date().addingTimeInterval(0.06))
expect(samples == stopped, "monitoring stop invalidates its timer")

expect((try? CommandRunner.run("/bin/echo", arguments: ["fixture"]).trimmingCharacters(in: .whitespacesAndNewlines)) == "fixture", "background command returns output")
do { _ = try CommandRunner.run("/bin/sleep", arguments: ["2"], timeout: 0.02); expect(false, "command timeout") }
catch CommandError.timedOut { expect(true, "hung sampling command has a bounded timeout") }
do { _ = try CommandRunner.run("/usr/bin/false", arguments: []); expect(false, "failed command") }
catch CommandError.failed { expect(true, "command failure is distinct from an empty result") }
let own = ProcessMonitor().sample().first { $0.pid == getpid() }
expect(own != nil && !ProcessMonitor.canSignal(own!), "AI Lock refuses to signal its own process")
let identity = MonitoredProcess(pid: getpid(), name: "fixture", executablePath: "/bin/sleep", cpuPercent: 0,
                                memoryBytes: 0, startTime: Date(timeIntervalSince1970: 0), isProtected: false, userID: getuid())
expect(!ProcessMonitor.canSignal(identity), "a stale or mismatched process identity is refused")
// Bulk termination must only act on disposable fixtures, never a live user snapshot.
let ordinaryFixture = Process()
ordinaryFixture.executableURL = URL(fileURLWithPath: "/bin/sleep")
ordinaryFixture.arguments = ["30"]
let stubbornFixture = Process()
stubbornFixture.executableURL = URL(fileURLWithPath: "/bin/sh")
stubbornFixture.arguments = ["-c", "trap '' TERM; exec /bin/sleep 30"]
try ordinaryFixture.run()
try stubbornFixture.run()
Thread.sleep(forTimeInterval: 0.15)
let fixturePIDs: Set<pid_t> = [ordinaryFixture.processIdentifier, stubbornFixture.processIdentifier]
let bulkSnapshot = ProcessMonitor().sample()
let disposableTargets = ProcessBulkCloser.targets(in: bulkSnapshot.filter { fixturePIDs.contains($0.pid) })
expect(disposableTargets.count == 2, "bulk close includes background command fixtures without GUI applications")
expect(ProcessBulkCloser.targets(in: [own!, identity]).isEmpty, "bulk close excludes self and stale process identities")
let staleFixture = disposableTargets.first.map {
    MonitoredProcess(pid: $0.pid, name: $0.name, executablePath: $0.executablePath, cpuPercent: 0, memoryBytes: 0,
        startTime: Date(timeIntervalSince1970: 0), isProtected: false, userID: getuid())
}!
let staleResults = ProcessBulkCloser.close([staleFixture], gracePeriod: 0, verificationPeriod: 0)
expect(staleResults.count == 1 && ordinaryFixture.isRunning && stubbornFixture.isRunning, "changed identity never receives bulk termination signals")
let bulkResults = ProcessBulkCloser.close(disposableTargets, gracePeriod: 0.3, verificationPeriod: 1)
expect(bulkResults.count == 2 && bulkResults.allSatisfy { $0.exited }, "bulk close verifies normal exit and forced exit of SIGTERM-resistant fixture")
for fixture in [ordinaryFixture, stubbornFixture] {
    if fixture.isRunning { fixture.terminate(); kill(fixture.processIdentifier, SIGKILL) }
    fixture.waitUntilExit()
}
expect(ProcessBulkCloser.close([], gracePeriod: 0, verificationPeriod: 0).isEmpty, "empty confirmed list closes nothing")

let networkMonitor = ProcessNetworkMonitor()
networkMonitor.start(); networkMonitor.start()
RunLoop.main.run(until: Date().addingTimeInterval(3.2))
let liveRates = networkMonitor.currentRates()
networkMonitor.stop()
expect(!liveRates.isEmpty && liveRates.values.allSatisfy { $0.down.isFinite && $0.up.isFinite && $0.down >= 0 && $0.up >= 0 }, "live nettop sampling returns finite nonnegative rates")
networkMonitor.stop()
expect(networkMonitor.currentRates().isEmpty, "stopping live nettop removes published rates")
networkMonitor.start(); networkMonitor.stop()
expect(networkMonitor.currentRates().isEmpty, "nettop restart starts with an empty baseline")

var tracker = NetworkCounterTracker()
func counters(_ received: UInt64, _ sent: UInt64 = 0) -> NetworkCounters {
    NetworkCounters(received: received, sent: sent)
}
expect(tracker.sample(["en0": counters(100, 50)], at: 10).download == 0, "network first sample is a baseline")
let normalRate = tracker.sample(["en0": counters(300, 150)], at: 12)
expect(normalRate.download == 100 && normalRate.upload == 50, "network rates use elapsed monotonic seconds")
expect(tracker.sample(["en0": counters(400), "en1": counters(1_000_000)], at: 13).download == 100, "new interface lifetime counters do not create a traffic spike")
expect(tracker.sample(["en0": counters(500)], at: 14).download == 100, "removed interface does not erase surviving interface traffic")
expect(tracker.sample(["en0": counters(20)], at: 15).download == 0, "interface counter reset rebases without underflow")
expect(tracker.sample(["en0": counters(120)], at: 16).download == 100, "counter reset recovers on the next interval")
expect(tracker.sample(nil, at: 17).download == 0, "failed network sampling produces no rate")
expect(tracker.sample(["en0": counters(50_000)], at: 18).download == 0, "network recovery starts a fresh baseline")
expect(tracker.sample(["en0": counters(60_000)], at: 18).download == 0, "zero sampling interval cannot overflow a rate")
expect(tracker.sample(["en0": counters(0)], at: .nan).download == 0, "invalid sample time is rejected")
var overflowTracker = NetworkCounterTracker()
_ = overflowTracker.sample(["a": counters(0), "b": counters(0)], at: 1)
let saturated = overflowTracker.sample(["a": counters(.max), "b": counters(.max)], at: 1.000001)
expect(saturated.download == UInt64.max && saturated.received == UInt64.max, "extreme counters and rates saturate safely")


let scanRoot = root.appendingPathComponent("scan")
try FileManager.default.createDirectory(at: scanRoot, withIntermediateDirectories: true)
for index in 1...12 {
    try Data(repeating: UInt8(index), count: index * 8192).write(to: scanRoot.appendingPathComponent("\(index).pdf"))
}
try Data(repeating: 1, count: 100000).write(to: scanRoot.appendingPathComponent(".hidden"))
try FileManager.default.createSymbolicLink(at: scanRoot.appendingPathComponent("alias"), withDestinationURL: outside)
let scan = FileScanService.scan(root: scanRoot, threshold: 1, limit: 3)
expect(scan.scannedFiles == 12 && scan.matchingFiles == 12 && scan.largestFiles.count == 3, "one scan counts all ordinary files while retaining only top K")
expect(scan.largestFiles.map { $0.url.lastPathComponent } == ["12.pdf", "11.pdf", "10.pdf"], "bounded heap retains the largest files in order")
expect(scan.categories.first?.count == 12 && scan.categories.first?.name == "文档", "categories cover all scanned files independently of top K")
expect(FileScanService.scan(root: scanRoot, threshold: .max).matchingFiles == 0, "large-file threshold does not alter category totals")
let cancelled = ScanCancellation(); cancelled.cancel()
expect(FileScanService.scan(root: scanRoot, cancellation: cancelled).cancelled, "cancelled scan performs no enumeration")
expect(FileScanService.scan(root: file).error != nil, "invalid scan root reports an error rather than empty success")
expect(FileScanService.scan(root: scanRoot, limit: 0).largestFiles.isEmpty, "category-only scan has bounded zero file results")

let catalogRoot = root.appendingPathComponent("applications")
let nestedApp = catalogRoot.appendingPathComponent("Utilities/测试应用.app")
try FileManager.default.createDirectory(at: nestedApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
let plist: [String: Any] = ["CFBundleIdentifier": "test.catalog", "CFBundleName": "测试应用"]
try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: nestedApp.appendingPathComponent("Contents/Info.plist"))
let catalog = ApplicationCatalog.scan(roots: [catalogRoot, catalogRoot])
expect(catalog.count == 1 && catalog[0].bundleID == "test.catalog", "shared application catalog recursively discovers and deduplicates applications")
let fields = SearchFields("测试应用")
expect(fields.score("测试应用") == 0 && fields.score("ceshi") != nil && fields.score("csyy") != nil, "precomputed application fields support Chinese, pinyin and initials")


var observationCalls = 0
var observationTime: TimeInterval = 10
let observation = NetworkObservationService(fetch: { observationCalls += 1; return connections }, clock: { observationTime })
let observed = try observation.observation()
expect(observed.listeningPorts[456] == [8080], "TCP snapshot also supplies deduplicated listening ports")
observationTime = 11
_ = try observation.observation()
expect(observationCalls == 1, "shared network service reuses a fresh observation")
observationTime = 20
_ = try observation.observation()
expect(observationCalls == 2, "expired network observation is refreshed")
let failedObservation = NetworkObservationService(fetch: { throw NSError(domain: "fixture", code: 1) })
do { _ = try failedObservation.observation(); expect(false, "observation error") }
catch { expect(true, "network backend errors are not converted into empty snapshots") }

let historyMinute = Date(timeIntervalSince1970: 1800000000)
let weighted = NetworkHistory(defaults: defaults, now: historyMinute)
weighted.record(at: historyMinute.addingTimeInterval(10), downloadBytesPerSecond: 100, uploadBytesPerSecond: 0, duration: 1)
weighted.record(at: historyMinute.addingTimeInterval(19), downloadBytesPerSecond: 300, uploadBytesPerSecond: 0, duration: 9)
expect(weighted.snapshot(now: historyMinute.addingTimeInterval(20)).last?.bytesPerSecond == 280, "network history averages rates by observed duration")
let pointCount = weighted.snapshot(now: historyMinute.addingTimeInterval(20)).count
weighted.record(at: historyMinute.addingTimeInterval(25), downloadBytesPerSecond: 900, uploadBytesPerSecond: 0, duration: 0)
expect(weighted.snapshot(now: historyMinute.addingTimeInterval(25)).count == pointCount, "missing network interval is not added as a zero or traffic sample")
weighted.flush()
let restartedHistory = NetworkHistory(defaults: defaults, now: historyMinute.addingTimeInterval(30))
expect(restartedHistory.points.last?.bytesPerSecond == 280, "weighted network history survives restart")
restartedHistory.record(at: historyMinute.addingTimeInterval(19), downloadBytesPerSecond: 900, uploadBytesPerSecond: 0, duration: 9)
expect(restartedHistory.snapshot(now: historyMinute.addingTimeInterval(30)).last?.bytesPerSecond == 280, "network history restart does not double-count already persisted intervals")
let crossing = NetworkHistory(defaults: UserDefaults(suiteName: suite + ".cross")!, now: historyMinute)
defer { UserDefaults(suiteName: suite + ".cross")?.removePersistentDomain(forName: suite + ".cross") }
crossing.record(at: historyMinute.addingTimeInterval(61), downloadBytesPerSecond: 100, uploadBytesPerSecond: 0, duration: 2)
expect(crossing.snapshot(now: historyMinute.addingTimeInterval(62)).count == 2, "network intervals split accurately across minute buckets")
expect(crossing.snapshot(now: historyMinute.addingTimeInterval(62)).allSatisfy { $0.observedSeconds == 1 }, "cross-minute buckets retain their actual coverage")

let asyncService = MonitoringService(sample: {
    var sample = SystemSnapshot.empty
    sample.userCPU = Thread.isMainThread ? 1 : 0
    sample.cpuUsage = 0.1
    return sample
}, alerts: alerts, recordHistory: { _ in }, backgroundSampling: true)
asyncService.start(interval: 10)
RunLoop.main.run(until: Date().addingTimeInterval(0.08))
expect(asyncService.snapshot.cpuUsage == 0.1 && asyncService.snapshot.userCPU == 0, "production-style resource sampling runs off-main and publishes on-main")
asyncService.stop()

expect(DirectoryActivityMonitor.classify(UInt32(kFSEventStreamEventFlagKernelDropped)).needsRescan, "dropped directory events explicitly require a rescan")
expect(DirectoryActivityMonitor.classify(UInt32(kFSEventStreamEventFlagItemCreated)).kind == "创建", "directory events classify creation without claiming content reads")
let watchRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("tests/.watch-" + UUID().uuidString)
try FileManager.default.createDirectory(at: watchRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: watchRoot) }
let liveDirectory = DirectoryActivityMonitor()
try liveDirectory.start(root: watchRoot)
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
let watchedFile = watchRoot.appendingPathComponent("live-watch.txt")
try Data("watched".utf8).write(to: watchedFile)
let deliveryDeadline = Date().addingTimeInterval(5)
while !liveDirectory.events.contains(where: { $0.path == watchedFile.resolvingSymlinksInPath().path }) && Date() < deliveryDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
let delivered = liveDirectory.events
liveDirectory.stop()
expect(delivered.contains { $0.path == watchedFile.resolvingSymlinksInPath().path }, "live FSEvents delivers changes within the selected directory")
let afterStop = liveDirectory.events.count
try Data("after stop".utf8).write(to: watchedFile)
RunLoop.main.run(until: Date().addingTimeInterval(0.4))
expect(liveDirectory.events.count == afterStop, "directory monitor stops delivering after shutdown")


let latestScanService = FileActivityService(scanner: { directory, _, _ in
    if directory.lastPathComponent == "old" { Thread.sleep(forTimeInterval: 0.06) }
    var result = FileScanSnapshot(); result.scannedFiles = directory.lastPathComponent == "old" ? 1 : 2
    return result
})
latestScanService.start(root: root.appendingPathComponent("old"))
latestScanService.start(root: root.appendingPathComponent("new"))
RunLoop.main.run(until: Date().addingTimeInterval(0.15))
if case let .ready(result) = latestScanService.state { expect(result.scannedFiles == 2, "older scan completion cannot replace the latest request") }
else { expect(false, "latest scan state") }
latestScanService.start(root: root.appendingPathComponent("old")); latestScanService.cancel()
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
if case .cancelled = latestScanService.state { expect(true, "cancelled scan cannot publish a late result") }
else { expect(false, "cancelled scan state") }

var unidentified = connections
unidentified[2].processStartTime = Date(timeIntervalSince1970: 100)
let stalePorts = NetworkObservation(connections: unidentified, sampledAt: .now, age: 1)
let recycled = MonitoredProcess(pid: 456, name: "fixture", executablePath: "/bin/sleep", cpuPercent: 0, memoryBytes: 0,
    startTime: Date(timeIntervalSince1970: 200), isProtected: false, userID: getuid())
expect(stalePorts.listeningPorts(for: [recycled]).isEmpty, "cached listening ports are not assigned to a recycled PID")


restartedHistory.record(at: historyMinute.addingTimeInterval(15), downloadBytesPerSecond: 200, uploadBytesPerSecond: 0, duration: 1)
expect(restartedHistory.snapshot(now: historyMinute.addingTimeInterval(15)).last?.bytesPerSecond == 200, "wall clock rollback discards observations from the future instead of mixing them")
let corruptHistorySuite = suite + ".corrupt-history"
let corruptHistoryDefaults = UserDefaults(suiteName: corruptHistorySuite)!
defer { corruptHistoryDefaults.removePersistentDomain(forName: corruptHistorySuite) }
let invalidPoint = NetworkHistoryPoint(timestamp: historyMinute, bytesPerSecond: 10, observedSeconds: 1e100)
corruptHistoryDefaults.set(try JSONEncoder().encode([invalidPoint]), forKey: "network.history.1h.v2")
expect(NetworkHistory(defaults: corruptHistoryDefaults, now: historyMinute.addingTimeInterval(30)).points.isEmpty, "corrupt persisted observation duration cannot reach chart integer conversion")

let refreshLock = NSLock()
var refreshCount = 0
let refreshActivity = FileActivityService(scanner: { _, _, _ in
    refreshLock.lock(); refreshCount += 1; refreshLock.unlock()
    Thread.sleep(forTimeInterval: 0.03)
    return FileScanSnapshot()
})
let directoryAnalysisTest = DirectoryAnalysisController(activity: refreshActivity, delay: 0.02)
directoryAnalysisTest.start(root: root)
let refreshEvent = DirectoryActivityEvent(id: 1, date: .now, path: root.appendingPathComponent("changed").path, kind: "修改", needsRescan: false)
for _ in 0..<100 { directoryAnalysisTest.receive([refreshEvent]) }
let coalescingDeadline = Date().addingTimeInterval(5)
while Date() < coalescingDeadline {
    refreshLock.lock(); let count = refreshCount; refreshLock.unlock()
    if count >= 2, case .ready = refreshActivity.state { break }
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
}
refreshLock.lock(); let coalescedCount = refreshCount; refreshLock.unlock()
expect(coalescedCount == 2, "directory changes during a scan produce one follow-up scan without cancelling current work")
directoryAnalysisTest.receive([DirectoryActivityEvent(id: 2, date: .now, path: "/unrelated", kind: "事件丢失", needsRescan: true)])
let recoveryDeadline = Date().addingTimeInterval(5)
while Date() < recoveryDeadline {
    refreshLock.lock(); let count = refreshCount; refreshLock.unlock()
    if count >= 3, case .ready = refreshActivity.state { break }
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
}
refreshLock.lock(); let recoveredCount = refreshCount; refreshLock.unlock()
expect(recoveredCount == 3, "dropped event notification schedules a complete recovery scan")
directoryAnalysisTest.receive([refreshEvent]); directoryAnalysisTest.stop()
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
refreshLock.lock(); let stoppedCount = refreshCount; refreshLock.unlock()
expect(stoppedCount == 3 && directoryAnalysisTest.root == nil, "stopping directory analysis invalidates pending recovery work")

let catalogLock = NSLock()
var catalogScans = 0
let invalidatedCatalog = ApplicationCatalog(roots: [root], watchChanges: false, refreshDelay: 0.02, scanner: { _ in
    catalogLock.lock(); catalogScans += 1; catalogLock.unlock()
    Thread.sleep(forTimeInterval: 0.04); return []
})
invalidatedCatalog.refreshIfNeeded()
for _ in 0..<100 { invalidatedCatalog.invalidate() }
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
catalogLock.lock(); let mergedScans = catalogScans; catalogLock.unlock()
expect(mergedScans == 2, "application changes during a catalog scan coalesce into one follow-up refresh")
invalidatedCatalog.invalidate(); invalidatedCatalog.stopMonitoring()
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
catalogLock.lock(); let stoppedScans = catalogScans; catalogLock.unlock()
expect(stoppedScans == 2, "stopping application monitoring cancels its delayed refresh")

let liveCatalogRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("tests/.catalog-" + UUID().uuidString)
try FileManager.default.createDirectory(at: liveCatalogRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: liveCatalogRoot) }
let liveCatalog = ApplicationCatalog(roots: [liveCatalogRoot], refreshDelay: 0.02)
liveCatalog.refreshIfNeeded()
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
let newlyInstalledApp = liveCatalogRoot.appendingPathComponent("NewFixture.app")
try FileManager.default.createDirectory(at: newlyInstalledApp, withIntermediateDirectories: true)
let catalogDeadline = Date().addingTimeInterval(5)
while liveCatalog.entries.isEmpty && Date() < catalogDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
expect(liveCatalog.entries.contains(where: { $0.url.standardizedFileURL.path == newlyInstalledApp.standardizedFileURL.path }), "live installation directory event refreshes applications before the one-minute TTL")
liveCatalog.stopMonitoring()

let sequenceTracker = AuditSequenceTracker()
expect(sequenceTracker.observe(type: 1, sequence: 5) == 0 && sequenceTracker.observe(type: 2, sequence: 99) == 0, "audit sequence baselines are independent for each event type")
expect(sequenceTracker.observe(type: 1, sequence: 8) == 2, "audit reports kernel sequence gaps before directory filtering")
expect(sequenceTracker.observe(type: 1, sequence: 0) == 0 && sequenceTracker.observe(type: 1, sequence: 1) == 0, "audit sequence reset does not underflow or invent dropped events")
let auditEntered = DispatchSemaphore(value: 0)
let auditRelease = DispatchSemaphore(value: 0)
var auditLines: [[String: Any]] = []
let auditWriter = BoundedAuditWriter(capacity: 2) { data in
    if auditLines.isEmpty { auditEntered.signal(); auditRelease.wait() }
    auditLines.append(try JSONSerialization.jsonObject(with: data) as! [String: Any])
}
auditWriter.submit(["kind": "first"])
expect(auditEntered.wait(timeout: .now() + 2) == .success, "audit output writer starts independently of the event producer")
for index in 0..<4 { auditWriter.submit(["kind": "event", "index": index]) }
auditRelease.signal(); auditWriter.flush()
expect(auditLines.count == 4 && auditLines.contains(where: { ($0["count"] as? Int) == 2 && ($0["kind"] as? String) == "output-events-dropped" }), "slow audit output keeps a bounded pending queue and emits an explicit loss count")
let failingAuditWriter = BoundedAuditWriter { _ in throw NSError(domain: "fixture", code: 1) }
failingAuditWriter.submit(["kind": "fixture"]); failingAuditWriter.flush()
expect(failingAuditWriter.outputFailed, "audit output failure stops the writer without blocking the event producer")

let indexedRoot = root.appendingPathComponent("indexed")
try FileManager.default.createDirectory(at: indexedRoot, withIntermediateDirectories: true)
let indexedA = indexedRoot.appendingPathComponent("a.png")
let indexedB = indexedRoot.appendingPathComponent("b%_.txt")
try Data(repeating: 1, count: 16384).write(to: indexedA)
try Data(repeating: 2, count: 8192).write(to: indexedB)
let directoryIndex = DirectoryIndex(directory: root.appendingPathComponent("directory-index"))
let indexInitial = directoryIndex.update(root: indexedRoot, events: nil, threshold: 0)
let indexBaseline = FileScanService.scan(root: indexedRoot, threshold: 0)
expect(indexInitial.error == nil && indexInitial.scannedFiles == indexBaseline.scannedFiles && indexInitial.largestFiles.map { $0.url.resolvingSymlinksInPath().path } == indexBaseline.largestFiles.map { $0.url.resolvingSymlinksInPath().path }, "persistent index initially matches single-pass file analysis")
try FileManager.default.removeItem(at: indexedB)
let indexDelete = directoryIndex.update(root: indexedRoot, events: [DirectoryActivityEvent(id: 42, date: .now, path: indexedB.path, kind: "删除", needsRescan: false)], threshold: 0)
expect(indexDelete.scannedFiles == 1 && indexDelete.largestFiles.first?.url.resolvingSymlinksInPath().path == indexedA.resolvingSymlinksInPath().path && !indexDelete.indexWasRebuilt, "incremental index deletes only the changed path including SQL wildcard characters")
expect(DirectoryIndex(directory: root.appendingPathComponent("directory-index")).resumeCursor(root: indexedRoot) == 42, "reopened directory index restores its committed event cursor")
let indexedC = indexedRoot.appendingPathComponent("renamed.txt")
try FileManager.default.moveItem(at: indexedA, to: indexedC)
let renameEvents = [indexedA, indexedC].map { DirectoryActivityEvent(id: 43, date: .now, path: $0.path, kind: "重命名", needsRescan: false) }
let indexRename = directoryIndex.update(root: indexedRoot, events: renameEvents, threshold: 0)
expect(indexRename.scannedFiles == 1 && indexRename.largestFiles.first?.url.resolvingSymlinksInPath().path == indexedC.resolvingSymlinksInPath().path, "incremental index updates both sides of a directory rename")
let cancelledIndexToken = ScanCancellation(); cancelledIndexToken.cancel()
let indexCancelled = directoryIndex.update(root: indexedRoot, events: [DirectoryActivityEvent(id: 44, date: .now, path: indexedC.path, kind: "修改", needsRescan: false)], cancellation: cancelledIndexToken)
expect(indexCancelled.cancelled && directoryIndex.resumeCursor(root: indexedRoot) == 43, "cancelled index transaction cannot advance the replay cursor")
let rebuildIndex = directoryIndex.update(root: indexedRoot, events: [DirectoryActivityEvent(id: 45, date: .now, path: indexedRoot.path, kind: "丢事件", needsRescan: true)], threshold: 0)
expect(rebuildIndex.indexWasRebuilt && rebuildIndex.scannedFiles == 1 && directoryIndex.resumeCursor(root: indexedRoot) == 45, "dropped events force a complete committed directory rebuild")
let oldIndexedRoot = root.appendingPathComponent("old-indexed")
try FileManager.default.moveItem(at: indexedRoot, to: oldIndexedRoot)
try FileManager.default.createDirectory(at: indexedRoot, withIntermediateDirectories: true)
try Data("replacement".utf8).write(to: indexedRoot.appendingPathComponent("fresh"))
expect(directoryIndex.resumeCursor(root: indexedRoot) == nil, "replaced root identity invalidates persisted directory replay")
let replacedIndex = directoryIndex.update(root: indexedRoot, events: [], threshold: 0)
expect(replacedIndex.indexWasRebuilt && replacedIndex.largestFiles.first?.url.lastPathComponent == "fresh", "root replacement rebuilds rows instead of reusing stale paths")



let udp = NetworkInspector.parse("p12\ncDNS\nf3\nPUDP\nn127.0.0.1:53\nf4\nPUDP\nn127.0.0.1:6000->8.8.8.8:53\nf5\nPTCP\nn*:8080\nTST=LISTEN\n")
expect(udp.count == 3 && udp[0].protocolName == "UDP" && udp[0].state == "UNCONNECTED", "UDP unconnected endpoint is not a TCP listener")
expect(udp[1].state == "CONNECTED" && udp[2].protocolName == "TCP", "protocol and state reset for every socket")
expect(NetworkObservation(connections: udp, sampledAt: .now, age: 0).listeningPorts[12] == [8080], "only TCP LISTEN supplies process listening ports")

print("\n\(checks) regression checks passed")
